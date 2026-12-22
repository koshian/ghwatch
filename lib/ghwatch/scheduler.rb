# frozen_string_literal: true

module Ghwatch
  class Scheduler
    # Check the lanes and installed version even during a long idle poll.
    HEALTH_CHECK_INTERVAL = 60
    # A cycle at least this long is followed by another look at GitHub
    # before waiting.
    RECHECK_AFTER = 60

    def initialize(task_engine:, review_intake:, issue_triage:, config:, github:, status_labels: nil, log: Log.new,
      self_update: nil, argv: [], test_build_watcher: nil)
      @task_engine = task_engine
      @review_intake = review_intake
      @issue_triage = issue_triage
      @config = config
      @github = github
      @status_labels = status_labels
      @log = log
      @self_update = self_update
      @argv = argv
      @test_build_watcher = test_build_watcher
      @running = true
      @wakeup_reader, @wakeup_writer = IO.pipe
    end

    def run
      trap_signals
      @log.info("ghwatch started for #{@github.repo_name}")
      # Changes found here happened while ghwatch was not running, e.g. an
      # interrupted git command.
      @task_engine.audit_review_workspaces(trigger: "at ghwatch startup")
      @test_build_watcher&.start
      return run_lanes if @config.parallel_review?

      while @running
        started = Time.now
        cycle
        # Between cycles no agent runs, so this is where a new install takes over.
        return restart if updated?

        pause(started)
        return restart if updated?
      end

      @test_build_watcher&.stop
      @log.info("ghwatch stopped")
    end

    def cycle
      # Looking at GitHub logs nothing until something changes; say it started.
      @log.info("checking GitHub")
      steps = [
        -> { reload_config_if_changed },
        -> { @status_labels&.sync_all },
        -> { @task_engine.reconcile_all },
        -> { @review_intake.discover },
        # A new install takes over between actions, not only between cycles.
        -> { @task_engine.run_due(scope: :all, stop_requested: -> { stopping? }, look_again: -> { discover_between_actions }) },
        # Everything that could run has run; what is left waits for CI or a
        # person. Look for issues now, while a worker can take one.
        -> { @issue_triage.run }
      ]
      steps.each do |step|
        break if stopping?

        step.call
      end
    rescue => e
      @log.error("cycle failed: #{e.class}: #{e.message}")
    end

    private

    # parallel_review: the worker lane and the review lane run actions on
    # threads of their own. This thread only looks at GitHub, every
    # RECHECK_AFTER while an agent runs, and wakes them.
    def run_lanes
      lanes = []
      idle = -> { report_idle(lanes) }
      worker = Lane.new(name: :worker, task_engine: @task_engine, log: @log, after: ->(actions) { triage_after(actions) }, idle: idle)
      review = Lane.new(name: :review, task_engine: @task_engine, log: @log, after: ->(actions) { triage_soon(actions, worker) }, idle: idle)
      lanes.push(worker, review)
      while @running && !updated?
        lanes.each(&:start)
        look_at_github
        lanes.each(&:wake)
        wait(lanes.any?(&:busy?) ? RECHECK_AFTER : @config.poll_interval, lanes: lanes)
      end
      # A new install takes over once no agent runs.
      @log.info("waiting for the running agents to finish") if lanes.any?(&:busy?)
      lanes.each(&:stop)
      lanes.each(&:join)
      return restart if updated?

      @test_build_watcher&.stop
      @log.info("ghwatch stopped")
    end

    # Every label is checked once a poll; the looks between only follow the
    # tasks, whose changes label themselves. Checking them all every minute
    # uses up GitHub's rate limit.
    def look_at_github
      @log.info("checking GitHub")
      [
        -> { reload_config_if_changed },
        -> { sync_labels_once_a_poll },
        -> { @task_engine.reconcile_all },
        -> { @review_intake.discover }
      ].each do |step|
        break unless @running

        step.call
      end
    rescue => e
      @log.error("looking at GitHub failed: #{e.class}: #{e.message}")
    end

    def sync_labels_once_a_poll
      return if @labels_synced_at && Time.now - @labels_synced_at < @config.poll_interval

      @labels_synced_at = Time.now
      @status_labels&.sync_all
    end

    # The worker lane looks for issues once it has run what was due, at most
    # once a poll unless either lane just finished some work.
    def triage_after(actions)
      wanted = @triage_wanted
      return unless actions.positive? || wanted || @triaged_at.nil? || Time.now - @triaged_at >= @config.poll_interval

      @triage_wanted = false
      @triaged_at = Time.now
      @issue_triage.run
      true
    end

    # A review lane action can leave an issue with work to pick up: a merged
    # PR of an issue that needs more of them waits for triage to judge it
    # ready again.
    def triage_soon(actions, worker)
      return unless actions.positive?

      @triage_wanted = true
      worker.wake
      false
    end

    # Once both lanes have nothing left to run, say what ghwatch waits for
    # and when it looks at each, so the last line does not leave it looking
    # stuck.
    def report_idle(lanes)
      return if lanes.any?(&:busy?) || @next_check_at.nil? || @task_engine.due?

      waits = @task_engine.upcoming + [[@next_check_at.to_i, "GitHub"]]
      @log.info("idle; next: #{waits.sort.map { |time, what| "#{what} #{Time.at(time).strftime("%H:%M")}" }.join(", ")}")
    end

    # A long cycle may have missed new PRs, replies and pushes made while
    # agents ran; look again so they do not wait out a whole poll.
    def pause(cycle_started)
      return unless @running

      recheck if Time.now - cycle_started >= RECHECK_AFTER
      wait(@config.poll_interval) if @running
    end

    # What a cycle's first steps found, looked at again. Whatever needs work
    # is scheduled to run now, so the wait that follows ends at once.
    def recheck
      @log.info("checking GitHub again after a long cycle")
      [
        -> { @task_engine.reconcile_all },
        -> { @review_intake.discover }
      ].each do |step|
        break unless @running

        step.call
      end
    rescue => e
      @log.error("recheck failed: #{e.class}: #{e.message}")
    end

    def stopping? = !@running || updated?

    # New PRs are found while agents work through a long backlog, not only
    # when the cycle starts.
    def discover_between_actions
      @review_intake.discover
    rescue => e
      @log.warn("could not look for new PRs: #{e.message}")
    end

    def reload_config_if_changed
      @log.info("reloaded .ghwatch/config.toml") if @config.reload_if_changed!
    rescue Config::Error => e
      @log.error("config reload failed; keeping previous configuration: #{e.message}")
    end

    # Sleeps for the poll interval, but returns as soon as a stop is requested.
    # A trapped signal does not interrupt Kernel#sleep, so wait on a self-pipe.
    def wait(seconds, lanes: nil)
      # Parallel lanes handle their own retry deadlines.
      retry_at = !lanes && @task_engine.next_retry_at
      if retry_at
        retry_delay = [retry_at - Time.now.to_i, 1].max
        seconds = [seconds, retry_delay].min
      end
      deadline = Time.now + seconds
      @next_check_at = deadline
      @log.info("waiting until #{deadline.iso8601} for the next check (#{seconds}s)")
      checking = @self_update&.enabled?
      while @running && (remaining = deadline - Time.now) > 0
        timeout = (checking || lanes) ? [remaining, HEALTH_CHECK_INTERVAL].min : remaining
        break if IO.select([@wakeup_reader], nil, nil, timeout)
        break unless @running
        break if checking && updated?

        lanes&.each(&:start)
      end
    end

    def updated?
      return false unless @running && @self_update
      return @updated if @updated

      @updated = @self_update.updated?
    rescue => e
      @log.warn("could not check for a newly installed ghwatch: #{e.message}")
      false
    end

    def restart
      @log.info("a new ghwatch was installed; restarting into it")
      @test_build_watcher&.stop
      @self_update.restart(@argv)
    end

    # The first INT/TERM stops ghwatch after the current step. The handler then
    # restores Ruby's default, so a second one interrupts immediately.
    def trap_signals
      %w[INT TERM].each do |signal|
        Signal.trap(signal) { request_stop(signal) }
      rescue ArgumentError
        nil
      end
    end

    def request_stop(signal)
      @running = false
      @wakeup_writer.write_nonblock(".", exception: false)
      Signal.trap(signal, "DEFAULT")
      @log.info("stopping after the current step (#{signal} again to quit immediately)")
    end
  end
end
