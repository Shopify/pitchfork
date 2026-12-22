# -*- encoding: binary -*-
# frozen_string_literal: true

module Pitchfork
  # This class keep tracks of the state of all the monitor children.
  class Children
    class << self
      def load(data)
        allocate.init_with(data)
      end
    end

    attr_reader :mold, :service
    attr_accessor :last_generation

    def initialize
      @last_generation = 0
      @children = {} # All registered children, including molds and services, indexed by PID.
      @workers = {} # Workers indexed by their `nr`.
      @molds = {} # Molds, index by PID.
      @mold = nil # The latest mold, if any.
      @service = nil
      @pending_workers = {} # Pending workers indexed by their `nr`.
      @pending_molds = {} # Worker promoted to mold, not yet acknowledged
    end

    def close_on_exec=(close_on_exec)
      @children.each_value do |child|
        child.close_on_exec = close_on_exec
      end
    end

    def init_with(data)
      @last_generation = 0

      workers = data.map { |d| Worker.load(d) }
      workers_with_pid, pending_workers = workers.partition(&:pid)
      @children = workers_with_pid.to_h { |w| [w.pid, w] }
      @workers = workers.select(&:worker?).to_h { |w| [w.nr, w] }
      @pending_workers = pending_workers.select(&:worker?).to_h { |w| [w.nr, w] }

      molds = workers_with_pid.select(&:mold?)
      ready_molds, pending_molds = molds.partition(&:ready_mold?)
      @molds = ready_molds.to_h { |m| [m.pid, m] }
      @pending_molds = pending_molds.to_h { |m| [m.pid, m] }
      @mold = ready_molds.max_by { |m| [m.version, m.generation] }

      @service = workers.find(&:service?)

      self
    end

    def dump
      [
        *@children.values,
        *@workers.values,
        *@molds.values,
        @service,
        *@pending_workers.values,
        *@pending_molds.values
      ].compact.uniq.map(&:dump)
    end

    def register(child)
      # Children always start as workers, never molds, so we know they have a `#nr`.
      unless child.nr
        raise "[BUG] Trying to register a child without an `nr`: #{child.inspect}"
      end
      @pending_workers[child.nr] = @workers[child.nr] = child
    end

    def register_service(service)
      @service = service
    end

    def register_mold(mold)
      @pending_molds[mold.pid] = mold
      @children[mold.pid] = mold
    end

    def fetch(pid)
      @children.fetch(pid)
    end

    def include?(pid)
      @children.key?(pid)
    end

    def update(message)
      unless message.pid.is_a?(Integer) && message.pid > 0
        return nil
      end

      case message
      when Message::MoldSpawned
        # The initial mold PID is already known
        # but for subsequent ones, we had no record of it.
        mold = @children[message.pid] || Worker.new(nil)
        mold.update(message)
        @pending_molds[mold.pid] = mold
        @children[mold.pid] = mold
        return mold
      when Message::ServiceSpawned
        service = @service or return nil
        service.update(message)
        @children[service.pid] = service
        return service
      end

      if child = @children[message.pid] || (message.respond_to?(:nr) && message.nr && @workers[message.nr])
        if child.pid && child.pid != message.pid
          # An abandoned spawn may still come up late: never rebind a slot that already has a process.
          return
        end

        child.update(message)

        if child.mold?
          @pending_molds.delete(child.pid)
          @molds[child.pid] = child
          # Don't assume that new mold is the most up to date one.
          @mold = @molds.values.max_by { |m| [m.version, m.generation] }
        end

        if child.pid
          @children[child.pid] = child
          @pending_workers.delete(child.nr)
        end

        child
      end
    end

    def nr_alive?(nr)
      @workers.key?(nr)
    end

    def abandon(worker)
      @workers.delete(worker.nr)
      @pending_workers.delete(worker.nr)
    end

    def reap(pid)
      if child = @children.delete(pid)
        @pending_workers.delete(child.nr) if @pending_workers[child.nr].equal?(child)
        @pending_molds.delete(child.pid)
        @molds.delete(child.pid)
        @workers.delete(child.nr) if @workers[child.nr]&.pid == child.pid

        if @mold == child
          @pending_workers.reject! do |nr, worker|
            worker.generation == @mold.generation
          end
          @mold = nil
        end

        if @service == child
          @service = nil
        end
      end
      child
    end

    def promote(worker)
      worker.promote(self.last_generation += 1)
    end

    def pending_workers?
      !(@pending_workers.empty? && @pending_molds.empty?)
    end

    def restarting_workers_count
      @workers.count do |nr, worker|
        @pending_workers.key?(nr) || worker.exiting? || !worker.ready?
      end
    end

    def settled?
      return false if pending_workers? || (@service && (@service.pending? || @service.outdated?))

      @workers.each_value.all? { |w| w.ready? && !w.exiting? && !w.outdated? }
    end

    def pending_promotion?
      !@pending_molds.empty?
    end

    def molds
      @molds.values
    end

    def empty?
      @children.empty?
    end

    def each(&block)
      (@children.values + @pending_workers.values).each(&block)
    end

    def each_worker(&block)
      @workers.each_value(&block)
    end

    def soft_kill_all(sig)
      each do |child|
        child.soft_kill(sig)
      end
    end

    def hard_kill(sig, child)
      child.hard_kill(sig)
    rescue Errno::ESRCH
      reap(child.pid)
      child.reaped!
    end

    def hard_kill_all(sig)
      each do |child|
        if child.pid
          hard_kill(sig, child)
        end
      end
    end

    def workers
      @workers.values
    end

    def fresh_workers
      if @mold
        workers.reject(&:outdated?)
      else
        workers
      end
    end

    def workers_count
      @workers.size
    end
  end
end
