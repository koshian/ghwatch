# frozen_string_literal: true

module Ghwatch
  module Actions
    module CiReview
      def check_dependency(task)
        wait = task.metadata.fetch("ci_dependency")
        result = dependency_result(task, wait)
        decide(task, "dependency", result)
        @state.save_task(task)
      end

      private

      def dependency_result(task, wait)
        pr = @github.pull_request(task.pr_number)
        return "changed" unless pr && pr["state"] == "OPEN" && !pr["isDraft"]

        head = pr.fetch("headRefOid")
        original = wait.fetch("head")
        return "changed" unless @github.review_signature(pr.merge("headRefOid" => original)) == task.last_review_signature
        if original != head
          return "changed" unless @worktrees.same_changes?(task, base: pr["baseRefName"], from: original, to: head)
        end
        return "changed" if wait["base"] != pr["baseRefName"]

        issue = @github.reference(wait.fetch("number"))
        return "pending" unless issue["state"] == "closed"
        return "changed" if issue["closedAs"] == "not_planned"

        if wait["updating"] == head && Time.now.to_i < wait.fetch("at") + 600
          return "updating"
        end
        if @worktrees.behind_base?(task, pr)
          return "changed" unless @config.update_pr_branches? && !task.metadata["review_only"] && @github.own_branch?(pr)

          return "changed" if wait["updating"] == head

          @github.update_pull_request_branch(task.pr_number, expected_head: head)
          wait["updating"] = head
          wait["at"] = Time.now.to_i
          return "updating"
        end

        # A base update triggers PR checks automatically. Only rerun old
        # failures when the original commit still is the PR head.
        if head == original
          refresh_final(task, pr)
          rerun_ci(task, pr) unless ci_failures(task, pr).empty?
        else
          task.metadata.delete("final_checks")
        end
        task.last_review_signature = @github.review_signature(pr)
        "resolved"
      end

      def refresh_final(task, pr)
        return unless task.metadata["final_checks"]

        FinalChecks.new(@github, @config.final_checks_workflow).refresh(task, pr["headRefOid"])
      end

      def failed_final(task, pr)
        result = task.metadata["final_checks"]
        result if FinalChecks.failed?(result) && result["head"] == pr["headRefOid"]
      end

      def ordinary_failures(pr)
        return if Array(pr["statusCheckRollup"]).empty? || !@config.reviewer_requires_green_checks?
        return if @github.failed_checks(pr).empty?

        ordinary = FinalChecks.new(@github, @config.final_checks_workflow).ordinary_checks(pr)
        ordinary unless @github.failed_checks(ordinary).empty?
      end

      def ci_failures(task, pr)
        ordinary = ordinary_failures(pr)
        names = ordinary ? @github.failed_checks(ordinary).dup : []
        if (final = failed_final(task, pr))
          failed = final.fetch("jobs").reject { |job| %w[skipped success neutral].include?(job["conclusion"]) }
          names.concat(failed.empty? ? ["final workflow"] : failed.map { |job| job["name"] })
        end
        names.uniq
      end

      def recent_rerun?(task, pr)
        rerun = task.metadata["ci_rerun"]
        rerun && rerun["head"] == pr["headRefOid"] && rerun["signature"] == @github.pr_signature(pr) &&
          Time.now.to_i < rerun["at"] + 600
      end

      def rerun_ci(task, pr)
        if (ordinary = ordinary_failures(pr))
          @github.rerun_failed_checks(ordinary)
          task.metadata["ci_rerun"] = {"head" => pr["headRefOid"], "signature" => @github.pr_signature(ordinary), "at" => Time.now.to_i}
          task.metadata["failed_checks_head"] = pr["headRefOid"]
        end
        if (final = failed_final(task, pr))
          @github.rerun_final_checks(final.fetch("run_id"))
          final["rerun_at"] = Time.now.to_i
        end
      end

      def handle_ci_result(task, pr, outcome, role, data)
        status = data["status"]
        return false unless %w[merge changes_requested rerun_checks rerun_final_checks waiting_for_dependency].include?(status)

        task.metadata.delete("ci_feedback")
        task.metadata.delete("commented_review")
        # The PR snapshot taken after review does not include the final workflow.
        reviewed = task.metadata["final_checks"]
        refresh_final(task, pr)
        current = task.metadata["final_checks"]
        failures = ci_failures(task, pr)
        failed = !failures.empty?
        case status
        when "changes_requested"
          return false if data["ci_cause"] == "code_review"
          if failed && data["ci_cause"] == "regression"
            task.metadata["classified_ci"] = failures
            return false
          end
          return false if !failed && data["ci_cause"] != "regression"
        when "merge"
          return false unless failed
        when "rerun_checks", "rerun_final_checks"
          # A newer failure needs its own review. If another attempt is already
          # running or succeeded, let the normal merge checks follow it.
          same_failure = failed && reviewed == current
          already_rerun = !failed && current && FinalChecks.failed?(reviewed)
          if same_failure || already_rerun
            mark_no_merge(task, data)
            rerun_ci(task, pr) if same_failure
            task.last_review_signature = @github.review_signature(pr)
            decide(task, role, "rerunning")
            return true
          end
        when "waiting_for_dependency"
          if failed && !data["body"].to_s.strip.empty? && (number = dependency_number(task, data["dependency"], outcome))
            remember_reviewed_head(task, pr, role)
            mark_no_merge(task, data)
            task.metadata["ci_dependency"] = {"number" => number, "head" => pr.fetch("headRefOid"), "base" => pr["baseRefName"]}
            link = "[##{number}](https://github.com/#{@github.repo_name}/issues/#{number})"
            post_review_body(task, "#{data["body"].rstrip}\n\n#{link}", outcome, kind: "ci-dependency")
            task.last_review_signature = refreshed_review_signature(task, fallback: @github.review_signature(pr))
            decide(task, role, status)
            return true
          end
        end
        task.metadata["ci_feedback"] = "Check the current failures again. Classify the cause and use a valid open dependency issue when blocked."
        task.last_review_signature = @github.review_signature(pr)
        decide(task, role, "retry")
        true
      end

      def dependency_number(task, dependency, outcome)
        return unless dependency.is_a?(Hash)

        number = Integer(dependency["number"].to_s, 10, exception: false)
        unless number
          title = dependency["title"].to_s.strip
          return if title.empty?

          number = found_issue_number(task, dependency, title, outcome)
        end
        return unless number&.positive? && number != task.issue_number && number != task.pr_number

        issue = @github.reference(number)
        unless issue["kind"] == "issue" && issue["state"] == "open"
          # A closed finding must not hide a new open blocker with the same title.
          task.metadata["found_issues"]&.delete(title) if title
          return
        end

        number unless dependency_cycle?(task, [number] + Array(issue["dependencies"]))
      end

      def dependency_cycle?(task, pending)
        seen = []
        while (number = pending.pop)
          return true if number == task.issue_number || number == task.pr_number
          next if seen.include?(number)

          seen << number
          metadata = @state.task_for_issue(number)&.metadata or next
          pending.concat(Array(metadata["review_dependencies"]))
          pending << metadata["ci_dependency"]["number"] if metadata["ci_dependency"]
        end
        false
      end
    end
  end
end
