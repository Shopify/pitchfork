# -*- encoding: binary -*-
# frozen_string_literal: true

require 'pitchfork/pitchfork_http'
require 'pitchfork/listeners'
require 'pitchfork/select_waiter'
require 'pitchfork/flock'
require 'pitchfork/soft_timeout'
require 'pitchfork/shared_memory'
require 'pitchfork/info'

module Pitchfork
  # This is the process manager of Pitchfork. This manages worker
  # processes which in turn handle the I/O and application process.
  # Listener sockets are started in the monitor process and shared with
  # forked worker children.
  class HttpServer
    class TimeoutHandler
      class Info
        attr_reader :thread, :rack_env

        def initialize(thread, rack_env)
          @thread = thread
          @rack_env = rack_env
        end

        def copy_thread_variables!
          current_thread = Thread.current
          @thread.keys.each do |key|
            current_thread[key] = @thread[key]
          end
          @thread.thread_variables.each do |variable|
            current_thread.thread_variable_set(variable, @thread.thread_variable_get(variable))
          end
        end
      end

      attr_writer :rack_env, :timeout_request # :nodoc:

      def initialize(server, worker, callback) # :nodoc:
        @server = server
        @worker = worker
        @callback = callback
        @rack_env = nil
        @timeout_request = nil
        @timed_out = false
      end

      def inspect
        "#<Pitchfork::HttpServer::TimeoutHandler##{object_id}>"
      end

      def timed_out? # :nodoc:
        @timed_out
      end

      def call(original_thread) # :nodoc:
        @timed_out = true
        begin
          @server.logger.error("#{@worker.to_log} timed out, exiting")
          if @callback
            @callback.call(@server, @worker, Info.new(original_thread, @rack_env))
          end
        rescue => error
          Pitchfork.log_error(@server.logger, "after_worker_timeout error", error)
        end
        @server.worker_exit(@worker)
      end

      def finished # :nodoc:
        @timeout_request.finished
      end

      def deadline
        @timeout_request.deadline
      end

      def extend_deadline(extra_time)
        extra_time = Integer(extra_time)
        @worker.deadline += extra_time
        @timeout_request.extend_deadline(extra_time)
        self
      end
    end

    # :stopdoc:
    attr_accessor :app, :timeout, :timeout_signal, :soft_timeout, :cleanup_timeout, :spawn_timeout, :worker_processes,
                  :before_fork, :after_worker_fork, :after_mold_fork, :before_service_worker_ready, :before_service_worker_exit,
                  :listener_opts, :children, :poller,
                  :orig_app, :config, :ready_pipe, :early_hints, :setpgid, :restart_command, :restart_command_argv, :working_directory
    attr_writer   :after_worker_exit, :before_worker_exit, :after_worker_ready, :after_request_complete,
                  :refork_condition, :after_worker_timeout, :after_worker_hard_timeout, :after_monitor_ready, :after_child_ready, :refork_max_unavailable,
                  :max_consecutive_spawn_errors, :retire_idle_mold_after

    attr_reader :logger, :version
    include Pitchfork::SocketHelper
    include Pitchfork::HttpResponse

    # all bound listener sockets
    # note: this is public used by raindrops, but not recommended for use
    # in new projects
    LISTENERS = Listeners.new

    NOOP = '.'

    # Creates a working server on host:port (strange things happen if
    # port isn't a Number).  Use HttpServer::run to start the server and
    # HttpServer.run.join to join the thread that's processing
    # incoming requests on the socket.
    def initialize(app, options = {})
      @version = 0
      @exit_status = 0
      @app = app
      @respawn = false
      @graceful_shutdown = true
      @refork_max_unavailable = nil
      @consecutive_spawn_errors = 0
      @max_consecutive_spawn_errors = nil
      @last_check = Pitchfork.time_now
      @retire_idle_mold_after = nil
      @settled_since = nil
      @mold_retired = false
      @mold_requested_at = nil
      @mold_candidates = []
      @promotion_lock = Flock.new("pitchfork-promotion")
      Info.keep_io(@promotion_lock)

      options = options.dup
      @ready_pipe = options.delete(:ready_pipe)
      options[:use_defaults] = true
      self.config = Pitchfork::Configurator.new(options)
      self.listener_opts = {}

      proc_name role: 'monitor', status: ARGV.join(' ')

      # We use @control_socket differently in the monitor and worker processes:
      #
      # * The monitor process never closes or reinitializes this once
      # initialized.  Signal handlers in the monitor process will write to
      # it to wake up the monitor from IO.select in exactly the same manner
      # djb describes in https://cr.yp.to/docs/selfpipe.html
      #
      # * The workers immediately close the pipe they inherit.  See the
      # Pitchfork::Worker class for the pipe workers use.
      @control_socket = []
      @children = Children.new
      @sig_queue = [] # signal queue used for self-piping
      @spawned_pids = {}
      @pid = nil

      # we try inheriting listeners first, so we bind them later.
      # we don't write the pid file until we've bound listeners in case
      # pitchfork was started twice by mistake.  Even though our #pid= method
      # checks for stale/existing pid files, race conditions are still
      # possible (and difficult/non-portable to avoid) and can be likely
      # to clobber the pid if the second start was in quick succession
      # after the first, so we rely on the listener binding to fail in
      # that case.  Some tests (in and outside of this source tree) and
      # monitoring tools may also rely on pid files existing before we
      # attempt to connect to the listener(s)
      config.commit!(self, :skip => [:listeners, :pid])
      @orig_app = app
      # list of signals we care about and trap in monitor.
      @queue_sigs = [ :QUIT, :INT, :TERM, :USR1, :USR2, :TTIN, :TTOU ]
    end

    # Runs the thing.  Returns self so you can run join on it
    def start(sync = true)
      Pitchfork.enable_child_subreaper # noop if not supported

      restart_state = ENV.delete("PITCHFORK_RESTART_STATE")
      if restart_state
        restart_state = Marshal.load(restart_state.unpack1("m0"))
        logger.info "monitor v=#{restart_state[:version]} initializing with inherited state"
      else
        restart_state = {}
      end

      if restart_state[:version]
        @version = restart_state[:version]
      end

      if working_directory
        real_pwd = File.realpath(Dir.pwd)
        real_working_directory = File.realpath(working_directory)

        if real_pwd != real_working_directory
          logger.info("monitor v=#{@version} chdir #{File.realpath(working_directory)}")
          Dir.chdir(real_working_directory)
        end
      end

      if restart_state[:sig_queue]
        @sig_queue = [*restart_state[:sig_queue], *@sig_queue]
      end

      if restart_state[:shared_memory_fds]
        SharedMemory.reopen(restart_state[:shared_memory_fds])
      end
      SharedMemory.preallocate_pages(worker_processes)
      Info.workers_count = worker_processes

      # This socketpair is used to wake us up from select(2) in #join when signals
      # are trapped.  See trap_deferred.
      # It's also used by newly spawned children to send their soft_signal pipe
      # to the monitor when they are spawned.
      if fds = restart_state[:control_socket_fds]
        @control_socket.replace(Pitchfork.socketpair_for_fds(fds))
      else
        @control_socket.replace(Pitchfork.socketpair)
      end
      @control_socket[0].enable_credentials!
      Info.keep_ios(@control_socket)
      @monitor_pid = $$

      if restart_state[:children]
        @children = Children.load(restart_state[:children])
        @children.close_on_exec = true
      end

      # setup signal handlers before writing pid file in case people get
      # trigger happy and send signals as soon as the pid file exists.
      # Note that signals don't actually get handled until the #join method
      @queue_sigs.each { |sig| trap(sig) { @sig_queue << sig; awaken_monitor } }
      trap(:CHLD) { awaken_monitor }

      if restart_state[:listeners]
        @inherited_listeners = Hash.new { |h, k| h[k] = [] }
        Listeners.load(restart_state[:listeners]).each do |socket|
          @inherited_listeners[sock_name(socket)] << socket
        end
      end
      bind_listeners!

      if REFORKING_AVAILABLE
        spawn_initial_mold
        return self if wait_for_pending_workers == StopIteration
        unless @children.mold
          raise BootFailure, "The initial mold failed to boot"
        end
      else
        mold = Worker.new(nil, pid: $$)
        build_app!
        SharedMemory.current_version = @version
        mold.promoted!(@spawn_timeout)
        after_mold_fork&.call(self, mold)
        safe_run_callback(@after_child_ready, "after_child_ready", self, mold)
      end

      if sync
        spawn_missing_workers
        # We could just return here as we'd register them later in #join.
        # However a good part of the test suite assumes #start only return
        # once all initial workers are spawned.
        return self if wait_for_pending_workers == StopIteration
      end

      @after_monitor_ready&.call(self)

      self
    end

    def logger=(obj)
      Pitchfork::HttpParser::DEFAULTS["rack.logger"] = @logger = obj
    end

    # add a given address to the +listeners+ set, idempotently
    # Allows workers to add a private, per-process listener via the
    # after_worker_fork hook.  Very useful for debugging and testing.
    # +:tries+ may be specified as an option for the number of times
    # to retry, and +:delay+ may be specified as the time in seconds
    # to delay between retries.
    # A negative value for +:tries+ indicates the listen will be
    # retried indefinitely, this is useful when workers belonging to
    # different monitors are spawned during a transparent upgrade.
    def listen(address, opt = listener_opts[address] || {})
      address = config.expand_addr(address)
      return if String === address && listener_names.include?(address)

      opt = opt.dup
      delay = opt[:delay] || 0.5
      tries = opt[:tries] || 5
      queues = opt[:queues] ||= 1
      opt[:reuseport] = true if queues > 1

      begin
        io = bind_listen(address, opt, @inherited_listeners)
        unless TCPServer === io || UNIXServer === io
          io.autoclose = false
          io = server_cast(io)
        end
        logger.info "listening on addr=#{sock_name(io)} fd=#{io.fileno}"
        Info.keep_io(io)
        LISTENERS << io unless queues > 1
        io
      rescue Errno::EADDRINUSE => err
        logger.error "adding listener failed addr=#{address} (in use)"
        raise err if tries == 0
        tries -= 1
        logger.error "retrying in #{delay} seconds " \
                     "(#{tries < 0 ? 'infinite' : tries} tries left)"
        sleep(delay)
        retry
      rescue => err
        logger.fatal "error adding listener addr=#{address}"
        raise err
      end

      if queues > 1
        ios = [io]

        (queues - 1).times do
          io = bind_listen(address, opt, @inherited_listeners)
          unless TCPServer === io || UNIXServer === io
            io.autoclose = false
            io = server_cast(io)
          end
          logger.info "listening on addr=#{sock_name(io)} fd=#{io.fileno} (SO_REUSEPORT)"
          Info.keep_io(io)
          ios << io
        rescue => err
          logger.fatal "error adding listener addr=#{address}"
          raise err
        end

        io = Listeners::Group.new(ios, queues_per_worker: opt[:queues_per_worker] || queues - 1)
        LISTENERS << io
      end

      io
    end

    # monitors children and receives signals forever
    # (or until a termination signal is sent).  This handles signals
    # one-at-a-time time and we'll happily drop signals in case somebody
    # is signalling us too often.
    def join
      @respawn = !SharedMemory.shutting_down?

      proc_name role: 'monitor', status: ARGV.join(' ')

      if @ready_pipe
        begin
          @ready_pipe.syswrite($$.to_s)
        rescue => e
          logger.warn("grandparent died too soon?: #{e.message} (#{e.class})")
        end
        @ready_pipe = @ready_pipe.close rescue nil
      end
      until SharedMemory.shutting_down?
        begin
          if monitor_loop == StopIteration
            break
          end
        rescue => e
          Pitchfork.log_error(@logger, "monitor loop error", e)
        end
      end
      stop
      logger.info "monitor complete status=#{@exit_status}"
      @exit_status
    end

    def monitor_loop(sleep = true)
      reap_all_workers

      if REFORKING_AVAILABLE && @respawn && @children.molds.empty? && !(@mold_retired && @children.workers_count > 0)
        logger.info("No mold alive, shutting down")
        @exit_status = 1
        @sig_queue << :TERM
        @respawn = false
      end

      case message = @sig_queue.shift
      when nil
        if @respawn
          # Spawn missing workers first so that `murder_lazy_workers` can consider their spawn timeout
          # when computing how long to sleep.
          maintain_worker_count
          restart_outdated_workers
          retire_idle_mold
        end

        # avoid murdering workers after our monitor process (or the
        # machine) comes out of suspend/hibernation
        if (@last_check + @timeout) >= (@last_check = Pitchfork.time_now)
          sleep_time = murder_lazy_workers
          sleep_time = [sleep_time, 1].min if @settled_since || @mold_requested_at
          if @max_consecutive_spawn_errors && @consecutive_spawn_errors > @max_consecutive_spawn_errors && !SharedMemory.shutting_down?
            logger.fatal("#{@consecutive_spawn_errors} consecutive failures to spawn children, aborting - broken after_worker_fork callback?")
            @exit_status = 1
            request_shutdown(false)
            return StopIteration
          end
        else
          sleep_time = @timeout/2.0 + 1
          @logger.debug("waiting #{sleep_time}s after suspend/hibernation")
        end

        monitor_sleep(sleep_time) if sleep
      else
        monitor_handle_message(message)
      end
    end

    def monitor_handle_message(message)
      case message
      when :QUIT, :TERM, :INT
        graceful = message != :INT
        request_shutdown(graceful)
        logger.info "#{message} received, starting #{graceful ? 'graceful' : 'immediate'} shutdown"
        return StopIteration
      when :USR1 # trigger a hot restart
        if SharedMemory.shutting_down?
          logger.error "Can't trigger a restart as the server is shutting down"
        else
          trigger_restart
        end
      when :USR2 # trigger a promotion
        if @respawn
          trigger_refork
        else
          logger.error "Can't trigger a refork as the server is shutting down"
        end
      when :TTIN
        self.worker_processes += 1
      when :TTOU
        self.worker_processes -= 1 if self.worker_processes > 0
      when Message::ProcessReaped
        unless try_reaping_worker(message.status)
          logger.info("reaped unknown subprocess #{message.status.inspect}")
        end
      when Message::WorkerSpawned, Message::MoldSpawned, Message::ServiceSpawned
        unless valid_spawned_message?(message)
          logger.error("rejecting invalid spawn message #{message.inspect}")
          message.pipe.close if message.pipe.is_a?(IO) && !message.pipe.closed?
          return
        end
        if worker = @children.update(message)
          logger.info("#{worker.to_log} spawned")
        else
          nr = message.respond_to?(:nr) ? message.nr : nil
          logger.error("worker=#{nr} gen=#{message.version}.#{message.generation} pid=#{message.pid} spawned but slot is taken (abandoned worker?), killing")

          # Send SIGINT for immediate shutdown so that shared state isn't reset on exit.
          MessageSocket.new(message.pipe).try_send_message(Message::SoftKill.new(Signal.list.fetch("INT")))
          message.pipe.close
        end
      when Message::MoldReady
        return unless message.pid.is_a?(Integer) && message.pid > 0
        unless new_mold = @children.update(message)
          logger.info("mold pid=#{message.pid} ready but already reaped, ignoring")
          return
        end

        # current_mold may not be new_mold if there was a race
        # between refork and restart.
        if new_mold != @children.mold
          logger.info("#{new_mold.to_log} ready but outdated, terminating it")
          new_mold.soft_kill(:TERM)
        else
          @consecutive_spawn_errors = 0
          @mold_retired = false
          @mold_requested_at = nil
          @mold_candidates.clear
          logger.info("#{new_mold.to_log} ready")
          SharedMemory.current_generation = new_mold.generation
          SharedMemory.current_version = new_mold.version

          @children.molds.each do |mold|
            if mold != new_mold
              logger.info("Terminating old #{mold.to_log}")
              mold.soft_kill(:TERM)
            end
          end
          safe_run_callback(@after_child_ready, "after_child_ready", self, new_mold)
        end
      when Message::WorkerReady, Message::ServiceReady
        return unless message.pid.is_a?(Integer) && message.pid > 0
        @consecutive_spawn_errors = 0
        child = @children.fetch(message.pid) rescue nil
        safe_run_callback(@after_child_ready, "after_child_ready", self, child) if child
      else
        logger.error("Unexpected message in sig_queue #{message.inspect}")
      end
    end

    # Terminates all workers, but does not exit monitor process
    def stop(graceful = true)
      proc_name role: 'monitor', status: 'shutting down'
      @respawn = false
      request_shutdown(graceful)
      wait_for_pending_workers(stop_on_signal: false)
      Pitchfork.close_listeners

      limit = Pitchfork.time_now + timeout
      until @children.empty? || Pitchfork.time_now > limit
        if @graceful_shutdown
          @children.soft_kill_all(:TERM)
        else
          @children.hard_kill_all(:INT)
        end
        monitor_sleep(0.1)
        monitor_loop(false)
      end

      @children.each do |child|
        if child.pid
          @children.hard_kill(@timeout_signal.call(child.pid), child)
        end
      end
      @promotion_lock.unlink
    end

    def worker_exit(worker)
      logger.info "#{worker.to_log} exiting"
      proc_name status: "exiting"

      safe_run_callback(@before_worker_exit, "before_worker_exit", self, worker)
      Process.exit
    end

    def service_exit(service)
      logger.info "#{service.to_log} exiting"
      proc_name status: "exiting"

      safe_run_callback(@before_service_worker_exit, "before_service_worker_exit", self, service)
      Process.exit
    end

    def rewindable_input
      Pitchfork::HttpParser.input_class.method_defined?(:rewind)
    end

    def rewindable_input=(bool)
      Pitchfork::HttpParser.input_class = bool ?
                                  Pitchfork::TeeInput : Pitchfork::StreamInput
    end

    def client_body_buffer_size
      Pitchfork::TeeInput.client_body_buffer_size
    end

    def client_body_buffer_size=(bytes)
      Pitchfork::TeeInput.client_body_buffer_size = bytes
    end

    def check_client_connection
      Pitchfork::HttpParser.check_client_connection
    end

    def check_client_connection=(bool)
      Pitchfork::HttpParser.check_client_connection = bool
    end

    private

    def request_shutdown(graceful)
      @graceful_shutdown = false unless graceful
      SharedMemory.shutting_down!
    end

    def refork_max_unavailable
      @refork_max_unavailable ||= (worker_processes * 0.1).ceil
    end

    # wait for a signal handler to wake us up and then consume the pipe
    def monitor_sleep(sec)
      @control_socket[0].wait(sec) or return
      result = @control_socket[0].recvmsg_nonblock(exception: false, with_sender_pid: true)
      return unless result.is_a?(Array)

      message, sender_pid = result
      return if message == NOOP

      if @control_socket[0].credentials_enabled? && !valid_sender_credentials?(message, sender_pid)
        logger.error("rejecting control message with mismatched sender pid=#{sender_pid.inspect}: #{message.inspect}")
        if message.respond_to?(:pipe) && message.pipe.is_a?(IO) && !message.pipe.closed?
          message.pipe.close
        end
        return
      end

      @sig_queue << message
    end

    def valid_sender_credentials?(message, sender_pid)
      return true unless message.is_a?(Message)
      return false unless sender_pid.is_a?(Integer) && sender_pid > 0

      case message
      when Message::ProcessReaped
        sender_pid == Process.pid
      when Message::WorkerSpawned, Message::MoldSpawned, Message::ServiceSpawned,
           Message::WorkerReady, Message::MoldReady, Message::ServiceReady
        message.pid == sender_pid
      else
        false
      end
    end

    def valid_spawned_message?(message)
      pid = message.pid
      return false unless pid.is_a?(Integer) && pid > 0 && pid != Process.pid
      return false unless message.generation.is_a?(Integer) && message.version.is_a?(Integer)
      return false unless message.pipe.is_a?(IO)

      case message
      when Message::WorkerSpawned
        return false unless message.nr.is_a?(Integer) && message.nr >= 0
      when Message::MoldSpawned
        return false unless REFORKING_AVAILABLE && message.nr.nil?
      end

      return true if REFORKING_AVAILABLE # authenticated via SCM_CREDENTIALS in monitor_sleep
      return true if @children.include?(pid)

      expected = @spawned_pids.delete(pid)
      case message
      when Message::WorkerSpawned
        return true if expected == message.nr
      when Message::ServiceSpawned
        return true if expected == :service
      end

      # Handle a child forked immediately before a USR1 restart.
      return false unless @children.pending_workers?
      return true if @sig_queue.any? { |m| m.is_a?(Message::ProcessReaped) && m.status.respond_to?(:pid) && m.status.pid == pid }

      wpid, status = Process.waitpid2(pid, Process::WNOHANG)
      if wpid
        reaped = Message::ProcessReaped.new(status)
        if @control_socket[1].sendmsg_nonblock(reaped, exception: false) == :wait_writable
          @sig_queue << reaped
        end
      end
      true
    rescue Errno::ECHILD
      false
    end

    def awaken_monitor
      return if $$ != @monitor_pid
      @control_socket[1].sendmsg_nonblock(NOOP, exception: false) # wakeup monitor process from select
    end

    # reaps all unreaped workers
    def reap_all_workers
      loop do
        wpid, status = Process.waitpid2(-1, Process::WNOHANG)
        wpid or return

        unless try_reaping_worker(status)
          # We may not have yet processed the WorkerSpawned message, so let's queue that event.
          message = Message::ProcessReaped.new(status)
          case @control_socket[1].sendmsg_nonblock(message, exception: false)
          when :wait_writable
            @sig_queue << message # fallback
          end
        end
      rescue Errno::ECHILD
        break
      end
    end

    def try_reaping_worker(status)
      worker = @children.reap(status.pid) and worker.close rescue nil
      if worker
        @spawned_pids.delete(status.pid)
        reap_worker(worker, status)
        true
      end
    end

    def reap_worker(worker, status)
      unless worker.ready?
        @consecutive_spawn_errors += 1
      end
      worker.reaped!

      run_callback!(@after_worker_exit, "after_worker_exit", self, worker, status)

      if worker.mold? && @children.mold != worker && worker.version > (@children.mold&.version || 0)
        logger.error("#{worker.to_log} crashed before being ready, restart cancelled")
      end
    end

    # forcibly terminate all workers that haven't checked in in timeout seconds.  The timeout is implemented using an unlinked File
    def murder_lazy_workers
      now = Pitchfork.time_now(true)
      next_sleep = @timeout - 1

      @children.each do |child|
        deadline = child.deadline
        if 0 == deadline # worker is idle
          next
        elsif deadline > now # worker still has time
          time_left = deadline - now
          if time_left < next_sleep
            next_sleep = time_left
          end
          next
        else # worker is out of time
          next_sleep = 0
          child.deadline = now + 1
          hard_timeout(child)
        end
      end

      next_sleep <= 0 ? 1 : next_sleep
    end

    def hard_timeout(child)
      if child.pid.nil? # Not yet registered, likely never spawned
        @consecutive_spawn_errors += 1
        logger.error "#{child.to_log} timed out during spawn, abandoning"
        @spawned_pids.delete_if { |_, slot| slot == (child.service? ? :service : child.nr) }
        @children.abandon(child)
        return
      end

      unless child.mold?
        safe_run_callback(@after_worker_hard_timeout, "after_worker_hard_timeout", self, child)
      end

      logger.error "#{child.to_log} timed out, killing"
      @children.hard_kill(@timeout_signal.call(child.pid), child) # take no prisoners for hard timeout violations
    end

    def trigger_restart
      # We must handle all the Message instances in the sig queue, as they could contain sockets or
      # other FD we can't marshal down to the next process.
      # It is OK to handle them out of order as they don't have any dependency with regular signals.
      # Signals will be handled by the new monitor.
      @sig_queue.reject! do |message|
        if message.is_a?(Message)
          monitor_handle_message(message)
          true
        else
          false
        end
      end

      with_unbundled_env do
        SharedMemory.close_on_exec = false
        @control_socket.map {|s| s.close_on_exec = false }
        @children.close_on_exec = false
        LISTENERS.close_on_exec = false

        state = {
          shared_memory_fds: SharedMemory.fds,
          control_socket_fds: @control_socket.map(&:fileno),
          children: @children.dump,
          listeners: LISTENERS.dump,
          version: @version + 1,
          sig_queue: @sig_queue,
        }
        env = { "PITCHFORK_RESTART_STATE" => [Marshal.dump(state)].pack("m0") }
        chdir = File.realpath(working_directory)
        cmd = [*restart_command, *restart_command_argv]
        logger.info "monitor v=#{@version} reexecuting pwd=#{chdir} cmd=#{cmd.inspect}"
        Process.exec(env, *cmd, chdir: chdir)
      end
    end

    def with_unbundled_env(&block)
      if defined?(Bundler)
        Bundler.with_unbundled_env(&block)
      else
        yield
      end
    end

    def trigger_refork
      unless REFORKING_AVAILABLE
        logger.error("This system doesn't support PR_SET_CHILD_SUBREAPER, can't refork")
      end

      unless @children.pending_promotion?
        if new_mold = @children.fresh_workers.first
          @children.promote(new_mold)
        else
          logger.error("No children at all???")
        end
      end
    end

    def after_fork_internal
      @promotion_lock.at_fork
      @spawned_pids.clear
      @control_socket[0].close unless @control_socket[0].to_io.closed? # monitor-only read end
      @children&.each(&:close)
      @children = nil
      @ready_pipe.close if @ready_pipe
      Pitchfork::Configurator::RACKUP.clear
      @ready_pipe = nil

      # The OpenSSL PRNG is seeded with only the pid, and apps with frequently
      # dying workers can recycle pids
      OpenSSL::Random.seed(rand.to_s) if defined?(OpenSSL::Random)
    end

    def spawn_workers_from_mold(workers)
      if REFORKING_AVAILABLE
        if mold = @children.mold
          # On larger app, the fork call necessary to spawn a worker can take hundreds of milliseconds
          # so we're giving some extra spawn timeout when spawning more than a single worker.
          workers.each_with_index do |worker, i|
            worker.update_deadline(@spawn_timeout + (i * 0.25))
          end

          if mold.spawn_workers(workers)
            workers.each { |worker| @children.register(worker) }
          else
            @logger.error("Failed to send a spawn_workers command to #{mold.to_log}")
            workers.each(&:reaped!)
          end
        else
          @logger.error("Failed to send a spawn_workers command: no active mold")
        end
      else
        workers.each do |worker|
          worker.update_deadline(@spawn_timeout)
          spawn_worker(worker)
          @children.register(worker)
        end
      end
    end

    def spawn_worker(worker)
      logger.info("#{worker.to_log} spawning...")

      # We set the deadline before spawning the child so that if for some
      # reason it gets stuck before reaching the worker loop,
      # the monitor process will kill it.
      worker.update_deadline(@spawn_timeout)

      @before_fork&.call(self)
      pid = fork_sibling("spawn_worker") do
        worker.pid = Process.pid

        after_fork_internal
        worker_loop(worker)
        worker_exit(worker)
      end
      @spawned_pids[pid] = worker.nr unless REFORKING_AVAILABLE

      worker
    end

    def service_loop(service)
      readers = init_service_process(service)
      waiter = prep_readers(readers)

      ready = readers.dup

      run_callback!(@before_service_worker_ready, "before_service_worker_ready", self, service)

      service.notify_ready(@control_socket[1])
      proc_name status: "ready"

      while readers[0]
        begin
          service.update_deadline(@timeout)
          while sock = ready.shift
            # Pitchfork::Worker#accept_nonblock is not like accept(2) at all,
            # but that will return false
            client = sock.accept_nonblock(exception: false)

            case client
            when false, :wait_readable
              # no message, keep looping
            end

            service.update_deadline(@timeout)
          end

          # timeout so we can update .deadline and keep parent from SIGKILL-ing us
          service.update_deadline(@timeout)


          waiter.get_readers(ready, readers, @timeout * 500) # to milliseconds, but halved
        rescue => e
          Pitchfork.log_error(@logger, "listen loop error", e) if readers[0]
        end
      end
    end

    def spawn_service_from_mold(service)
      service.update_deadline(@spawn_timeout)

      if REFORKING_AVAILABLE
        if @children.mold&.spawn_service(service)
          @children.register_service(service)
        else
          @logger.error("Failed to send a spawn_service command")
          service.reaped!
        end
      else
        spawn_service(service)
        @children.register_service(service)
      end
    end

    def spawn_service(service)
      logger.info("#{service.to_log} spawning...")

      # We set the deadline before spawning the child so that if for some
      # reason it gets stuck before reaching the worker loop,
      # the monitor process will kill it.
      service.update_deadline(@spawn_timeout)
      @before_fork&.call(self)
      pid = fork_sibling("spawn_service") do
        service.pid = Process.pid

        after_fork_internal
        service_loop(service)
        service_exit(service)
      end
      @spawned_pids[pid] = :service unless REFORKING_AVAILABLE

      service
    end

    def spawn_initial_mold
      mold = Worker.new(nil, version: @version)
      mold.create_socketpair!
      mold.pid = Pitchfork.clean_fork(setpgid: setpgid) do
        proc_name role: "(#{mold.version}.#{mold.generation}) mold", status: "init"
        mold.pid = Process.pid
        @promotion_lock.try_lock
        @control_socket[0].close unless @control_socket[0].to_io.closed?
        @children&.each(&:close)
        @children = nil
        @sig_queue.clear
        @ready_pipe&.close
        @ready_pipe = nil
        Pitchfork::Configurator::RACKUP.clear
        OpenSSL::Random.seed(rand.to_s) if defined?(OpenSSL::Random)
        mold.after_fork_in_child
        build_app!
        mold.start_promotion(@control_socket[1])
        mold_loop(mold)
      end
      @promotion_lock.at_fork
      @children.register_mold(mold)
    end

    def spawn_missing_workers
      if REFORKING_AVAILABLE
        unless @children.mold
          request_mold if @mold_retired
          return
        end

        version = @children.mold&.version || 0
        generation = @children.mold&.generation || 0
      else
        version = @version
        generation = 0
      end

      # Only the monitor resets shared state; the mold attaches to the same slots.
      if @before_service_worker_ready && !@children.service
        service = Worker.new(nil, service: true, version: version, generation: generation)
        service.reset_state!
        spawn_service_from_mold(service)
      end

      worker_nr = -1
      missing_workers = []


      until (worker_nr += 1) == @worker_processes
        if @children.nr_alive?(worker_nr)
          next
        end

        worker = Worker.new(worker_nr, version: version, generation: generation)
        worker.reset_state!
        missing_workers << worker
      end

      unless missing_workers.empty?
        spawn_workers_from_mold(missing_workers)
      end
    rescue => e
      @logger.error(e) rescue nil
      exit!
    end

    def wait_for_pending_workers(stop_on_signal: true)
      while @children.pending_workers?
        monitor_sleep(0.5)
        if monitor_loop(false) == StopIteration && stop_on_signal
          return StopIteration
        end
      end
    end

    def maintain_worker_count
      off = @children.workers_count - worker_processes

      if off < 0
        spawn_missing_workers
      else
        if @before_service_worker_ready && !@children.service
          spawn_missing_workers
        end

        if off > 0
          @children.each_worker do |worker|
            if worker.nr >= worker_processes
              if worker.soft_kill(:TERM)
                logger.info("Sent SIGTERM to #{worker.to_log}")
              else
                logger.info("Failed to send SIGTERM to #{worker.to_log}")
              end
            end
          end
        end
      end
    end

    def retire_idle_mold
      return unless REFORKING_AVAILABLE && @retire_idle_mold_after

      mold = @children.mold
      unless mold && @children.workers_count == worker_processes && worker_processes > 0 && @children.settled?
        @settled_since = nil
        return
      end

      now = Pitchfork.time_now
      @settled_since ||= now
      return if now - @settled_since < @retire_idle_mold_after

      if mold.soft_kill(:TERM)
        logger.info("#{mold.to_log} idle for #{@retire_idle_mold_after}s, retiring it")
        @mold_retired = true
        @settled_since = nil
      end
    end

    def request_mold
      now = Pitchfork.time_now
      return if @children.pending_promotion?
      return if @mold_requested_at && now - @mold_requested_at < @spawn_timeout

      if @mold_candidates.empty?
        @mold_candidates = @children.workers.select { |w| w.pid && w.ready? && !w.exiting? }.sort_by { |w| w.busy? ? 1 : 0 }
      end

      if candidate = @mold_candidates.shift
        @mold_requested_at = now
        logger.info("no mold to spawn missing workers from, asking #{candidate.to_log} to promote itself")
        @children.promote(candidate)
      end
    end

    def restart_outdated_workers
      # If we're already in the middle of forking a new generation, we just continue
      return if REFORKING_AVAILABLE && !@children.mold

      # We don't shutdown any outdated worker if any worker is already being
      # spawned or a worker is exiting. Only 10% of workers can be reforked at
      # once to minimize the impact on capacity.
      workers_to_restart = refork_max_unavailable - @children.restarting_workers_count

      if service = @children.service
        if service.outdated?
          if service.soft_kill(:TERM)
            logger.info("Sent SIGTERM to #{service.to_log}")
          else
            logger.info("Failed to send SIGTERM to #{service.to_log}")
          end
        end
      end

      if workers_to_restart > 0
        outdated_workers = @children.workers.select { |w| !w.exiting? && w.outdated? }

        # Restart the most outdated workers first, can happen if a
        # restart or refork was triggered before the previous one was
        # done fully rolling out.
        # NB: Array#sort_by isn't guaranteed stable so we use the original order as the
        # last ordering criteria.
        indexes = outdated_workers.each_with_index.to_h
        outdated_workers = outdated_workers.sort_by { |w| [w.version, w.generation, indexes[w]] }

        outdated_workers.each do |worker|
          if worker.soft_kill(:TERM)
            logger.info("Sent SIGTERM to #{worker.to_log}")
            workers_to_restart -= 1
          else
            logger.info("Failed to send SIGTERM to #{worker.to_log}")
          end
          break if workers_to_restart <= 0
        end
      end
    end

    # if we get any error, try to write something back to the client
    # assuming we haven't closed the socket, but don't get hung up
    # if the socket is already closed or broken.  We'll always ensure
    # the socket is closed at the end of this function
    def handle_error(client, e, response_written)
      code = case e
      when EOFError,Errno::ECONNRESET,Errno::EPIPE,Errno::ENOTCONN
        # client disconnected on us and there's nothing we can do
      when Pitchfork::RequestURITooLongError
        414
      when Pitchfork::RequestEntityTooLargeError
        413
      when Pitchfork::HttpParserError # try to tell the client they're bad
        400
      else
        Pitchfork.log_error(@logger, "app error", e)
        500
      end
      if code && !response_written
        client.write_nonblock(err_response(code, @request.response_start_sent), exception: false)
      end
      client.close
    rescue
    end

    def e103_response_write(client, headers)
      rss = @request.response_start_sent
      buf = (rss ? "103 Early Hints\r\n" : "HTTP/1.1 103 Early Hints\r\n").b
      headers.each { |key, value| append_header(buf, key, value) }
      buf << (rss ? "\r\nHTTP/1.1 " : "\r\n")
      client.write(buf)
    end

    def e100_response_write(client, env)
      client.write(@request.response_start_sent ?
                   "100 Continue\r\n\r\nHTTP/1.1 " :
                   "HTTP/1.1 100 Continue\r\n\r\n")
      env.delete('HTTP_EXPECT')
    end

    # once a client is accepted, it is processed in its entirety here
    # in 3 easy steps: read request, call app, write app response
    def process_client(client, worker, timeout_handler)
      accepted_at = Process.clock_gettime(Process::CLOCK_REALTIME)
      response_written = false
      env = nil
      @request = Pitchfork::HttpParser.new
      env = @request.read(client)

      status = "requests: #{worker.requests_count}, processing: #{env["PATH_INFO"]}"
      if request_id = env["HTTP_X_REQUEST_ID"]
        status += ", request_id: #{request_id}"
      end
      proc_name status: status

      env["pitchfork.worker"] = worker
      env["pitchfork.accepted_at"] = accepted_at
      timeout_handler.rack_env = env
      env["pitchfork.timeout"] = timeout_handler

      if early_hints
        env["rack.early_hints"] = lambda do |headers|
          e103_response_write(client, headers)
        end
      end

      env["rack.response_finished"] = env["rack.after_reply"] = []

      status, headers, body = @app.call(env)

      begin
        return env if @request.hijacked?

        if 100 == status.to_i
          e100_response_write(client, env)
          status, headers, body = @app.call(env)
          return env if @request.hijacked?
        end
        @request.headers? or headers = nil
        http_response_write(client, status, headers, body, @request)
        response_written = true
      ensure
        body.respond_to?(:close) and body.close
      end

      unless client.closed? # rack.hijack may've close this for us
        begin
          client.shutdown # in case of fork() in Rack app
        rescue Errno::ENOTCONN
        end
        client.close # flush and uncork socket immediately, no keepalive
      end
      env
    rescue => application_error
      handle_error(client, application_error, response_written)
      env
    ensure
      if env
        env["rack.response_finished"].reverse_each do |callback|
          if callback.arity == 0
            callback.call
          else
            callback.call(env, status, headers, application_error)
          end
        rescue => callback_error
          Pitchfork.log_error(@logger, "rack.after_reply error", callback_error)
        end
      end
      timeout_handler.finished
    end

    def nuke_listeners!(readers)
      # only called from the worker, ordering is important here
      tmp = readers.dup
      readers.replace([false]) # ensure worker does not continue ASAP
      tmp.each { |io| io.close rescue nil } # break out of IO.select
    end

    def reset_signal_handlers
      [:QUIT, :TERM, :INT].each { |sig| trap(sig) { exit!(0) } }
    end

    def register_child_and_exit_if_shutting_down(child)
      # Register first so the monitor can account for the child during shutdown.
      child.register_to_monitor(@control_socket[1])
      exit!(0) if SharedMemory.shutting_down?
    end

    # gets rid of stuff the worker has no business keeping track of
    # to free some resources and drops all sig handlers.
    # traps for USR2, and HUP may be set in the after_worker_fork/after_mold_fork Procs
    # by the user.
    def init_worker_process(worker)
      proc_name role: "(#{worker.version}.#{worker.generation}) worker[#{worker.nr}]", status: "init"
      worker.reset
      register_child_and_exit_if_shutting_down(worker)
      # we'll re-trap :QUIT and :TERM later for graceful shutdown iff we accept clients
      exit_sigs = [ :QUIT, :TERM, :INT ]
      exit_sigs.each { |sig| trap(sig) { exit!(0) } }
      exit!(0) if (@sig_queue & exit_sigs)[0]
      (@queue_sigs - exit_sigs).each { |sig| trap(sig, nil) }
      trap(:CHLD, 'DEFAULT')
      @sig_queue.clear
      @children = nil

      run_callback!(after_worker_fork, "after_worker_fork", self, worker) # can drop perms and create listeners
      LISTENERS.each { |sock| sock.close_on_exec = true }

      @config = nil
      @listener_opts = @orig_app = nil
      readers = LISTENERS.for_worker(worker.nr)
      readers << worker
      trap(:QUIT) { nuke_listeners!(readers) }
      trap(:TERM) { nuke_listeners!(readers) }
      trap(:INT) { nuke_listeners!(readers); exit!(0) }
      readers
    end

    def init_service_process(service)
      proc_name role: "(#{service.version}.#{service.generation}) service", status: "init"
      @sig_queue.clear
      @children = nil
      Pitchfork.close_listeners # Don't appear as listening to incoming requests
      register_child_and_exit_if_shutting_down(service)
      readers = [service]
      trap(:QUIT) { nuke_listeners!(readers) }
      trap(:TERM) { nuke_listeners!(readers) }
      trap(:INT) { nuke_listeners!(readers); exit!(0) }
      readers
    end

    def init_mold_process(mold)
      proc_name role: "(#{mold.version}.#{mold.generation}) mold", status: "init"
      run_callback!(after_mold_fork, "after_mold_fork", self, mold)
      readers = [mold]
      trap(:QUIT) { nuke_listeners!(readers) }
      trap(:TERM) { nuke_listeners!(readers) }
      trap(:INT) { nuke_listeners!(readers); exit!(0) }
      readers
    end

    if Pitchfork.const_defined?(:Waiter)
      def prep_readers(readers)
        case @poller
        when :epoll_exclusive
          Info.keep_io(Waiter.prep_readers(readers, true))
        when :epoll
          Info.keep_io(Waiter.prep_readers(readers, false))
        else
          Pitchfork::SelectWaiter.new
        end
      end
    else
      def prep_readers(_readers)
        Pitchfork::SelectWaiter.new
      end
    end

    # runs inside each forked worker, this sits around and waits
    # for connections and doesn't die until the parent dies (or is
    # given a INT, QUIT, or TERM signal)
    def worker_loop(worker)
      readers = init_worker_process(worker)
      waiter = prep_readers(readers)

      ready = readers.dup
      run_callback!(@after_worker_ready, "after_worker_ready", self, worker)

      worker.notify_ready(@control_socket[1])
      proc_name status: "ready"

      while readers[0]
        begin
          worker.update_deadline(@timeout)
          while sock = ready.shift
            # Pitchfork::Worker#accept_nonblock is not like accept(2) at all,
            # but that will return false
            client = sock.accept_nonblock(exception: false)

            case client
            when false, :wait_readable
              # no message, keep looping
            when Message::PromoteWorker
              if Info.fork_safe?
                spawn_mold(worker)
              else
                logger.error("#{worker.to_log} is no longer fork safe, can't refork")
              end
            when Message
              worker.update(client)
            else
              worker.busy = true
              timeout_handler = prepare_timeout(worker)
              request_env = process_client(client, worker, timeout_handler)
              if timeout_handler.timed_out?
                # before_worker_exit already ran in the timeout thread.
                logger.error("#{worker.to_log} SystemExit was swallowed by the application, exiting")
                Process.exit
              end

              if request_env
                worker.increment_requests_count
                safe_run_callback(@after_request_complete, "after_request_complete", self, worker, request_env)
              end
            end

            worker.busy = false
            worker.update_deadline(@timeout)
          end

          # timeout so we can update .deadline and keep parent from SIGKILL-ing us
          worker.update_deadline(@timeout)

          if @refork_condition && Info.fork_safe? && !worker.outdated?
            if @refork_condition.met?(worker, logger)
              proc_name status: "requests: #{worker.requests_count}, spawning mold"
              if spawn_mold(worker)
                logger.info("#{worker.to_log} refork condition met, promoting ourselves")
              end
              @refork_condition.backoff!
              # spawn_mold may have shortened our deadline to spawn_timeout, restore it before waiting for requests
              worker.update_deadline(@timeout)
            end
          end

          proc_name status: "requests: #{worker.requests_count}, waiting"
          waiter.get_readers(ready, readers, @timeout * 500) # to milliseconds, but halved
        rescue => e
          Pitchfork.log_error(@logger, "listen loop error", e) if readers[0]
        end
      end
    end

    def spawn_mold(worker)
      return false unless @promotion_lock.try_lock

      worker.update_deadline(@spawn_timeout)

      @before_fork&.call(self)

      begin
        fork_sibling("spawn_mold") do
          mold = Worker.new(nil, pid: Process.pid, generation: worker.generation, version: worker.version)
          mold.promote!(@spawn_timeout)
          mold.start_promotion(@control_socket[1])
          mold_loop(mold)
        end
      rescue
        # HACK: we need to call this on error or on no error, but not on throw
        # hence why we don't use `ensure`
        @promotion_lock.at_fork
        raise
      else
        @promotion_lock.at_fork # We let the spawned mold own the lock
      end
      true
    end

    def mold_loop(mold)
      readers = init_mold_process(mold)
      waiter = prep_readers(readers)
      @promotion_lock.unlock
      ready = readers.dup

      mold.finish_promotion(@control_socket[1])
      mold.ready = true
      proc_name status: "ready"

      while readers[0]
        begin
          mold.update_deadline(@timeout)
          while sock = ready.shift
            # Pitchfork::Worker#accept_nonblock is not like accept(2) at all,
            # but that will return false
            mold_handle_message(mold, sock.accept_nonblock(exception: false))
          end

          # timeout so we can .tick and keep parent from SIGKILL-ing us
          mold.update_deadline(@timeout)
          waiter.get_readers(ready, readers, @timeout * 500) # to milliseconds, but halved
        rescue => e
          Pitchfork.log_error(@logger, "mold loop error", e) if readers[0]
        end
      end
    end

    def mold_handle_message(mold, message)
      case message
      when false
        # no message, keep looping
      when Message::SpawnWorkers
        message.nrs.each do |nr|
          retries = 1
          mold.update_deadline(@timeout)
          worker = Worker.new(nr, generation: mold.generation, version: mold.version)
          begin
            spawn_worker(worker)
          rescue ForkFailure
            if retries > 0
              @logger.fatal("#{mold.to_log} failed to spawn #{worker.to_log}, retrying")
              retries -= 1
              retry
            else
              @logger.fatal("#{mold.to_log} failed to spawn #{worker.to_log} twice in a row - corrupted mold process?")
              Process.exit(1)
            end
          rescue => error
            raise BootFailure, error.message
          end
        end
      when Message::SpawnService
        retries = 1
        begin
          spawn_service(Pitchfork::Worker.new(nil, generation: mold.generation, version: mold.version, service: true))
        rescue ForkFailure
          if retries > 0
            @logger.fatal("#{mold.to_log} failed to spawn a service, retrying")
            retries -= 1
            retry
          else
            @logger.fatal("#{mold.to_log} failed to spawn a service twice in a row - corrupted mold process?")
            Process.exit(1)
          end
        rescue => error
          raise BootFailure, error.message
        end
      else
        logger.error("Unexpected mold message #{message.inspect}")
      end
    end

    # delivers a signal to a worker and fails gracefully if the worker
    # is no longer running.
    def kill_worker(signal, wpid)
      Process.kill(signal, wpid)
    rescue Errno::ESRCH
      worker = @children.reap(wpid) and worker.close rescue nil
    end

    def safe_run_callback(callback, name, *args)
      callback&.call(*args)
      true
    rescue => error
      Pitchfork.log_error(logger, "#{name} error", error)
      false
    end

    def run_callback!(callback, name, *args)
      unless safe_run_callback(callback, name, *args)
        Process.exit(1)
      end
    end

    # returns an array of string names for the given listener array
    def listener_names(listeners = LISTENERS)
      listeners.map { |io| sock_name(io) }
    end

    def build_app!
      return unless app.respond_to?(:arity)

      proc_name status: "booting"

      self.app = case app.arity
      when 0
        app.call
      when 2
        app.call(nil, self)
      when 1
        app # already a rack app
      end
    end

    def proc_name(role: nil, status: nil)
      @proctitle_role = role if role
      @proctitle_status = status if status

      Process.setproctitle("#{File.basename($PROGRAM_NAME)} #{@proctitle_role} - #{@proctitle_status}")
    end

    def bind_listeners!
      listeners = config[:listeners].dup
      if listeners.empty?
        listeners << Pitchfork::Const::DEFAULT_LISTEN
      end
      listeners.each { |addr| listen(addr) }

      if @inherited_listeners
        @inherited_listeners.each_value { |sockets| sockets.each(&:close) }
        @inherited_listeners.clear
        @inherited_listeners = nil
      end

      raise ArgumentError, "no listeners" if LISTENERS.empty?
    end

    def prepare_timeout(worker)
      handler = TimeoutHandler.new(self, worker, @after_worker_timeout)
      handler.timeout_request = SoftTimeout.request(@soft_timeout, handler)
      handler
    end

    FORK_TIMEOUT = 5

    def fork_sibling(role, &block)
      if REFORKING_AVAILABLE
        r, w = Pitchfork::Info.keep_ios(IO.pipe)
        # We double fork so that the new worker is re-attached back
        # to the monitor.
        # This requires either PR_SET_CHILD_SUBREAPER which is exclusive to Linux 3.4
        # or the monitor to be PID 1.
        if middle_pid = FORK_LOCK.synchronize { Process.fork } # parent
          w.close
          # We need to wait(2) so that the middle process doesn't end up a zombie.
          # The process only call fork again an exit so it should be pretty fast.
          # However it might need to execute some `Process._fork` callbacks,
          # so there is a risk of deadlock.
          # So in case it takes more than 5 seconds to exit, we kill it.
          # TODO: rather than to busy loop here, we handle it in the worker/mold loop
          process_wait_with_timeout(middle_pid, FORK_TIMEOUT)
          pid_str = r.gets
          r.close
          if pid_str
            Integer(pid_str)
          else
            raise ForkFailure, "fork_sibling didn't succeed in #{FORK_TIMEOUT} seconds"
          end
        else # first child
          reset_signal_handlers

          r.close
          Process.setproctitle("<pitchfork fork_sibling(#{role})>")
          pid = Pitchfork.clean_fork(setpgid: setpgid) do
            # detach into a grand child
            w.close
            yield
          end
          w.puts(pid)
          w.close

          # We use exit! to skip `at_exit` and finalizers.
          # These will be ran when both the parent and child exit, this middle process
          # is just an implementation detail and running these hooks here is more likely
          # to cause issues than being actually needed.
          exit!
        end
      else
        Pitchfork.clean_fork(setpgid: setpgid, &block)
      end
    end

    def process_wait_with_timeout(pid, timeout)
      (timeout * 50).times do
        _, status = Process.waitpid2(pid, Process::WNOHANG)
        return status if status
        sleep 0.02 # 50 * 20ms => 1s
      end

      # The process didn't exit in the allotted time, so we kill it.
      Process.kill(@timeout_signal.call(pid), pid)
      _, status = Process.waitpid2(pid)
      status
    end
  end
end
