# frozen_string_literal: true

module Ghwatch
  module Runners
    class Claude < Base
      private

      def runner_name
        "claude"
      end

      def build_argv(model:, extra_args:)
        format = (extra_args.any? { |arg| arg.split("=").first == "--output-format" }) ? [] : %w[--output-format json]
        [executable, "--model", model, "--permission-mode", "auto", *format, *extra_args, "-p"]
      end

      def decode(result)
        data = JSON.parse(result.stdout)
        return super unless data.is_a?(Hash) && data["type"] == "result"

        text = data["result"] || Array(data["errors"]).join("\n")
        usage = data["usage"]
        usage = {} unless usage.is_a?(Hash)
        # Claude reports fresh input, reads and cache writes separately.
        input = count(usage["input_tokens"])
        read = count(usage["cache_read_input_tokens"])
        created = count(usage["cache_creation_input_tokens"])
        total = input && count(input + read.to_i + created.to_i)
        [result.with(stdout: text.to_s), {input_tokens: total, cached_input_tokens: read,
                                          cache_creation_tokens: created, output_tokens: count(usage["output_tokens"])}]
      rescue JSON::ParserError
        super
      end
    end
  end
end
