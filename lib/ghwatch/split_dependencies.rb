# frozen_string_literal: true

module Ghwatch
  # One snapshot per triage pass or task reconciliation.
  class SplitDependencies
    attr_reader :references

    def initialize(state:, github:, log:)
      @state = state
      @github = github
      @log = log
      @references = IssueReferences.new(lookup: ->(number) { github.reference(number) }, log: log)
      @parent_work = {}
    end

    # Triage also waits for the split plan. Resuming the retained work
    # must never wait for its own children, which may depend on it.
    def pending(issue, parts: [])
      waits = parts | Github.split_dependencies(issue)
      return [] if waits.empty?

      work = parent_work(issue)
      states = references.for_numbers(waits).to_h { |item| [item["number"], item["state"]] }
      waits.select do |number|
        if work && number == work["parent"]
          @state.task_for_issue(number) ||
            (work["prState"] && work["prState"] != "merged" && states.fetch(number, "open") == "open")
        else
          states.fetch(number, "open") == "open"
        end
      end
    end

    # A mid-work split leaves the parent open to track its children. Its
    # retained work can finish without changing the child's updatedAt.
    def parent_work(issue)
      parent = Github.split_parent(issue)
      return unless parent && Github.split_dependencies(issue).include?(parent)

      @parent_work[parent] ||= begin
        task = @state.task_for_issue(parent) || @state.tasks.select { |t| t.issue_number == parent && t.done? }
          .max_by { |t| t.metadata["state_since"].to_i }
        work = {"parent" => parent, "taskState" => task&.state || "unknown", "pr" => task&.pr_number}.compact
        if task&.done? && task.pr_number
          work["prState"] = parent_pr_state(task.pr_number)
        end
        work
      end
    end

    private

    def parent_pr_state(number)
      @github.reference(number).fetch("state")
    rescue => e
      @log.warn("could not verify parent PR ##{number}: #{e.message}")
      "unknown"
    end
  end
end
