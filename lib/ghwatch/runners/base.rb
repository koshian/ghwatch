# frozen_string_literal: true

module Ghwatch
  module Runners
    class Base
      Invocation = Data.define(:runner, :model, :command_result, :error_kind, :usage) do
        def success?
          command_result.success? && error_kind.nil?
        end

        def output
          command_result.stdout
        end

        def diagnostics
          command_result.text
        end

        def signature
          "#{runner}:#{model}"
        end
      end

      def initialize(settings:, command:, log: Log.new, reaper: ProcessReaper.new(log: log))
        @settings = settings
        @command = command
        @log = log
        @reaper = reaper
      end

      def run(model:, prompt:, cwd:, extra_args: [], progress: nil, env: {})
        # The prompt goes through stdin: as a single argv entry it can exceed
        # Linux's per-argument limit (128KiB) and fail with E2BIG.
        argv = build_argv(model: model, extra_args: extra_args)
        timeout = Duration.seconds(@settings.fetch("timeout", "90m"))
        mark = @reaper.new_mark
        options = {chdir: cwd, timeout: timeout, stdin: prompt, env: env.merge(ProcessReaper::VARIABLE => mark), measure_writes: true}
        options[:progress] = progress if progress
        result = begin
          @command.run(*argv, **options)
        ensure
          @reaper.reap(mark)
        end
        result, usage = decode(result)
        error_kind = classify(result)

        Invocation.new(
          runner: runner_name,
          model: model,
          command_result: result,
          error_kind: error_kind,
          usage: usage
        )
      end

      def executable
        @settings.fetch("command")
      end

      private

      def decode(result) = [result, {}]

      def count(value)
        value if value.is_a?(Integer) && value.between?(0, 2**63 - 1)
      end

      QUOTA_PATTERNS = ["usage limit", "weekly limit", "session limit", "5-hour limit", "quota", "no weighted tokens left", "no tokens left"].freeze

      def classify(result)
        return "timeout" if result.timed_out
        return nil if result.success? && valid_result?(result.stdout)

        text = result.text.downcase
        return "quota" if out_of_quota?(text)
        return "capacity" if capacity_patterns.any? { |pattern| text.include?(pattern.downcase) }
        return nil if result.success?

        "command"
      end

      # A warning that the limit is near is not being out of it.
      def out_of_quota?(text)
        QuotaReset.lines(text).any? do |line|
          QUOTA_PATTERNS.any? { |pattern| line.include?(pattern) } || line.match?(/hit your [\w -]*limit/)
        end
      end

      def valid_result?(output)
        Result.parse(output)
        true
      rescue Result::ProtocolError
        false
      end

      def capacity_patterns
        Array(@settings.fetch("capacity_patterns", []))
      end
    end
  end
end
