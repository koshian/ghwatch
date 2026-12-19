# frozen_string_literal: true

module Ghwatch
  module Runners
    class Codex < Base
      private

      def runner_name
        "codex"
      end

      # Agents build, test, push and call gh, which Codex's default sandbox
      # forbids (no network, no writes outside the working directory, where a
      # worktree's Git data lives). "none" runs them as the other runners do.
      SANDBOXES = %w[none read-only workspace-write danger-full-access].freeze

      def build_argv(model:, extra_args:)
        sandbox = @settings.fetch("sandbox", "none")
        sandbox_args = (sandbox == "none") ? ["--dangerously-bypass-approvals-and-sandbox"] : ["--sandbox", sandbox]
        format = extra_args.include?("--json") ? [] : ["--json"]
        [executable, "exec", "--model", model, *sandbox_args, "--color", "never", *format, *extra_args, "-"]
      end

      # Only the final agent message can supply a result. In particular, a
      # command's captured stdout can contain example ghwatch result blocks.
      def decode(result)
        message = error = usage = nil
        events = false
        result.stdout.each_line do |line|
          event = JSON.parse(line)
          next unless event.is_a?(Hash) && event["type"]

          events = true
          case event["type"]
          when "item.completed"
            item = event["item"]
            message = item["text"] if item.is_a?(Hash) && item["type"] == "agent_message"
          when "turn.completed"
            usage = event["usage"]
          when "turn.failed"
            error = event["error"]
            error = error["message"] if error.is_a?(Hash)
            message = nil
          when "error"
            error = event["message"]
          end
        rescue JSON::ParserError
          next
        end
        return super unless events

        usage = {} unless usage.is_a?(Hash)
        [result.with(stdout: (message || error).to_s), {input_tokens: count(usage["input_tokens"]),
                                                        cached_input_tokens: count(usage["cached_input_tokens"]), output_tokens: count(usage["output_tokens"])}]
      end
    end
  end
end
