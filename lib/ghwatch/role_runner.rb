# frozen_string_literal: true

module Ghwatch
  class RoleRunner
    # seconds: how long the agents ran, fallbacks included, for measuring
    # how much work an issue took. retry_at: when every model the role may
    # use ran out of its quota, when the first comes back.
    Outcome = Data.define(:success, :role, :runner, :model, :data, :error_kind, :error, :raw_output, :seconds, :retry_at) do
      def initialize(seconds: nil, retry_at: nil, **fields) = super

      def success?
        success
      end

      def signature
        [runner, model, role].compact.join(" / ")
      end
    end

    RUNNER_CLASSES = {
      "claude" => Runners::Claude,
      "codex" => Runners::Codex,
      "opencode" => Runners::OpenCode
    }.freeze

    def initialize(config:, command:, prompt_store:, log: Log.new, verbose: false, limits: ModelLimits.new,
      clock: -> { Time.now.to_i }, worktrees: nil, build_cache: nil, state: nil)
      @state = state
      @build_cache = build_cache
      @worktrees = worktrees
      @limits = limits
      @clock = clock
      @config = config
      @command = command
      @prompt_store = prompt_store
      @log = log
      @verbose = verbose
    end

    # Worktrees an agent made for itself are removed once it is done.
    def run(role, context:, cwd:, task: nil)
      invoke = lambda do
        if @build_cache && task && %w[worker reviewer deep_reviewer].include?(role.to_s)
          @build_cache.with_slot(@config.build_cache, task.id, cwd) do |env, cache|
            run_models(role, context: context, cwd: cwd, task: task, env: env, cache: cache)
          end
        else
          run_models(role, context: context, cwd: cwd, task: task)
        end
      end
      @worktrees ? @worktrees.watch_agent_run(cwd, &invoke) : invoke.call
    end

    def run_models(role, context:, cwd:, task: nil, env: {}, cache: "disabled")
      role_config = @config.role(role)
      prompt = @prompt_store.compose(role, context: context)
      if env.key?("CARGO_TARGET_DIR")
        prompt = "#{prompt}\nCargo uses the shared $CARGO_TARGET_DIR. Use it for build outputs such as debug binaries. Keep temporary test files local. Do not clean the shared cache."
      end
      last_outcome = nil
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      elapsed = -> { (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round }

      resets = []

      role_config.models.each_with_index do |target, index|
        if (back = @limits.until(target.runner, target.model))
          resets << back
          last_outcome = failure(role, target, "quota", "out of quota until #{Time.at(back)}; not run", "")
          next if index < role_config.models.length - 1 && target.fallback_on.include?("quota")

          break
        end

        runner = build_runner(target.runner)
        task_details = if task
          " [#{task.id}] Issue #{task.issue_number ? "##{task.issue_number}" : "none"}, " \
            "PR #{task.pr_number ? "##{task.pr_number}" : "none"}; state=#{task.state}"
        end
        @log.info("[#{role}] starting #{target.runner}:#{target.model}#{task_details}")
        progress = if @verbose
          AgentProgress.new(label: "[#{role}]#{" [#{task.id}]" if task} #{target.runner}:#{target.model}")
        end
        attempt_start = @clock.call
        invocation = runner.run(
          model: target.model,
          prompt: prompt,
          cwd: cwd,
          extra_args: target.args,
          progress: progress, env: env
        )
        record_run(task, role, invocation, cache, attempt_start)

        if invocation.success?
          begin
            data = Result.parse(invocation.output)
            Result.validate_human_input(data)
            Result.validate_human_test(role, data)
            Result.validate_reimplementation(role, data)
            return Outcome.new(
              success: true,
              role: role.to_s,
              runner: target.runner,
              model: target.model,
              data: data,
              error_kind: nil,
              error: nil,
              raw_output: invocation.output,
              seconds: elapsed.call
            )
          rescue Result::ProtocolError => e
            last_outcome = failure(role, target, "protocol", e.message, invocation.output)
          end
        else
          last_outcome = failure(
            role,
            target,
            invocation.error_kind,
            invocation.diagnostics.strip,
            invocation.output
          )
          resets << out_of_quota(target, invocation.diagnostics) if invocation.error_kind == "quota"
        end

        next_target_exists = index < role_config.models.length - 1
        can_fallback = target.fallback_on.include?(last_outcome.error_kind)
        break unless next_target_exists && can_fallback

        @log.warn("[#{role}] #{target.runner}:#{target.model} failed with #{last_outcome.error_kind}; trying fallback")
      end

      # Out of quota to the last model: wait for the first to come back.
      retry_at = (last_outcome&.error_kind == "quota") ? resets.min : nil
      return last_outcome.with(seconds: elapsed.call, retry_at: retry_at) if last_outcome

      Outcome.new(
        success: false,
        role: role.to_s,
        runner: nil,
        model: nil,
        data: nil,
        error_kind: "configuration",
        error: "no model target configured",
        raw_output: ""
      )
    end

    private

    def record_run(task, role, invocation, cache, started_at)
      return unless @state

      result = invocation.command_result
      @state.record_agent_run(task_id: task&.id, role: role.to_s, runner: invocation.runner, model: invocation.model,
        started_at: started_at, seconds: @clock.call - started_at, cache: cache,
        write_bytes: result.write_bytes, cancelled_write_bytes: result.cancelled_write_bytes)
    rescue => e
      @log.warn("could not record agent writes: #{e.message}")
    end

    # The longest a model is left before it is tried again, whatever its CLI
    # said: a misread message costs no more than this, and a try while still
    # out fails at once.
    QUOTA_PROBE = 3600

    # Not run again until the time its CLI said, or retry_after when it did
    # not say; an hour at most.
    def out_of_quota(target, diagnostics)
      now = @clock.call
      said, line = QuotaReset.said(diagnostics, now: Time.at(now))
      line ||= QuotaReset.lines(diagnostics).first
      back = [said || now + @config.retry_after, now + QUOTA_PROBE].min
      @limits.limit(target.runner, target.model, back, said: line)
      @log.warn("[#{target.runner}:#{target.model}] out of quota until #{Time.at(back)}" \
        "#{" (back at #{Time.at(said)})" if said && said > back}: #{line || "no limit message"}")
      back
    end

    def build_runner(name)
      klass = RUNNER_CLASSES.fetch(name) { raise Config::Error, "unsupported runner: #{name}" }
      klass.new(settings: @config.runner(name), command: @command, log: @log)
    end

    def failure(role, target, kind, message, output)
      @log.warn("[#{role}] #{target.runner}:#{target.model} failed: #{kind} #{message}")
      Outcome.new(
        success: false,
        role: role.to_s,
        runner: target.runner,
        model: target.model,
        data: nil,
        error_kind: kind,
        error: message,
        raw_output: output
      )
    end
  end
end
