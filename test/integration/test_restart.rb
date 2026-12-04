# frozen_string_literal: true
require 'integration_test_helper'

class RestartTest < Pitchfork::IntegrationTest
  def test_restart
    addr, port = unused_port

    File.write("Gemfile", <<~RUBY)
      source "https://rubygems.org"

      gem "pitchfork", path: #{ROOT.inspect}
    RUBY
    pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), bundler: true, config: <<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]
    RUBY

    assert_healthy("http://#{addr}:#{port}")
    assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
    assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

    4.times do
      assert_equal true, healthy?("http://#{addr}:#{port}")
    end

    write_config(<<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 4

      restart_command ["bundle", "exec", "pitchfork"]
    RUBY

    File.truncate("stderr.log", 0)
    Process.kill(:USR1, pid)

    assert_stderr(/monitor v=0 reexecuting/)
    assert_stderr(/monitor v=1 initializing with inherited state/)

    10.times do
      assert_equal true, healthy?("http://#{addr}:#{port}")
    end

    if Pitchfork::REFORKING_AVAILABLE
      assert_stderr(/Terminating old mold gen=0.0/, timeout: 2)
    end

    assert_stderr(/worker=2 gen=1.0 pid=\d+ ready/, timeout: 2)
    assert_stderr(/worker=3 gen=1.0 pid=\d+ ready/)
    assert_stderr(/worker=1 gen=1.0 pid=\d+ ready/, timeout: 2)
    assert_stderr(/worker=0 gen=1.0 pid=\d+ ready/)

    assert_clean_shutdown(pid)
  end

  def test_restart_listen_queues
    addr, port = unused_port

    File.write("Gemfile", <<~RUBY)
      source "https://rubygems.org"

      gem "pitchfork", path: #{ROOT.inspect}
    RUBY
    pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), bundler: true, config: <<~RUBY)
      listen "#{addr}:#{port}", queues: 2
      worker_processes 4

      restart_command ["bundle", "exec", "pitchfork"]
    RUBY

    assert_healthy("http://#{addr}:#{port}")
    assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
    assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

    4.times do
      assert_equal true, healthy?("http://#{addr}:#{port}")
    end

    File.truncate("stderr.log", 0)
    Process.kill(:USR1, pid)

    assert_stderr(/monitor v=0 reexecuting/)
    assert_stderr(/monitor v=1 initializing with inherited state/)

    10.times do
      assert_equal true, healthy?("http://#{addr}:#{port}")
    end

    if Pitchfork::REFORKING_AVAILABLE
      assert_stderr(/Terminating old mold gen=0.0/, timeout: 2)
    end

    assert_stderr(/worker=0 gen=1.0 pid=\d+ ready/, timeout: 2)
    assert_stderr(/worker=1 gen=1.0 pid=\d+ ready/)
    assert_stderr(/worker=3 gen=1.0 pid=\d+ ready/)

    assert_clean_shutdown(pid)
  end

  if Pitchfork::REFORKING_AVAILABLE
    def test_restart_with_expired_mold_promotion_deadline
      addr, port = unused_port

      File.write("Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "pitchfork", path: #{ROOT.inspect}
      RUBY
      File.write("env.ru", <<~RUBY)
        # Keep the new mold booting past the monitor's first timeout check.
        sleep 1
        run lambda { |_env| [200, {}, ["OK"]] }
      RUBY

      pid = spawn_server(app: "env.ru", bundler: true, config: <<~RUBY)
        listen "#{addr}:#{port}"
        worker_processes 1
        spawn_timeout 5
        restart_command ["bundle", "exec", "pitchfork"]

        after_monitor_ready do |server|
          if server.version == 0
            Pitchfork::SharedMemory.mold_promotion_state.deadline = 1
            server.logger.info("Seeded expired mold promotion deadline")
          end
        end
      RUBY

      assert_stderr(/Seeded expired mold promotion deadline/, timeout: 5)
      assert_healthy("http://#{addr}:#{port}")
      File.truncate("stderr.log", 0)
      Process.kill(:USR1, pid)

      assert_stderr(/monitor v=1 initializing with inherited state/, timeout: 5)
      assert_stderr(/worker=0 gen=1.0 pid=\d+ ready/, timeout: 5)
      refute_stderr(/timed out|restart cancelled/)
      assert_healthy("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    # If the mold and monitor are the same process, we can't recover from a failed boot.
    def test_restart_mold_crash
      addr, port = unused_port

      File.write("Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "pitchfork", path: #{ROOT.inspect}
      RUBY
      File.write("env.ru", File.read(File.join(ROOT, "test/integration/env.ru")))

      pid = spawn_server(app: "env.ru", bundler: true, config: <<~RUBY)
        listen "#{addr}:#{port}"
        worker_processes 2

        restart_command ["bundle", "exec", "pitchfork"]
      RUBY

      assert_healthy("http://#{addr}:#{port}")
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
      assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

      write_config(<<~RUBY)
        listen "#{addr}:#{port}"
        worker_processes 2

        restart_command ["bundle", "exec", "pitchfork"]
      RUBY

      File.write("env.ru", <<~RUBY)
        1 + "1" # TypeError
      RUBY

      Process.kill(:USR1, pid)

      assert_stderr(/monitor v=0 reexecuting/)
      assert_stderr(/monitor v=1 initializing with inherited state/)
      assert_stderr(/mold gen=1.0 pid=\d+ reaped .* exit 1/)
      assert_stderr(/mold gen=1.0 pid=\d+ crashed before being ready, restart cancelled/)
      assert_equal true, healthy?("http://#{addr}:#{port}")

      File.write("env.ru", <<~RUBY)
        run lambda { |env| [ 200, {}, [ "OK\n" ] ] }
      RUBY

      Process.kill(:USR1, pid)
      File.truncate("stderr.log", 0)
      assert_stderr(/mold gen=2.0 pid=\d+ spawned/)
      assert_stderr(/mold gen=2.0 pid=\d+ ready/)
      assert_stderr(/Terminating old mold gen=0.0/, timeout: 2)
      assert_stderr(/worker=1 gen=2.0 pid=\d+ ready/)
      assert_healthy("http://#{addr}:#{port}")

      assert_clean_shutdown(pid)
    end
  end

  def test_restart_worker_crash
    addr, port = unused_port

    File.write("Gemfile", <<~RUBY)
      source "https://rubygems.org"

      gem "pitchfork", path: #{ROOT.inspect}
    RUBY
    File.write("env.ru", File.read(File.join(ROOT, "test/integration/env.ru")))

    pid = spawn_server(app: "env.ru", bundler: true, config: <<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]
    RUBY

    assert_healthy("http://#{addr}:#{port}")
    assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/)
    assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/)

    write_config(<<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]

      after_worker_fork do |server, worker|
        exit 41
      end
    RUBY

    Process.kill(:USR1, pid)

    assert_stderr(/monitor v=0 reexecuting/)
    assert_stderr(/monitor v=1 initializing with inherited state/)

    3.times do
      File.truncate("stderr.log", 0)
      assert_stderr(/worker=0 gen=1.0 pid=\d+ reaped .* exit 41/)
      assert_equal true, healthy?("http://#{addr}:#{port}")
      refute_stderr(/worker=1 .* reaped/) # We never attempt to restart worker 1 because of `refork_max_unavailable`.
    end

    assert_equal true, healthy?("http://#{addr}:#{port}")

    write_config(<<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]
    RUBY

    Process.kill(:USR1, pid)
    assert_stderr(/monitor v=1 reexecuting/)
    assert_stderr(/monitor v=2 initializing with inherited state/)
    assert_healthy("http://#{addr}:#{port}")

    if Pitchfork::REFORKING_AVAILABLE
      assert_stderr(/mold gen=2.0 pid=\d+ ready/, timeout: 2)
      assert_stderr(/Terminating old mold gen=1.0/)
      assert_stderr(/mold gen=1.0 pid=\d+ reaped/, timeout: 2)
    end

    assert_stderr(/worker=0 gen=2.0 pid=\d+ ready/, timeout: 10)
    assert_stderr(/worker=1 gen=2.0 pid=\d+ ready/, timeout: 10)

    assert_healthy("http://#{addr}:#{port}")

    assert_clean_shutdown(pid)
  end

  def test_restart_service
    addr, port = unused_port

    File.write("Gemfile", <<~RUBY)
      source "https://rubygems.org"

      gem "pitchfork", path: #{ROOT.inspect}
    RUBY
    pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), bundler: true, config: <<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]

      before_service_worker_ready do |server, worker|
        5.times do |i|
          server.logger.info("\#{worker.to_log} v=0 ping=\#{i}")
          sleep 0.2
        end
      end
    RUBY

    assert_healthy("http://#{addr}:#{port}")
    assert_stderr(/service gen=0.0 pid=\d+ v=0 ping=2/)

    write_config(<<~RUBY)
      listen "#{addr}:#{port}"
      worker_processes 2

      restart_command ["bundle", "exec", "pitchfork"]
      before_service_worker_ready do |server, worker|
        5.times do |i|
          server.logger.info("\#{worker.to_log} v=1 ping=\#{i}")
          sleep 0.2
        end
      end
    RUBY

    File.truncate("stderr.log", 0)
    Process.kill(:USR1, pid)

    assert_stderr(/monitor v=0 reexecuting/)
    assert_stderr(/monitor v=1 initializing with inherited state/)
    assert_stderr(/service gen=1.0 pid=\d+ v=1 ping=2/)
  end

  def test_restart_capistrano_link_releases
    addr, port = unused_port

    current_release = File.expand_path("current")
    Dir.mkdir("releases")

    %w(a b).each do |release|
      root = File.join("releases", release)
      Dir.mkdir(root)
      Dir.chdir(root) do
        File.write("config.ru", <<~RUBY)
          run lambda { |env| [ 200, {}, [ Dir.pwd ] ] }
        RUBY

        File.write("Gemfile", <<~RUBY)
          source "https://rubygems.org"

          gem "pitchfork", path: #{ROOT.inspect}
        RUBY

        Bundler.with_unbundled_env do
          assert system("bundle", "install", out: File::NULL, err: File::NULL)
        end

        write_config(<<~RUBY)
          listen "#{addr}:#{port}"
          worker_processes 2

          working_directory '#{current_release}'
          restart_command ["bundle", "exec", "pitchfork"]
        RUBY
      end
    end

    File.symlink(File.expand_path("releases/a"), "current")
    pid = Dir.chdir(File.realpath(current_release)) do
      Bundler.with_unbundled_env do
        Process.spawn("bundle", "exec", "pitchfork", "-c", "pitchfork.conf.rb", out: File.join(@pwd, "stdout.log"), err: File.join(@pwd, "stderr.log"))
      end
    end

    assert_stderr(/worker=1 gen=0.0 pid=\d+ ready/, timeout: 5)

    assert_healthy("http://#{addr}:#{port}")
    assert_equal File.expand_path("releases/a"), http_get("http://#{addr}:#{port}").body

    File.symlink(File.expand_path("releases/b"), "current.tmp")
    File.rename("current.tmp", "current")
    Process.kill(:SIGUSR1, pid)
    assert_equal File.expand_path("releases/b"), File.realpath("current")

    assert_stderr(/worker=1 gen=1.0 pid=\d+ ready/, timeout: 5)

    assert_healthy("http://#{addr}:#{port}")

    assert_equal File.expand_path("releases/b"), http_get("http://#{addr}:#{port}").body

    assert_clean_shutdown(pid)
  end

  if Pitchfork::REFORKING_AVAILABLE
    def test_lost_spawn_worker_message
      addr, port = unused_port

      File.write("Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "pitchfork", path: #{ROOT.inspect}
      RUBY
      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), bundler: true, config: <<~RUBY)
        listen "#{addr}:#{port}"
        worker_processes 2
        spawn_timeout 1

        restart_command ["bundle", "exec", "pitchfork"]

        module BrokenMoldHandlerPatch
          def mold_handle_message(mold, message)
            @count ||= 0

            case message
            when Pitchfork::Message::SpawnWorkers
              @count += 1
              # Simular half the SpawnWorkers messages being lost
              if @count.odd?
                logger.info("[dropped] \#{message}")
                return
              end
            end

            super
          end
        end

        after_mold_fork do |server, _mold|
          server.extend(BrokenMoldHandlerPatch)
        end
      RUBY

      assert_stderr(/worker=0 gen=0.0 timed out during spawn, abandoning/, timeout: 5)
      assert_stderr(/worker=0 gen=0.0 pid=\d+ ready/, timeout: 5)
      assert_healthy("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end
  end
end
