# frozen_string_literal: true
require 'integration_test_helper'

class RetireIdleMoldTest < Pitchfork::IntegrationTest
  if Pitchfork::REFORKING_AVAILABLE
    def test_retires_mold_and_promotes_a_worker_to_replace_a_dead_one
      addr, port, pid = boot

      assert_stderr(/mold gen=0\.0 pid=\d+ idle for 1s, retiring it/, timeout: 5)
      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 3)
      sleep 1.5
      assert_equal true, healthy?("http://#{addr}:#{port}")

      Process.kill(:KILL, File.read("stderr.log")[/worker=0 gen=0\.0 pid=(\d+) ready/, 1].to_i)

      assert_stderr(/asking worker=1 gen=0\.0 pid=\d+ to promote itself/, timeout: 5)
      assert_stderr(/worker=0 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/worker=1 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/mold gen=0\.1 pid=\d+ idle for 1s, retiring it/, timeout: 5)
      assert_equal true, healthy?("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_refork_ramp_still_runs_after_mold_retired
      addr, port, pid = boot("refork_after [5, false]")

      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 5)
      10.times { assert_equal true, healthy?("http://#{addr}:#{port}") }
      assert_stderr(/worker=0 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/worker=1 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/mold gen=0\.1 pid=\d+ reaped/, timeout: 5)
      assert_clean_shutdown(pid)
    end

    def test_manual_refork_after_mold_retired
      addr, port, pid = boot

      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 5)
      Process.kill(:USR2, pid)

      assert_stderr(/worker=0 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_stderr(/worker=1 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_equal true, healthy?("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_increase_worker_count_after_mold_retired
      addr, port, pid = boot

      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 5)
      Process.kill(:TTIN, pid)

      assert_stderr(/worker=2 gen=0\.1 pid=\d+ ready/, timeout: 5)
      assert_equal true, healthy?("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_hot_restart_after_mold_retired
      File.write("Gemfile", <<~RUBY)
        source "https://rubygems.org"

        gem "pitchfork", path: #{ROOT.inspect}
      RUBY
      addr, port, pid = boot('restart_command ["bundle", "exec", "pitchfork"]', bundler: true)

      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 5)
      File.truncate("stderr.log", 0)
      Process.kill(:USR1, pid)

      assert_stderr(/monitor v=1 initializing with inherited state/, timeout: 5)
      assert_stderr(/worker=0 gen=1\.0 pid=\d+ ready/, timeout: 5)
      assert_stderr(/worker=1 gen=1\.0 pid=\d+ ready/, timeout: 5)
      assert_stderr(/mold gen=1\.0 pid=\d+ idle for 1s, retiring it/, timeout: 5)
      assert_equal true, healthy?("http://#{addr}:#{port}")
      assert_clean_shutdown(pid)
    end

    def test_shuts_down_when_every_worker_dies_without_a_mold
      _addr, _port, pid = boot

      assert_stderr(/mold gen=0\.0 pid=\d+ reaped/, timeout: 5)
      log = File.read("stderr.log")
      2.times { |nr| Process.kill(:KILL, log[/worker=#{nr} gen=0\.0 pid=(\d+) ready/, 1].to_i) }
      assert_stderr("No mold alive, shutting down", timeout: 5)
      assert_exited(pid, 1)
    end

    private

    def boot(extra = "", bundler: false)
      addr, port = unused_port
      pid = spawn_server(app: File.join(ROOT, "test/integration/env.ru"), bundler: bundler, config: <<~CONFIG)
        listen "#{addr}:#{port}"
        worker_processes 2
        spawn_timeout 3
        retire_idle_mold_after 1
        #{extra}
      CONFIG
      assert_healthy("http://#{addr}:#{port}")
      [addr, port, pid]
    end
  end
end
