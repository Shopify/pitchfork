# -*- encoding: binary -*-
# frozen_string_literal: true

# :stopdoc:
module Pitchfork
  class MessageSocket
    PASSCRED_AVAILABLE = Socket.const_defined?(:SO_PASSCRED) && Socket.const_defined?(:SCM_CREDENTIALS)

    class << self
      def for_fd(fd)
        new(UNIXSocket.for_fd(fd))
      end
    end

    unless respond_to?(:ruby2_keywords, true)
      class << self
        def ruby2_keywords(*args)
          args
        end
      end
    end

    FD = Struct.new(:index)

    def initialize(socket)
      raise ArgumentError, "expected a socket, got: #{socket.inspect}" unless socket
      @socket = socket
      @credentials_enabled = false
    end

    def enable_credentials!
      return false unless PASSCRED_AVAILABLE
      @socket.setsockopt(:SOL_SOCKET, :SO_PASSCRED, 1)
      @credentials_enabled = true
    end

    def credentials_enabled?
      @credentials_enabled
    end

    def to_io
      @socket
    end

    def wait(*args)
      @socket.wait(*args)
    end
    ruby2_keywords :wait

    def fileno
      @socket.fileno
    end

    def close_on_exec?
      @socket.close_on_exec?
    end

    def close_on_exec=(close_on_exec)
      @socket.close_on_exec = close_on_exec
    end

    def close_read
      @socket.close_read
    end

    def close_write
      @socket.close_write
    end

    def close
      @socket.close
    end

    def sendmsg(message)
      payload, ios = dump_message(message)
      @socket.sendmsg(
        payload,
        0,
        nil,
        *ios.map { |io| Socket::AncillaryData.unix_rights(io) },
      )
    end

    def sendmsg_nonblock(message, exception: true)
      payload, ios = dump_message(message)
      @socket.sendmsg_nonblock(
        payload,
        0,
        nil,
        *ios.map { |io| Socket::AncillaryData.unix_rights(io) },
        exception: exception,
      )
    end

    def recvmsg_nonblock(exception: true, with_sender_pid: false)
      case message = @socket.recvmsg_nonblock(scm_rights: true, exception: exception)
      when Array
        decoded, sender_pid = load_message(message)
        with_sender_pid ? [decoded, sender_pid] : decoded
      else
        message
      end
    end

    def try_send_message(message)
      success = false
      begin
        case sendmsg_nonblock(message, exception: false)
        when :wait_writable
        else
          success = true
        end
      rescue Errno::EPIPE, Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ENOTCONN
        # worker will be reaped soon
      end
      success
    end

    private

    MARSHAL_PREFIX = (Marshal::MAJOR_VERSION.chr << Marshal::MINOR_VERSION.chr).freeze

    def load_message(message)
      payload, _, _, *controls = message
      fds = []
      sender_pid = nil
      controls.each do |cmsg|
        if cmsg.cmsg_is?(:SOCKET, :RIGHTS)
          fds.concat(cmsg.unix_rights)
        elsif PASSCRED_AVAILABLE && cmsg.cmsg_is?(:SOCKET, :CREDENTIALS)
          sender_pid = cmsg.data.unpack1("i_") if cmsg.data.bytesize >= 4
        end
      end

      if payload.empty?
        # EOF: Ruby return an empty packet on closed connection
        # https://bugs.ruby-lang.org/issues/19012
        return [nil, sender_pid]
      end

      unless payload.start_with?(MARSHAL_PREFIX)
        return [payload, sender_pid]
      end

      klass, *args = Marshal.load(payload)
      field_count = klass.members.length

      if args.length > field_count
        args.slice!(field_count, args.length).each do |arg|
          fds.fetch(arg.index).close if arg.is_a?(FD)
        end
      else
        args.fill(nil, args.length, field_count - args.length)
      end

      args.map! do |arg|
        if arg.is_a?(FD)
          fds.fetch(arg.index)
        else
          arg
        end
      end

      [klass.new(*args), sender_pid]
    end

    def dump_message(message)
      return [message, []] unless message.is_a?(Message)

      args = message.to_a
      ios = args.select { |arg| arg.is_a?(IO) || arg.is_a?(MessageSocket) }

      io_index = 0
      args.map! do |arg|
        if arg.is_a?(IO) || arg.is_a?(MessageSocket)
          fd = FD.new(io_index)
          io_index += 1
          fd
        else
          arg
        end
      end

      [Marshal.dump([message.class, *args]), ios.map(&:to_io)]
    end
  end

  Message = Class.new(Struct)
  class Message
    class << self
      def new(*members)
        if members.empty?
          super(:_) # Struct.new requires at least 1 member on Ruby < 3.3
        else
          klass = super
          location = caller_locations(1, 1).first
          klass.class_eval(<<~RUBY, location.path, location.lineno)
            def initialize(#{members.join(", ")})
              super
            end
          RUBY
          klass
        end
      end
    end

    # Message schemas are append-only: new fields must be optional and added at
    # the end, without changing existing fields. Receivers ignore unknown
    # trailing fields and treat missing trailing fields as nil; code using new
    # fields must handle nil from older senders.
    #
    # Before deploying a version that sends new fields, first upgrade all running
    # processes to a version that supports extensible messages. Earlier versions
    # cannot receive additional fields. Stop the server before rolling back to a
    # version without extensible messages.

    SpawnWorkers = new(:nrs)
    WorkerSpawned = new(:nr, :pid, :generation, :version, :pipe)
    WorkerReady = new(:nr, :pid)
    PromoteWorker = new(:generation)

    MoldSpawned = new(:nr, :pid, :generation, :version, :pipe, :spawned_at)
    MoldReady = new(:pid)

    SpawnService = new
    ServiceSpawned = new(:pid, :generation, :version, :pipe)
    ServiceReady = new(:pid)

    SoftKill = new(:signum)
    ProcessReaped = new(:status)
  end
end
