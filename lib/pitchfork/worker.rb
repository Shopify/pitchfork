# -*- encoding: binary -*-
# frozen_string_literal: true
require 'pitchfork/shared_memory'

module Pitchfork
  # This class and its members can be considered a stable interface
  # and will not change in a backwards-incompatible fashion between
  # releases of pitchfork.  Knowledge of this class is generally not
  # needed for most users of pitchfork.
  #
  # Some users may want to access it in the after_worker_fork/after_mold_fork hooks.
  # See the Pitchfork::Configurator RDoc for examples.
  class Worker
    # :stopdoc:
    EXIT_SIGNALS = [:QUIT, :TERM]
    attr_accessor :nr, :pid, :generation, :version
    attr_reader :monitor, :requests_count, :spawned_at

    class << self
      def load(data)
        allocate.init_with(data)
      end
    end

    def initialize(nr, pid: nil, generation: 0, version: 0, service: false)
      @nr = nr
      @pid = pid
      @generation = generation
      @version = version
      @mold = false
      @mold_ready = false
      @service = service
      @to_io = nil
      @monitor = nil
      @exiting = false
      @requests_count = 0
      @spawned_at = Pitchfork.time_now
      if nr
        @state_drop = SharedMemory.worker_state(@nr)
      elsif service?
        @state_drop = SharedMemory.service_state
      else
        promoted!(nil)
      end
    end

    def init_with(data)
      @nr = data.fetch(:nr)
      @pid = data.fetch(:pid)
      @generation = data.fetch(:generation)
      @version = data.fetch(:version)
      @mold = data.fetch(:mold)
      @mold_ready = data.fetch(:mold_ready)
      @service = data.fetch(:service)
      @to_io = nil
      fd = data.fetch(:monitor_fd)
      @monitor = fd ? MessageSocket.for_fd(fd) : nil
      @exiting = data.fetch(:exiting)
      @requests_count = data.fetch(:requests_count)
      @spawned_at = data.fetch(:spawned_at, 0)

      @state_drop = if @nr
        SharedMemory.worker_state(@nr)
      elsif mold?
        if data.fetch(:mold_ready)
          SharedMemory.mold_state
        else
          SharedMemory.mold_promotion_state
        end
      elsif service?
        SharedMemory.service_state
      end

      self
    end

    def dump
      {
        nr: nr,
        pid: pid,
        generation: generation,
        version: version,
        mold: mold?,
        mold_ready: @mold_ready,
        service: service?,
        monitor_fd: @monitor&.fileno,
        exiting: exiting?,
        requests_count: requests_count,
        spawned_at: spawned_at,
      }
    end

    def close_on_exec=(close_on_exec)
      if @monitor
        @monitor.close_on_exec = close_on_exec
      end
    end

    def exiting?
      @exiting
    end

    def pending?
      @monitor.nil?
    end

    def outdated?
      SharedMemory.current_generation != @generation || SharedMemory.current_version != @version
    end

    def spawned_at=(time)
      @spawned_at = time unless time.nil?
    end
    private :spawned_at=

    def update(message)
      case message
      when Message::WorkerSpawned
        self.nr = message.nr
        self.pid = message.pid
        self.generation = message.generation
        self.version = message.version
        self.pipe = message.pipe
      when Message::MoldSpawned
        self.nr = message.nr
        self.pid = message.pid
        self.generation = message.generation
        self.version = message.version
        self.pipe = message.pipe
        @state_drop = SharedMemory.mold_promotion_state
      when Message::MoldReady
        self.pid = message.pid
        @mold_ready = true
        @state_drop = SharedMemory.mold_state
      when Message::ServiceSpawned
        self.pid = message.pid
        self.generation = message.generation
        self.version = message.version
        self.pipe = message.pipe
      when Message::WorkerReady
        self.nr = message.nr
        self.pid = message.pid
      when Message::ServiceReady
        self.pid = message.pid
      when Message::PromoteWorker
        self.generation = message.generation
      else
        raise ArgumentError, "unexpected message: #{message.class}"
      end
    end

    def register_to_monitor(control_socket)
      create_socketpair!

      message = if service?
        Message::ServiceSpawned.new(@pid, generation, version, @monitor)
      else
        Message::WorkerSpawned.new(@nr, @pid, generation, version, @monitor)
      end

      control_socket.sendmsg(message)
      @monitor.close
      @monitor = nil
    end

    def start_promotion(control_socket)
      create_socketpair!
      message = Message::MoldSpawned.new(@nr, @pid, generation, version, @monitor, @spawned_at)
      control_socket.sendmsg(message)
      @monitor.close
      @monitor = nil
    end

    def finish_promotion(control_socket)
      message = Message::MoldReady.new(@pid)
      control_socket.sendmsg(message)
      @state_drop = SharedMemory.mold_state
    end

    def notify_ready(control_socket)
      self.ready = true
      message = if worker?
        Message::WorkerReady.new(@nr, @pid)
      elsif service?
        Message::ServiceReady.new(@pid)
      else
        raise "Unexpected child type"
      end

      control_socket.sendmsg(message)
    end

    def promote(generation)
      send_message_nonblock(Message::PromoteWorker.new(generation))
    end

    def spawn_workers(new_workers)
      send_message_nonblock(Message::SpawnWorkers.new(new_workers.map(&:nr)))
    end

    def spawn_service(_new_service)
      send_message_nonblock(Message::SpawnService.new)
    end

    def promote!(timeout)
      @generation += 1
      promoted!(timeout)
    end

    def promoted!(timeout)
      @mold = true
      @nr = nil
      @state_drop = SharedMemory.mold_promotion_state
      update_deadline(timeout) if timeout
      self
    end

    def mold?
      @mold
    end

    def ready_mold?
      mold? && @mold_ready
    end

    def service?
      @service
    end

    def worker?
      !mold? && !service?
    end

    def to_io # IO.select-compatible
      @to_io.to_io
    end

    def monitor=(socket)
      @monitor = MessageSocket.new(socket)
    end

    # call a signal handler immediately without triggering EINTR
    # We do not use the more obvious Process.kill(sig, $$) here since
    # that signal delivery may be deferred.  We want to avoid signal delivery
    # while the Rack app.call is running because some database drivers
    # (e.g. ruby-pg) may cancel pending requests.
    def fake_sig(sig) # :nodoc:
      old_cb = trap(sig, "IGNORE")
      old_cb.call
    ensure
      trap(sig, old_cb)
    end

    # monitor sends fake signals to children
    def soft_kill(sig) # :nodoc:
      signum = Signal.list[sig.to_s] or raise ArgumentError, "BUG: bad signal: #{sig.inspect}"

      # Do not care in the odd case the buffer is full, here.
      success = send_message_nonblock(Message::SoftKill.new(signum))
      if success && EXIT_SIGNALS.include?(sig)
        @exiting = true
      end
      success
    end

    def hard_kill(sig)
      raise ArgumentError, "invalid child pid: #{pid.inspect}" unless pid.is_a?(Integer) && pid > 0
      Process.kill(sig, pid)
    end

    # this only runs when the Rack app.call is not running
    # act like a listener
    def accept_nonblock(exception: nil) # :nodoc:
      loop do
        case buf = @to_io.recvmsg_nonblock(exception: false)
        when :wait_readable # keep waiting
          return false
        when nil # EOF monitor died, but we are at a safe place to exit
          fake_sig(:QUIT)
          return false
        when Message::SoftKill
          # trigger the signal handler
          fake_sig(buf.signum) if buf.signum.is_a?(Integer) && buf.signum > 0
          # keep looping, more signals may be queued
        when Message
          return buf
        else
          raise TypeError, "Unexpected recvmsg_nonblock returns: #{buf.inspect}"
        end
      end # loop, as multiple signals may be sent
    rescue Errno::ECONNRESET
      nil
    end

    # worker objects may be compared to just plain Integers
    def ==(other) # :nodoc:
      super || (!@nr.nil? && @nr == other)
    end

    def ready?
      @state_drop.ready?
    end

    def ready=(bool)
      @state_drop.ready = bool
    end

    def busy?
      @state_drop.busy?
    end

    def busy=(bool)
      @state_drop.busy = bool
    end

    def update_deadline(timeout)
      self.deadline = Integer(Pitchfork.time_now + timeout)
    end

    # called in the worker process
    def deadline=(value) # :nodoc:
      @state_drop.deadline = value
    end

    # called in the monitor process
    def deadline # :nodoc:
      @state_drop.deadline
    end

    def reset
      @requests_count = 0
    end

    def increment_requests_count(by = 1)
      @requests_count += by
    end

    # called in both the monitor (reaping worker) and worker (SIGQUIT handler)
    def close # :nodoc:
      @monitor&.close
      @monitor = nil
      @to_io&.close
      @to_io = nil
    end

    def reset_state!
      @state_drop.reset!
    end

    def reaped!
      close
      # Not ideal: All molds share two state_drops, so when reaping a mold
      # we can't reset the state as it might have been adopted by another mold.
      # Now that our shared memory pages are backed by a FD and can be sent across
      # unix sockets, we could consider assigning a unique page for each mold to solve
      # this problem.
      unless mold?
        reset_state!
      end
    end

    def create_socketpair!
      @to_io, @monitor = Info.keep_ios(Pitchfork.socketpair)
    end

    def after_fork_in_child
      @monitor&.close
    end

    def to_log
      type = if mold?
        "mold"
      elsif service?
        "service"
      else
        "worker=#{nr}"
      end

      pid_log = " pid=#{pid}" if pid

      "#{type} gen=#{version}.#{generation}#{pid_log}"
    end

    private

    def pipe=(socket)
      raise ArgumentError, "pipe can't be nil" unless socket
      Info.keep_io(socket)
      @monitor = MessageSocket.new(socket)
    end

    def send_message_nonblock(message)
      @monitor&.try_send_message(message)
    end
  end
end
