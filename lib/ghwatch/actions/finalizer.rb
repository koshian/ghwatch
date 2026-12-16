# frozen_string_literal: true

module Ghwatch
  module Actions
    class Finalizer < Base
      def initialize(worktrees:, **kwargs)
        super(**kwargs)
        @worktrees = worktrees
      end

      def run(task)
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        unless snapshot.pull_request && snapshot.pull_request["mergedAt"]
          decide(task, "finalizer", "not_merged", pull_request: snapshot.pull_request)
          @state.save_task(task)
          return
        end

        unless task.issue_number
          decide(task, "finalizer", "no_issue")
          @state.save_task(task)
          return
        end

        if @config.respond_to?(:final_checks_workflow) && @config.final_checks_workflow
          checks = FinalChecks.new(@github, @config.final_checks_workflow).refresh(task, snapshot.pull_request["headRefOid"])
          if checks && checks["status"] != "completed"
            decide(task, "finalizer", "retry")
            @state.save_task(task)
            return
          end
        end
        context = @context_builder.finalizer(
          task: task,
          issue: snapshot.issue,
          pull_request: snapshot.pull_request,
          estimate: @state.estimate(task.issue_number)
        )
        # The finalizer edits nothing; a worktree removed by hand is not needed.
        cwd = (task.worktree && File.directory?(task.worktree)) ? task.worktree : @project.root
        outcome = @roles.run("finalizer", context: context, cwd: cwd, task: task)
        remember_outcome(task, outcome)

        unless outcome.success?
          retry_failed_role(task, outcome, "finalizer")
          return
        end

        apply_result(task, snapshot, outcome)
        @state.save_task(task)
      end

      private

      def apply_result(task, snapshot, outcome)
        data = outcome.data
        return decide(task, "finalizer", "retry") if retry_unreachable_host?(task, data)

        case data["status"]
        when "done"
          complete(task, snapshot, outcome, data)
        when "not_resolved"
          @github.post_issue_comment(task.issue_number, data.fetch("comment"), kind: "not-resolved", model_signature: outcome.signature)
        when "waiting_for_human_input"
          wait_for_human(task, data.fetch("comment"), outcome, kind: "human-question")
        when "waiting_for_human_test"
          unless task.human_marker && task.metadata["resume_state"] == "finalizing"
            wait_for_human(task, data.fetch("comment"), outcome, kind: "human-test")
          end
          task.metadata["final_test_reviewed"] = true
        when "retry"
          nil
        else
          raise "unknown finalizer status #{data["status"].inspect}"
        end
        decide(task, "finalizer", data["status"])
      end

      def complete(task, snapshot, outcome, data)
        comment = data["comment"]
        should_close = data.fetch("close_issue", @config.close_issue_after_merge?)
        issue = snapshot.issue

        waiting = open_parts(issue)
        if should_close && issue["state"] == "OPEN" && waiting.any?
          @log.info("[#{task.id}] its own work is done; the issue stays open for #{waiting.map { |number| "##{number}" }.join(", ")}")
          should_close = false
        end
        if should_close && issue["state"] == "OPEN"
          @github.close_issue(task.issue_number, comment: comment, model_signature: outcome.signature)
          record_actual_size(task.issue_number, data)
        elsif comment && !comment.strip.empty?
          @github.post_issue_comment(task.issue_number, comment, kind: "completion", model_signature: outcome.signature)
        end
      end

      # A split issue closes with its parts, not with its own PR.
      def open_parts(issue)
        parts = Github.split_plan_parts(Github.split_plan(issue["comments"]))
        parts.reject do |number|
          ref = @github.reference(number)
          ref["state"] == "closed" && ref["closedAs"] == "completed"
        end
      rescue => e
        @log.warn("[issue-#{issue["number"]}] could not read the state of its parts: #{e.message}")
        parts
      end

      # Once the issue is closed, how big its work turned out to be, next to
      # its estimate, on the issue's labels and in the state.
      def record_actual_size(number, data)
        actual = Estimates.size(data["actual_size"])
        return @log.warn("[issue-#{number}] the finalizer gave no actual size") unless actual

        estimated = @state.estimate(number)&.fetch(:size, nil)
        verdict = Estimates.verdict(estimated, actual)
        @state.complete_estimate(number, actual_size: actual, actual_basis: data["actual_basis"], verdict: verdict)
        Estimates.label_outcome(@github, number, actual, verdict)
        @log.info("[issue-#{number}] estimated #{estimated || "nothing"}, took #{actual}#{" (#{verdict})" if verdict}")
      rescue => e
        @log.warn("[issue-#{number}] could not record the actual size: #{e.message}")
      end
    end
  end
end
