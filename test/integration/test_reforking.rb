# frozen_string_literal: true
require 'integration_test_helper'

class ReforkingTest < Pitchfork::IntegrationTest
  if Pitchfork::REFORKING_AVAILABLE
    def test_reforking
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        refork_after [5, 5]
        refork_max_unavailable 1

        before_worker_exit do |server, worker|
          server.logger.info("clean_exit worker=\#{worker.nr}")
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

      9.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr "refork condition met, promoting ourselves", timeout: 3
      assert_stderr "Terminating old mold gen=0.0 pid="
      assert_stderr(/clean_exit worker=0/)
      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.1 pid=\d+ ready/)

      File.truncate("stderr.log", 0)

      9.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/worker=0 gen=0.2 pid=\d+ ready/, timeout: 3)
      assert_stderr(/worker=1 gen=0.2 pid=\d+ ready/)

      assert_clean_shutdown(pid)
    end

    def test_reforking_broken_after_mold_fork_hook
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        refork_after [5, 5]
        after_mold_fork do |_server, mold|
          raise "Oops" if mold.generation > 0
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

      9.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr "refork condition met, promoting ourselves", timeout: 3
      assert_stderr(/mold gen=0.1 pid=\d+ reaped/)

      assert_equal true, healthy?("http://#{addr}:#{port}")

      assert_clean_shutdown(pid)
    end

    def test_broken_mold
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        spawn_timeout 2
        refork_after [5, 5]
        after_mold_fork do |_server, mold|
          if mold.generation > 0
            def Process.fork
              # simulate some issue causing children to fail.
              # Typically some native background thread holding a lock
              # right when we fork.
              Process.spawn("false")
            end
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/, timeout: 5)

      9.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr "refork condition met, promoting ourselves", timeout: 3

      assert_stderr "failed to spawn worker=0 gen=0.1, retrying"
      assert_stderr "failed to spawn worker=0 gen=0.1 twice in a row - corrupted mold process?"
      assert_stderr "No mold alive, shutting down"

      assert_exited(pid, 1, timeout: 5)
    end

    def test_exiting_mold
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        Pitchfork::ReforkCondition.backoff_delay = 0.0

        listen "#{addr}:#{port}"
        worker_processes 2
        spawn_timeout 2
        refork_after [5, 5]
        after_mold_fork do |_server, mold|
          if mold.generation > 0
            if File.exist?("crashed-once.txt")
              $stderr.puts "[mold success]"
            else
              File.write("crashed-once.txt", "1")
              $stderr.puts "[mold crashing]"
              exit 1
            end
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/, timeout: 5)

      7.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/mold gen=0.1 pid=\d+ spawned/)
      assert_stderr("[mold crashing]")
      assert_stderr(/mold gen=0.1 pid=\d+ reaped/)

      10.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/, timeout: 15)
      assert_stderr(/worker=1 gen=0.1 pid=\d+ ready/)

      assert_clean_shutdown(pid)
    end

    def test_mold_reaped_before_ready_message
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        refork_after [5, 5]

        monitor_pid = Process.pid
        after_mold_fork do |_server, mold|
          if mold.generation > 0 && !File.exist?("exited-once.txt")
            File.write("exited-once.txt", "1")
            sleep 0.01 until File.read("stderr.log").include?("pid=\#{Process.pid} spawned")
            # Pause the monitor so it reaps this mold before reading its MoldReady message.
            Process.kill(:STOP, monitor_pid)
            def mold.finish_promotion(control_socket)
              super
              $stderr.puts "[mold exiting]"
              exit!(0)
            end
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/, timeout: 5)

      7.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr("[mold exiting]", timeout: 3)
      mold_pid = Integer(read_stderr[/mold gen=0\.1 pid=(\d+) spawned/, 1])
      sleep 0.01 until File.read("/proc/#{mold_pid}/stat").rpartition(")").last.split.first == "Z"
      Process.kill(:CONT, pid)

      assert_stderr("mold pid=#{mold_pid} ready but already reaped, ignoring")
      refute_stderr(/monitor loop error/)

      assert_clean_shutdown(pid)
    end

    def test_stuck_mold
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        Pitchfork::ReforkCondition.backoff_delay = 0.0

        listen "#{addr}:#{port}"
        worker_processes 2
        spawn_timeout 1
        refork_after [5, 5]
        after_mold_fork do |_server, mold|
          if mold.generation > 0
            if File.exist?("stuck-once.txt")
              $stderr.puts "[mold success]"
            else
              File.write("stuck-once.txt", "1")
              $stderr.puts "[mold locking-up]"
              sleep 5
            end
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/, timeout: 5)

      7.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/mold gen=0.1 pid=\d+ spawned/)
      assert_stderr("[mold locking-up]")
      assert_stderr(/mold gen=0.1 pid=\d+ reaped/, timeout: 10)

      10.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/worker=1 gen=0.1 pid=\d+ ready/)

      assert_clean_shutdown(pid, timeout: 10)
    end

    def test_fork_unsafe
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/fork_unsafe.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        refork_after [5, 5]
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

      20.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      refute_match("refork condition met, promoting ourselves", read_stderr)

      assert_clean_shutdown(pid)
    end

    def test_no_refork_from_exiting_worker
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 1
        refork_after [5, 5]
        timeout 3

        after_request_complete do |_server, worker, _env|
          if worker.requests_count == 5 && !File.exist?("worker-terminated")
            File.write("worker-terminated", "")
            Process.kill(:TERM, Process.pid)
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      File.truncate("stderr.log", 0)

      4.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/, timeout: 5)
      refute_stderr("refork condition met, promoting ourselves")

      5.times do
        assert_equal true, healthy?("http://#{addr}:#{port}")
      end

      assert_stderr("refork condition met, promoting ourselves", timeout: 3)
      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/, timeout: 3)

      assert_clean_shutdown(pid)
    end

    def test_reforking_on_USR2
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

      Process.kill(:USR2, pid)

      assert_stderr "Terminating old mold gen=0.0 pid="
      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.1 pid=\d+ ready/)

      assert_healthy("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_reforking_on_USR2_fork_unsafe_worker
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 1

        after_worker_fork do |_server, worker|
          if worker.nr == 0
            Pitchfork::Info.no_longer_fork_safe!
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)

      Process.kill(:USR2, pid)

      assert_stderr "is no longer fork safe, can't refork"

      assert_healthy("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_rollout_waits_for_replacement_readiness
      addr, port = unused_port

      File.open("worker-ready.lock", "w") do |gate|
        gate.flock(File::LOCK_EX)

        pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
          listen "#{addr}:#{port}"
          worker_processes 3
          refork_max_unavailable 1
          spawn_timeout 30

          after_worker_fork do |server, worker|
            if worker.generation == 1 && worker.nr == 0
              server.logger.info("Replacement waiting for readiness gate")
              File.open("worker-ready.lock") do |gate|
                gate.flock(File::LOCK_EX)
              end
            end
          end

          after_monitor_ready do |server|
            def server.restart_outdated_workers
              super
              if children.workers.any? { |w| w.generation == 1 && !w.pending? && !w.ready? }
                logger.info("Checked rollout with unready replacement")
              end
            end
            server.logger.info("Readiness rollout observer installed")
          end
        CONFIG

        3.times do |nr|
          assert_stderr(/worker=#{nr} gen=0.0 pid=\d+ ready/, timeout: 5)
        end
        assert_stderr("Readiness rollout observer installed")
        Process.kill(:USR2, pid)

        assert_stderr("Replacement waiting for readiness gate", timeout: 5)
        assert_stderr("Checked rollout with unready replacement", timeout: 5)
        terminations = read_stderr.scan(/Sent SIGTERM to worker=(\d+) gen=0.0/).flatten
        assert_equal ["0"], terminations
        refute_match(/worker=0 gen=0.1 pid=\d+ ready/, read_stderr)
        assert_healthy("http://#{addr}:#{port}")

        gate.flock(File::LOCK_UN)

        3.times do |nr|
          assert_stderr(/worker=#{nr} gen=0.1 pid=\d+ ready/, timeout: 5)
        end
        assert_healthy("http://#{addr}:#{port}")
        assert_clean_shutdown(pid)
      end
    end

    def test_slow_worker_rollout
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 5
        after_worker_fork do |_server, worker|
          Kernel.at_exit do
            sleep 0.1
          end
        end
      CONFIG

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=4 gen=0.0 pid=\d+ ready/)

      Process.kill(:USR2, pid)

      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=2 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=3 gen=0.1 pid=\d+ ready/)
      assert_stderr(/worker=4 gen=0.1 pid=\d+ ready/)

      assert_clean_shutdown(pid)

      log_lines = read_stderr.lines.drop_while { |l| !l.match?(/Terminating old mold/) }
      log_lines = log_lines.take_while { |l| !l.match?(/QUIT received/) }

      events = log_lines.map do |line|
        case line
        when /Sent SIGTERM to worker/
          :term
        when /spawned/
          :registered
        end
      end.compact
      assert_equal(([:term, :registered] * 5).sort, events.sort)
    end

    def test_signal_during_refork
      addr, port = unused_port

      flag_path = "/tmp/signal-sent-#{rand}.txt"

      # Ref: https://github.com/Shopify/pitchfork/issues/160
      # Simulate a TERM being received while initializing a mold
      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 1
        refork_after [1, nil]

        Pitchfork::ReforkCondition.backoff_delay = 0.0

        after_mold_fork do |server, mold|
          if mold.generation == 1
            if !File.exist?("#{flag_path}")
              File.write("#{flag_path}", "1")
              server.logger.info("SELF KILL")
              Process.kill(:TERM, Process.pid)
            else
              server.logger.info("SUCCESS")
            end
          end
        end
      CONFIG

      2.times do
        assert_healthy("http://#{addr}:#{port}")
      end

      assert_stderr(/mold gen=0.1 pid=\d+ reaped/)

      2.times do
        assert_healthy("http://#{addr}:#{port}")
      end

      assert_stderr(/SUCCESS/)

      assert_clean_shutdown(pid)
    end

    def test_idle_promoter_with_slow_mold
      addr, port = unused_port

      pid = spawn_server(app: File.join(ROOT, "test/integration/pid.ru"), config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 1
        spawn_timeout 2
        refork_after [1, nil]

        after_mold_fork do |_server, mold|
          if mold.generation > 0
            # Run past spawn_timeout without getting the mold itself killed.
            mold.update_deadline(10)
            sleep 3
          end
        end
      CONFIG

      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/, timeout: 5)

      # The only request, so the promoter stays idle until the mold is ready.
      promoter_pid = http_get("http://#{addr}:#{port}").body.to_i
      assert_stderr "refork condition met, promoting ourselves"

      assert_stderr(/mold gen=0.1 pid=\d+ ready/, timeout: 5)
      refute_stderr(/pid=#{promoter_pid} timed out, killing/)
      assert_stderr(/worker=0 gen=0.0 pid=#{promoter_pid} reaped .* exit 0/)
      assert_stderr(/worker=0 gen=0.1 pid=\d+ ready/)

      assert_clean_shutdown(pid)
    end
  end
end
