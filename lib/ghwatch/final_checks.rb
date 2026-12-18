# frozen_string_literal: true

module Ghwatch
  class FinalChecks
    def initialize(github, workflow)
      @github = github
      @workflow = workflow
    end

    # GitHub can also list dispatched jobs in the PR rollup. Keep ordinary
    # checks independent, even when their job names match the final ones.
    def ordinary_checks(pr)
      checks = Array(pr["statusCheckRollup"])
      return pr unless @workflow && checks.any? { |c| c["detailsUrl"].to_s.include?("/actions/runs/") }

      ids = @github.dispatched_runs(@workflow, head_sha: pr.fetch("headRefOid")).map { |run| run.fetch("id").to_s }
      ordinary = checks.reject { |c| ids.include?(c["detailsUrl"].to_s[%r{/actions/runs/(\d+)}, 1]) }
      pr.merge("statusCheckRollup" => ordinary)
    end

    # Reruns keep the run id. Only carry a rerun timestamp across identical results.
    def refresh(task, head)
      previous = task.metadata["final_checks"]
      if previous && (previous["head"] != head || previous["workflow"] && previous["workflow"] != @workflow)
        task.metadata.delete("final_checks")
      end
      return unless @workflow && head

      runs = @github.dispatched_runs(@workflow, head_sha: head)
      run = runs.max_by { |r| [r["created_at"].to_s, r.fetch("id")] }
      unless run
        task.metadata.delete("final_checks") if previous && previous["run_id"]
        return
      end

      result = run.slice("status", "conclusion", "html_url").merge(
        "head" => head, "workflow" => @workflow, "run_id" => run.fetch("id"), "attempt" => run.fetch("run_attempt")
      )
      if result["status"] == "completed"
        result["jobs"] = @github.workflow_jobs(result["run_id"])
        if result["conclusion"] == "success" && task.last_error.to_s.start_with?("gh run rerun #{result["run_id"]} --failed failed:")
          task.last_error = nil
        end
        if previous && previous.except("exception", "rerun_at") == result
          result.merge!(previous.slice("rerun_at"))
        end
      end
      task.metadata["final_checks"] = result
    end

    def self.failed?(result)
      result && result["status"] == "completed" && result["conclusion"] != "success"
    end
  end
end
