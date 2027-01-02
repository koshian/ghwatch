# frozen_string_literal: true

require "time"

module Ghwatch
  class Status
    def initialize(state:, io: $stdout)
      @state = state
      @io = io
    end

    def print
      tasks = @state.tasks
      assessments = @state.assessments
      writes = @state.recent_agent_writes
      if writes && writes[:measured].positive?
        @io.puts(format("Agent writes (last 24h, %d/%d runs measured) %.2f GB written, %.2f GB cancelled",
          writes[:measured], writes[:runs], writes[:written] / 1e9, writes[:cancelled] / 1e9))
      end

      if tasks.empty? && assessments.empty?
        @io.puts("No ghwatch state yet.") unless writes && writes[:runs].positive?
        return
      end

      @io.puts("Tasks")
      @io.puts("-----")
      tasks.each do |task|
        subject = task.issue_number ? "##{task.issue_number}" : "PR ##{task.pr_number}"
        pr = task.pr_number ? " PR ##{task.pr_number}" : ""
        retry_text = task.retry_at ? " retry=#{Time.at(task.retry_at).iso8601}" : ""
        @io.puts(format("%-10s %-24s%s%s", subject, task.display_state, pr, retry_text))
        next if task.done?

        @io.puts("           error: #{task.last_error.lines.first.strip}") if task.last_error
        if (dependency = task.metadata.dig("ci_dependency", "number"))
          @io.puts("           waiting for issue ##{dependency}")
        end
        change = Array(task.metadata["workspace_changes"]).last
        if change
          files = change["files"]
          more = (files.size > 3) ? " (+#{files.size - 3} more)" : ""
          @io.puts("           review workspace changed #{change["trigger"]} at #{change["at"]}: #{files.first(3).map(&:strip).join(", ")}#{more}")
        end
      end

      ready = assessments.select { |_number, item| %w[ready split blocked discussion deferred followup].include?(item[:status]) }
      return if ready.empty?

      @io.puts
      @io.puts("Issue assessments")
      @io.puts("-----------------")
      ready.sort.each do |number, item|
        @io.puts(format("#%-9d %-10s %s", number, item[:status], item[:reason].to_s.lines.first.to_s.strip))
      end
    end
  end
end
