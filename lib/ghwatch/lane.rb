# frozen_string_literal: true

module Ghwatch
  # Runs one lane's actions on a thread of its own (parallel_review). It
  # does not look at GitHub itself: the scheduler does, and wakes it.
  class Lane
    # A lane with nothing due looks again at least this often.
    IDLE_CHECK = 60

    attr_reader :name

    # after runs when the lane has run what was due, with the number of
    # actions it ran, and returns whether it did some work itself. idle runs
    # once the lane is no longer busy after doing some work.
    def initialize(name:, task_engine:, log: Log.new, after: nil, idle: nil)
      @name = name
      @task_engine = task_engine
      @log = log
      @after = after
      @idle = idle
      @busy = false
      @stopping = false
      @wakeup_reader, @wakeup_writer = IO.pipe
    end

    # Only the scheduler starts lanes. Reuse the lane (and its wake pipe)
    # so the other lane can still signal it after a restart.
    def start
      return if @stopping || @thread&.alive?

      if @thread
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @last_restart && now - @last_restart < IDLE_CHECK

        @last_restart = now
        @log.warn("#{@name} lane exited unexpectedly; restarting")
      end
      @thread = Thread.new do
        work until @stopping
      rescue => e
        @log.error("#{@name} lane failed: #{e.class}: #{e.message}")
      ensure
        @busy = false
      end
    end

    def wake
      @wakeup_writer.write_nonblock(".", exception: false)
    end

    # Stops after the current action; join waits for it.
    def stop
      @stopping = true
      wake
    end

    def join = @thread&.join

    def busy? = @busy

    private

    def work
      @busy = true
      actions = @task_engine.run_due(lane: @name, stop_requested: -> { @stopping })
      worked = actions.positive?
      worked = @after.call(actions) || worked if @after && !@stopping
      @busy = false
      due = !@stopping && @task_engine.due?(lane: @name)
      report_idle if worked && !@stopping && !due
      wait unless @stopping || due
    end

    def report_idle
      @idle&.call
    rescue => e
      @log.warn("could not report the next check: #{e.message}")
    end

    def wait
      retry_at = @task_engine.next_retry_at(lane: @name)
      seconds = retry_at ? (retry_at - Time.now.to_i).clamp(1, IDLE_CHECK) : IDLE_CHECK
      return unless IO.select([@wakeup_reader], nil, nil, seconds)

      @wakeup_reader.read_nonblock(1024, exception: false)
    end
  end
end
