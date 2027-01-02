# frozen_string_literal: true

module Ghwatch
  module Actions
    class Reviewer < Base
      include CiReview

      def initialize(worktrees: nil, test_builds: nil, **kwargs)
        super(**kwargs)
        @worktrees = worktrees
        @test_builds = test_builds
      end

      # The test build the request waited for is done: the request goes out
      # as the reviewer wrote it, with links to what was built.
      def announce_test_build(task, status)
        build = task.metadata.delete("test_build")
        section = test_build_section(status)
        data = %w[body reporter_message].to_h { |key| [key, build[key].to_s.strip.empty? ? build[key] : "#{build[key].rstrip}\n\n#{section}"] }
        @log.info("[#{task.id}] the test build is ready; asking for the test")
        ask_for_human_test(task, data, Struct.new(:signature).new(build["signature"]))
        decide(task, "test_build", "ready")
        @state.save_task(task)
      end

      # The reviewer reads why on its next run.
      def test_build_failed(task, reason)
        task.metadata.delete("test_build")
        task.metadata["test_build_failure"] = reason
        @log.info("[#{task.id}] #{reason}; reviewing again")
        decide(task, "test_build", "failed")
        @state.save_task(task)
      end

      def run(task, role: "reviewer")
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        pull_request = snapshot.pull_request || raise("PR ##{task.pr_number} is unavailable")
        if pull_request["isDraft"]
          handle_draft(task, snapshot, pull_request)
          return
        end
        task.metadata.delete("draft_handoff")
        task.issue_number ||= linked_issue_number(pull_request)
        issue = task.issue_number && with_split_plan(@github.issue(task.issue_number))
        return if update_behind_branch(task, pull_request)
        refresh_final(task, pull_request)
        return if skip_repeat_review(task, snapshot, pull_request)

        permitted = role == "deep_reviewer" && can_reimplement?(task, snapshot)
        workspace = review_workspace(task, pull_request) or return
        context = @context_builder.reviewer(task: task, issue: issue, pull_request: pull_request, role: role,
          categories: category_list, allow_reimplementation: permitted)
        outcome = begin
          @roles.run(role, context: context, cwd: workspace, task: task)
        ensure
          finish_shared_review(task, "after the #{role} run")
        end
        remember_outcome(task, outcome)
        record_workspace_changes(task, "after the #{role} run (#{outcome.signature})")

        unless outcome.success?
          retry_failed_role(task, outcome, role)
          return
        end

        latest = TaskSnapshot.capture(task: task, github: @github)
        current = latest.pull_request
        unless current && current["headRefOid"] == pull_request.fetch("headRefOid") && current["state"] == "OPEN"
          task.last_error = "PR changed during review; retry against its current head"
          decide(task, role, "pr_changed")
          @state.save_task(task)
          return
        end

        if outcome.data["status"] == "deep_review" && role == "reviewer"
          proceed = with_found_issues(task, outcome.data, outcome)
          @state.save_task(task)
          return unless proceed

          return run(task, role: "deep_reviewer")
        end

        task.clear_retry
        if outcome.data["status"] != "reimplement"
          apply_result(task, current, outcome, workspace: workspace)
        elsif permitted && unchanged_for_restart?(task, snapshot, latest)
          request_reimplementation(task, latest, outcome)
        else
          @log.warn("[#{task.id}] reimplementation unavailable or review stale, leaving PR open")
          decide(task, role, "pr_changed")
        end
        @state.save_task(task)
      end

      # A person answered a test request. The PR they tested was reviewed
      # already, so it is not reviewed again: the answer decides, as long as
      # the PR still makes the changes they tested (merging the base in since
      # does not count).
      def check_test_result(task)
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        pull_request = snapshot.pull_request || raise("PR ##{task.pr_number} is unavailable")
        unless tested_changes?(task, pull_request)
          @log.info("[#{task.id}] PR ##{task.pr_number} changed since it was tested; reviewing it again")
          decide(task, "test_judge", "pr_changed")
          @state.save_task(task)
          return
        end

        issue = task.issue_number && @github.issue(task.issue_number)
        context = @context_builder.test_judge(task: task, issue: issue, pull_request: pull_request)
        # The judge reads and builds nothing; any existing checkout will do.
        cwd = (task.worktree && File.directory?(task.worktree)) ? task.worktree : @project.root
        outcome = @roles.run("test_judge", context: context, cwd: cwd, task: task)
        remember_outcome(task, outcome)
        unless outcome.success?
          retry_failed_role(task, outcome, "test_judge")
          return
        end

        task.clear_retry
        apply_test_result(task, pull_request, outcome)
        @state.save_task(task)
      end

      def attempt_merge(task)
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        pull_request = snapshot.pull_request || raise("PR ##{task.pr_number} is unavailable")

        result = merge_result(task, snapshot, pull_request)
        decide(task, "merge", result)
        @state.save_task(task)
      end

      # Also run before the observer handles a closed PR. A timeout or restart
      # may have interrupted any GitHub write, including the recovery itself.
      def reconcile_reimplementation(task, snapshot)
        pending = task.metadata.fetch("pending_reimplementation")
        pr = snapshot.pull_request
        number = pending.fetch("number")
        return snapshot unless pr && pr["number"] == number && task.worker_pull_request?(pr)
        return snapshot if pr["mergedAt"] || !@github.own_branch?(pr)
        return snapshot if [snapshot.issue, pr].any? { |item| Github.hands_off?(item, viewer: -> { @github.viewer_login }) }

        labelled = Github.labelled?(pr, Github::REIMPLEMENT_LABEL)
        if labelled && pending["closing"] && pr["state"] == "CLOSED" &&
            snapshot.issue&.dig("state") == "OPEN" && !Github.no_merge?(pr)
          if pr["headRefOid"] == pending.fetch("headRefOid")
            @state.set_setting("auto_reimplemented:#{task.issue_number}", number)
            return snapshot
          end

          # gh pr close has no expected-head check. Undo a close that raced
          # a push before letting the observer discard the worker branch.
          @log.warn("[#{task.id}] PR ##{number} changed during close, reopening for review")
          @github.reopen_pull_request(number)
        end
        if labelled
          @github.remove_issue_label(number, Github::REIMPLEMENT_LABEL)
          snapshot = TaskSnapshot.capture(task: task, github: @github)
          if Github.labelled?(snapshot.pull_request, Github::REIMPLEMENT_LABEL)
            raise "PR ##{number} still has the reimplementation label"
          end
        end
        task.metadata.delete("pending_reimplementation")
        task.metadata.delete("commented_review")
        task.last_review_signature = nil
        snapshot
      end

      private

      def can_reimplement?(task, snapshot, labelled: false)
        issue = snapshot.issue
        pr = snapshot.pull_request
        return false unless pr && task.worker_pull_request?(pr) && issue&.dig("state") == "OPEN"
        return false unless pr["state"] == "OPEN" && !pr["isDraft"] && !pr["mergedAt"] && pr["headRefOid"]
        return false unless Github.labelled?(pr, Github::REIMPLEMENT_LABEL) == labelled
        return false if [issue, pr].any? { |item| Github.no_merge?(item) || Github.hands_off?(item, viewer: -> { @github.viewer_login }) }

        pr.dig("headRepository", "nameWithOwner") == @github.repo_name &&
          pr["baseRefName"] == @github.default_branch && !@state.setting("auto_reimplemented:#{task.issue_number}")
      end

      # Ignore only the handoff we just posted. A new review, reply, push or
      # change in scope invalidates the decision, including during labelling.
      def unchanged_for_restart?(task, reviewed, latest, marker: nil)
        return false unless can_reimplement?(task, latest, labelled: !marker.nil?)
        return false unless reviewed.issue_signature == latest.issue_signature

        pr = latest.pull_request
        return false unless pr.values_at("title", "body") == reviewed.pull_request.values_at("title", "body")

        if marker
          comments = Array(pr["comments"])
          others = comments.reject { |c| c["body"].to_s.include?(marker) }
          return false unless others.size == comments.size - 1

          pr = pr.merge("comments" => others)
        end
        reviewed.review_signature == @github.review_signature(pr)
      end

      def request_reimplementation(task, reviewed, outcome)
        data = with_found_issues(task, outcome.data, outcome) or return
        body = data.values_at(*Result::REIMPLEMENT_FIELDS).join("\n\n")
        marker = post_review_body(task, body, outcome, kind: "reimplement") or raise "missing reimplementation comment marker"
        close_for_reimplementation(task, reviewed, marker)
        decide(task, "deep_reviewer", "pr_changed")
      end

      def close_for_reimplementation(task, reviewed, marker)
        number = task.pr_number
        pending = reviewed.pull_request.slice("number", "headRefOid")
        task.metadata["pending_reimplementation"] = pending
        @state.save_task(task)
        @github.add_issue_label(number, Github::REIMPLEMENT_LABEL, color: "d4c5f9",
          description: "Start over from the default branch when this worker PR closes unmerged")
        latest = TaskSnapshot.capture(task: task, github: @github)
        unless unchanged_for_restart?(task, reviewed, latest, marker: marker)
          return reconcile_reimplementation(task, latest)
        end

        pending["closing"] = true
        @state.save_task(task)
        begin
          @github.close_pull_request(number)
        ensure
          reconcile_reimplementation(task, TaskSnapshot.capture(task: task, github: @github))
        end
      end

      # Run at the start of review so a transient CLI error retries the
      # handoff without asking the worker to repeat the implementation.
      def handle_draft(task, snapshot, pr)
        handoff = task.metadata["draft_handoff"]
        eligible = handoff && handoff == pr.slice("number", "headRefOid") &&
          pr["state"] == "OPEN" && pr["headRefOid"] && task.issue_number && !task.metadata["external_pr"] &&
          !task.metadata["review_only"] && task.pr_number == pr["number"] && task.branch == pr["headRefName"] &&
          pr.dig("headRepository", "nameWithOwner") == @github.repo_name &&
          pr.dig("author", "login") == @github.viewer_login &&
          !Github.hands_off?(pr, viewer: -> { @github.viewer_login })
        if eligible && @github.ready_pull_request(task.pr_number, expected_head: pr["headRefOid"])
          @log.info("[#{task.id}] marked PR ##{task.pr_number} ready for review")
          decide(task, "reviewer", "draft_ready")
        else
          task.last_review_signature = snapshot.review_signature
          decide(task, "reviewer", "draft_wait")
        end
        task.metadata.delete("draft_handoff")
        @state.save_task(task)
      end

      def merge_result(task, snapshot, pull_request)
        return "pr_changed" if pull_request["isDraft"]
        return "pr_changed" if task.last_review_signature != snapshot.review_signature
        return keep_unmerged(task, pull_request) if Github.no_merge?(pull_request)
        return "pending" if Github.labelled?(pull_request, Github::REIMPLEMENT_LABEL)
        return "manual" unless @config.auto_merge?

        if @config.reviewer_requires_green_checks? && !@github.checks_green?(pull_request) && @config.final_checks_workflow
          pull_request = FinalChecks.new(@github, @config.final_checks_workflow).ordinary_checks(pull_request)
        end
        checks_ready = !@config.reviewer_requires_green_checks? || @github.checks_green?(pull_request)
        unless checks_ready
          return "pending" if @github.checks_pending?(pull_request)
          unless @github.failed_checks(pull_request).empty?
            return recent_rerun?(task, pull_request) ? "pending" : "ci_failed"
          end
          return rerun_stalled_checks(task, pull_request) unless @github.stalled_checks(pull_request).empty?

          return "pending"
        end
        final = final_checks(task, pull_request)
        return final if final
        return "pending" unless @github.mergeable?(pull_request)

        begin
          @github.merge_pull_request(task.pr_number, method: @config.merge_method)
        rescue => e
          # Let the task engine read the current PR again before another attempt.
          raise if retry_route_error?(task, e.message)
          return "pr_changed" if e.message.include?("Pull Request is still a draft")

          task.last_error = "merge failed: #{e.message}"
          ask_about_refused_merge(task, e.message)
          return "refused"
        end
        task.metadata.delete("route_retries")
        task.last_error = nil
        "merged"
      end

      # A no-merge PR that passed review and its checks: say so once per head
      # and leave closing it to a person.
      def keep_unmerged(task, pull_request)
        head = pull_request["headRefOid"]
        return "no_merge" if task.metadata["no_merge_noted"] == head

        body = <<~TEXT
          This PR is labelled `#{Github::NO_MERGE_LABEL}`: it passed review, and ghwatch will not merge it. Close it once it has served its purpose (for example when the measurement is done); ghwatch then ends its work on it without opening another PR.
        TEXT
        @github.post_pr_comment(task.pr_number, body, kind: "no-merge", model_signature: "ghwatch")
        task.metadata["no_merge_noted"] = head
        "no_merge"
      end

      # Jobs GitHub cancelled because no runner took them failed nothing in
      # the PR: they are run again, waiting longer each time (15 minutes,
      # doubled), and a person is asked only after STALLED_RERUNS tries.
      STALLED_RERUNS = 5
      STALLED_WAIT = 900

      def rerun_stalled_checks(task, pull_request)
        head = pull_request["headRefOid"]
        stalled = @github.stalled_checks(pull_request).sort
        record = task.metadata["stalled_reruns"]
        record = {"head" => head, "count" => 0, "at" => 0} unless record && record["head"] == head
        now = Time.now.to_i
        if record["count"] < STALLED_RERUNS
          wait = (record["count"].zero? ? 0 : STALLED_WAIT * 2**(record["count"] - 1))
          return "pending" if now < record["at"] + wait

          @github.rerun_stalled_checks(pull_request)
          task.metadata["stalled_reruns"] = record.merge("count" => record["count"] + 1, "at" => now)
          @log.info("[#{task.id}] no runner took #{stalled.join(", ")} of PR ##{task.pr_number}; ran them again " \
            "(#{record["count"] + 1}/#{STALLED_RERUNS})")
          return "pending"
        end

        body = <<~TEXT
          This PR was approved, but GitHub found no runner for #{stalled.join(", ")} on #{head}, #{STALLED_RERUNS} times over several hours, and cancelled the jobs before they started.

          Please rerun them when runners are available, or merge by hand, and reply here; the PR will be reviewed again.
        TEXT
        outcome = Struct.new(:signature).new("ghwatch")
        wait_for_human(task, body, outcome, kind: "human-question", target: :pull_request)
        "checks_failed"
      end

      # The checks only the final workflow runs (other platforms): started
      # once on the approved head, after the PR's own checks passed. Its jobs
      # join the head's checks, and are judged with them. nil once it is done.
      FINAL_CHECKS_START = 600

      def final_checks(task, pull_request)
        workflow = @config.final_checks_workflow or return nil
        head = pull_request["headRefOid"]
        unless @github.own_branch?(pull_request)
          return "manual" if task.metadata["final_checks_noted"] == head

          body = <<~TEXT
            This PR was approved, but its head is on another repository, where ghwatch cannot start `#{workflow}` for the final checks. Run them some other way, or merge by hand.
          TEXT
          @github.post_pr_comment(task.pr_number, body, kind: "final-checks", model_signature: "ghwatch")
          task.metadata["final_checks_noted"] = head
          return "manual"
        end

        result = FinalChecks.new(@github, workflow).refresh(task, head)
        if result
          return "pending" unless result["status"] == "completed"
          return nil unless FinalChecks.failed?(result)
          return "pending" if result["rerun_at"] && Time.now.to_i < result["rerun_at"] + FINAL_CHECKS_START

          return "ci_failed"
        end

        started = task.metadata["final_checks"]
        return "pending" if started && started["at"] && started["head"] == head && Time.now.to_i < started["at"] + FINAL_CHECKS_START

        begin
          @github.dispatch_workflow(workflow, ref: pull_request.fetch("headRefName"))
        rescue => e
          raise unless e.message.include?("workflow_dispatch")

          return update_for_final_checks(task, pull_request, workflow)
        end
        task.metadata["final_checks"] = {"head" => head, "at" => Time.now.to_i}
        @log.info("[#{task.id}] started #{workflow} on #{head} of PR ##{task.pr_number} for the final checks")
        "pending"
      end

      # A branch made before the workflow could be started has it without the
      # workflow_dispatch trigger: the base is merged in, and the new head is
      # reviewed. Asked once per head; a person is asked when the update is
      # refused, or the head has not moved 10 minutes later.
      def update_for_final_checks(task, pull_request, workflow)
        head = pull_request["headRefOid"]
        asked = task.metadata["final_checks_update"]
        return "pending" if asked && asked["head"] == head && Time.now.to_i < asked["at"] + FINAL_CHECKS_START

        unless asked && asked["head"] == head
          begin
            @github.update_pull_request_branch(task.pr_number, expected_head: head)
            task.metadata.delete("route_retries")
            task.metadata["final_checks_update"] = {"head" => head, "at" => Time.now.to_i}
            @log.info("[#{task.id}] #{workflow} on PR ##{task.pr_number} cannot be started yet; merging its base in")
            return "pending"
          rescue => e
            raise if retry_route_error?(task, e.message)

            @log.warn("[#{task.id}] could not update PR ##{task.pr_number} for the final checks: #{e.message}")
          end
        end
        body = <<~TEXT
          This PR was approved, but `#{workflow}` on its branch has no `workflow_dispatch` trigger, so ghwatch cannot start the final checks, and updating the branch from its base did not help.

          Please update the branch (or run the checks some other way) and reply here; the PR will be reviewed again.
        TEXT
        outcome = Struct.new(:signature).new("ghwatch")
        wait_for_human(task, body, outcome, kind: "human-question", target: :pull_request)
        "checks_failed"
      end

      def ask_about_refused_merge(task, message)
        body = <<~TEXT
          This PR was approved and its required checks passed, but the merge failed:

          ```
          #{message.strip}
          ```

          Please resolve the blocker and reply here so ghwatch can review the PR again.
        TEXT
        outcome = Struct.new(:signature).new("ghwatch")
        wait_for_human(task, body, outcome, kind: "human-question", target: :pull_request)
      end

      # Reviews the PR as it would merge: a head behind its base is first
      # updated on GitHub, and the review runs against the new head. A refused
      # update (conflict, fork permissions) is not retried for the same head,
      # nor is an update requested twice while GitHub has not applied it yet.
      def update_behind_branch(task, pull_request)
        return false unless @config.update_pr_branches?

        head = pull_request.fetch("headRefOid")
        return false if [task.metadata["branch_update_failed_head"], task.metadata["branch_updated_from"]].include?(head)
        return false unless @worktrees.behind_base?(task, pull_request)

        @github.update_pull_request_branch(task.pr_number, expected_head: head)
        @log.info("[#{task.id}] PR ##{task.pr_number} was behind its base; updated it before review")
        wait_for_new_head(task.pr_number, head)
        task.metadata["branch_updated_from"] = head
        decide(task, "reviewer", "branch_updated")
        @state.save_task(task)
        true
      rescue => e
        @log.warn("[#{task.id}] could not update PR ##{task.pr_number} from its base; reviewing it as is: #{e.message}")
        task.metadata["branch_update_failed_head"] = head
        false
      end

      # GitHub applies the update asynchronously; reviewing before the new head
      # appears would review the old one and be discarded.
      def wait_for_new_head(number, head)
        deadline = Time.now + branch_update_wait
        while Time.now < deadline
          return if @github.pull_request(number)&.fetch("headRefOid", head) != head

          sleep 2
        end
      end

      def branch_update_wait = 60

      def record_workspace_changes(task, trigger)
        @worktrees.record_workspace_changes(task, trigger: trigger)
      rescue => e
        @log.warn("[#{task.id}] could not check the review workspace: #{e.message}")
      end

      # The task worktree, at the PR head, so the review reuses what the
      # worker built; a separate workspace for a PR ghwatch only reviews. A
      # task worktree that cannot follow the PR without losing something
      # means the work went astray, and a person decides.
      def review_workspace(task, pull_request)
        return @worktrees.prepare_review(task, pull_request, state: @state) unless @worktrees.shared_review?(task)

        followed = @worktrees.follow_pull_request(task, pull_request)
        if followed.is_a?(String)
          ask_about_diverged_worktree(task, pull_request, followed)
          return nil
        end

        release_separate_workspace(task)
        @worktrees.begin_shared_review(task, state: @state)
      end

      def ask_about_diverged_worktree(task, pull_request, reason)
        @log.warn("[#{task.id}] the task worktree cannot follow PR ##{task.pr_number}: #{reason}")
        body = <<~TEXT
          Before reviewing this PR, ghwatch could not bring the task worktree to the PR head #{pull_request["headRefOid"]}: #{reason}.

          The review runs in that worktree to reuse what the worker built, so it has to match the PR. Please decide which is right (push the worktree's commits to the PR, or discard them so the worktree follows the PR) and reply here; the PR will then be reviewed.
        TEXT
        wait_for_human(task, body, Struct.new(:signature).new("ghwatch"), kind: "human-question", target: :pull_request)
        decide(task, "reviewer", "workspace_diverged")
        @state.save_task(task)
      end

      # A workspace from before reviews moved into the task worktree.
      def release_separate_workspace(task)
        @worktrees.cleanup_review(task)
      rescue => e
        @log.warn("[#{task.id}] could not remove the separate review workspace: #{e.message}")
      end

      def finish_shared_review(task, trigger)
        @worktrees.end_shared_review(task, trigger: trigger)
      rescue => e
        @log.error("[#{task.id}] could not put the task worktree back after the review: #{e.message}")
      end

      def linked_issue_number(pull_request)
        Array(pull_request["closingIssuesReferences"]).first&.fetch("number", nil)
      end

      def apply_result(task, pull_request, outcome, workspace: nil)
        role = outcome.respond_to?(:role) ? (outcome.role || "reviewer") : "reviewer"
        data = with_found_issues(task, outcome.data, outcome) or return

        data = data.merge("status" => "retry") if retry_unreachable_host?(task, data)
        return if handle_ci_result(task, pull_request, outcome, role, data)

        task.metadata.delete("test_build_failure")
        initial_signature = @github.review_signature(pull_request)
        task.metadata.delete("commented_review")

        remember_reviewed_head(task, pull_request, role) unless data["status"] == "retry"
        mark_no_merge(task, data)
        @categories.apply(task.pr_number, data["category"]) if @categories && data["category"] && data["status"] != "retry"
        case data["status"]
        when "merge"
          post_review_body(task, data["body"], outcome, kind: "review-ok")
          task.last_review_signature = refreshed_review_signature(task, fallback: initial_signature)
        when "changes_requested"
          post_review_body(task, data.fetch("body"), outcome, kind: "changes-requested")
          task.last_review_signature = refreshed_review_signature(task, fallback: initial_signature)
          return leave_to_author(task, pull_request, role) if task.metadata["review_only"]
          if data["ci_cause"] == "regression"
            return decide(task, role, "ci_regression", head: pull_request["headRefOid"], failed: task.metadata.fetch("classified_ci"))
          end
        when "waiting_for_human_input"
          task.last_review_signature = initial_signature
          wait_for_human(task, data.fetch("body"), outcome, kind: "human-question", target: :pull_request)
        when "waiting_for_human_test"
          data = with_screenshots(task, data, workspace)
          return decide(task, role, "failed") unless data

          task.last_review_signature = initial_signature
          task.metadata["human_test_head"] = pull_request["headRefOid"]
          runs = Array(data["test_build_runs"]).filter_map { |id| Integer(id, exception: false) }
          return wait_for_test_build(task, role, data, outcome, runs) if !runs.empty? && @test_builds

          ask_for_human_test(task, data, outcome)
        when "split"
          # Someone else's PR is theirs to shape: the review stands as a comment.
          if task.issue_number.nil? || task.metadata["review_only"]
            data = data.merge("status" => "comment")
            post_review_body(task, data.fetch("body"), outcome, kind: "review-comment")
            task.last_review_signature = refreshed_review_signature(task, fallback: initial_signature)
            remember_comment(task, pull_request)
          else
            post_review_body(task, data.fetch("body"), outcome, kind: "review-split")
            task.last_review_signature = refreshed_review_signature(task, fallback: initial_signature)
            task.metadata["split_reason"] = data["reason"].to_s.strip
          end
        when "comment"
          post_review_body(task, data.fetch("body"), outcome, kind: "review-comment")
          task.last_review_signature = refreshed_review_signature(task, fallback: initial_signature)
          remember_comment(task, pull_request)
        when "retry"
          task.last_review_signature = initial_signature
        else
          raise "unknown review status #{data["status"].inspect}"
        end
        decide(task, role, data["status"], rework_context(data, "review"))
      end

      # Where the next review of this PR can start from. A deep review also
      # counts for the normal reviewer, but not the other way round: the deep
      # reviewer sees the whole PR at least once.
      def remember_reviewed_head(task, pull_request, role)
        head = pull_request["headRefOid"]
        return unless head

        known = task.metadata["reviewed_heads"]
        heads = (known.is_a?(Hash) && known["pr"] == task.pr_number) ? known : {"pr" => task.pr_number}
        task.metadata["reviewed_heads"] = heads.merge("reviewer" => head, role => head)
      end

      # What the worker is sent back for, kept for later rounds and for the
      # person asked once the rounds run out.
      def rework_context(data, source)
        return {} unless %w[changes_requested problem].include?(data["status"])

        rework = data["rework"].is_a?(Hash) ? data["rework"] : {}
        summary = rework["summary"] || data["reason"] || data["body"].to_s.lines.find { |line| !line.strip.empty? }
        {rework: rework.slice("main_problem_solved", "simplify", "theme", "repeats_theme", "options").merge("source" => source, "summary" => summary)}
      end

      # Someone else's PR: its author makes the changes. The review is not
      # repeated for this head until they push or comment.
      def leave_to_author(task, pull_request, role)
        remember_comment(task, pull_request, author_changes: true)
        decide(task, role, "author_changes")
      end

      def tested_changes?(task, pull_request)
        tested = task.metadata["human_test_head"]
        head = pull_request["headRefOid"]
        return false unless tested && head
        return true if tested == head

        @worktrees.same_changes?(task, base: pull_request["baseRefName"], from: tested, to: head)
      rescue => e
        @log.warn("[#{task.id}] could not compare the PR with the tested head: #{e.message}")
        false
      end

      def apply_test_result(task, pull_request, outcome)
        data = outcome.data
        case data["status"]
        when "passed"
          task.metadata["passed_test"] = {"head" => pull_request["headRefOid"], "answer" => task.metadata["human_answer"], "summary" => data["body"]}
          post_review_body(task, data["body"], outcome, kind: "review-ok")
          task.last_review_signature = refreshed_review_signature(task, fallback: @github.review_signature(pull_request))
        when "problem", "changes_requested"
          post_review_body(task, data.fetch("body"), outcome, kind: "changes-requested")
          return leave_to_author(task, pull_request, "test_judge") if task.metadata["review_only"]
        when "incomplete"
          message = data["reporter_message"].to_s.strip.empty? ? data.fetch("body") : data["reporter_message"]
          wait_for_human(task, message, outcome, kind: "human-test", target: task.issue_number ? :issue : :pull_request)
        when "delegated", "retry"
          nil
        else
          raise "unknown test result status #{data["status"].inspect}"
        end
        decide(task, "test_judge", data["status"], rework_context(data, "test"))
      end

      # Problems the review found outside what the PR causes are filed as
      # issues, so they outlive the review; each title once per task, and not
      # when an open issue already has it.
      def with_found_issues(task, data, outcome)
        found = Array(data["new_issues"]).select { |issue| issue.is_a?(Hash) && !issue["title"].to_s.strip.empty? && !issue["body"].to_s.strip.empty? }
        return data if found.empty? || !@config.file_found_issues?

        waits = []
        missing = false
        lines = found.filter_map do |issue|
          title = issue["title"].strip
          number = found_issue_number(task, issue, title, outcome)
          if issue["order"] == "issue_first"
            missing = true unless number
            waits << number if number && dependency_number(task, {"number" => number}, outcome)
          end
          "- ##{number} #{title}" if number
        end.uniq
        if missing
          task.last_error = "could not file a prerequisite issue"
          decide(task, "reviewer", "retry")
          return
        end
        heading = japanese? ? "別の Issue にしたもの:" : "Filed as separate issues:"
        if lines.any? && !data["body"].to_s.strip.empty?
          data = data.merge("body" => "#{data["body"].rstrip}\n\n#{heading}\n#{lines.join("\n")}")
        end
        return data if waits.empty?

        links = waits.uniq.map { |n| "[##{n}](https://github.com/#{@github.repo_name}/issues/#{n})" }.join(", ")
        note = japanese? ? "#{links} の完了を待って、この PR を再レビューします。" : "Waiting for #{links} before reviewing this PR again."
        post_review_body(task, [data["body"], note].compact.join("\n\n"), outcome, kind: "review-dependency")
        task.metadata["review_dependencies"] = waits.uniq
        task.metadata.delete("commented_review")
        task.metadata.delete("reviewed_heads")
        decide(task, "reviewer", "issue_first")
        nil
      end

      # Both paths can report the same problem before GitHub search indexes it.
      def found_issue_number(task, issue, title, outcome)
        filed = task.metadata["found_issues"] ||= {}
        return filed[title] if filed[title]

        number = @github.open_issue_titled(title)&.fetch("number")
        if !number && @config.file_found_issues? && !issue["body"].to_s.strip.empty?
          number = file_found_issue(task, issue, title, outcome)
        end
        filed[title] = number if number
      end

      def file_found_issue(task, issue, title, outcome)
        origin = japanese? ? "PR ##{task.pr_number} のレビューで見つかりました。" : "Found while reviewing PR ##{task.pr_number}."
        if issue["order"] == "pr_first"
          origin += "\n\n#{japanese? ? "依存" : "Depends on"}: ##{task.pr_number}"
        end
        number = @github.create_issue(title, "#{issue["body"].rstrip}\n\n#{origin}", kind: Github::FOUND_ISSUE_KIND,
          model_signature: outcome.signature)
        @log.info("[#{task.id}] filed issue ##{number}: #{title}")
        number
      rescue => e
        @log.warn("[#{task.id}] could not file the issue #{title.inspect}: #{e.message}")
        nil
      end

      def japanese? = @config.respond_to?(:human_language) && @config.human_language.to_s.start_with?("ja")

      # The reviewer's screenshots, published and shown under the request. A
      # request to judge by looking that has nothing to look at is not sent:
      # the review runs again.
      def with_screenshots(task, data, workspace)
        screenshots = Array(data["screenshots"])
        needed = data["human_check"] == "screenshots"
        raise WorktreeManager::ScreenshotError, "a screenshot check came without screenshots" if needed && screenshots.empty?
        return data if screenshots.empty?

        published = @worktrees.publish_screenshots(task, workspace, screenshots)
        gallery = published.each_with_index.map do |screenshot, index|
          "**#{index + 1}. #{screenshot[:caption]}**\n\n![#{screenshot[:caption]}](#{screenshot[:url]})"
        end.join("\n\n")
        data.merge(%w[body reporter_message].filter_map { |key| [key, "#{data[key].to_s.rstrip}\n\n#{gallery}"] unless data[key].to_s.strip.empty? }.to_h)
      rescue WorktreeManager::ScreenshotError, RuntimeError => e
        unless needed
          @log.warn("[#{task.id}] could not publish the screenshots: #{e.message}; asking without them")
          return data
        end

        task.last_error = "screenshots could not be shown: #{e.message}"
        @log.warn("[#{task.id}] #{task.last_error}; reviewing again")
        nil
      end

      # The request waits for the build; TestBuildWatcher looks at it.
      def wait_for_test_build(task, role, data, outcome, runs)
        task.metadata["test_build"] = @test_builds.plan(runs).merge(
          "body" => data["body"], "reporter_message" => data["reporter_message"], "signature" => outcome.signature
        )
        @log.info("[#{task.id}] waiting for test build run #{runs.join(", ")} before asking for the test")
        decide(task, role, "test_build")
      end

      def test_build_section(status)
        lines = status.runs.map do |run|
          artifacts = status.artifacts.select { |each_run, _| each_run["id"] == run["id"] }
            .map { |_, artifact| "  - [#{artifact["name"]}](#{@github.artifact_url(run["id"], artifact["id"])})" }
          ["- [#{run["display_title"] || run["name"]}](#{run["html_url"]})", *artifacts].join("\n")
        end
        heading = japanese? ? "**テストビルド**(取得には GitHub へのログインが必要です)" : "**Test build** (sign in to GitHub to download)"
        "#{heading}\n#{lines.join("\n")}"
      end

      # The review stays on the PR; the reporter gets a request written for
      # them on the issue they follow.
      def ask_for_human_test(task, data, outcome)
        unless task.issue_number
          wait_for_human(task, data.fetch("body"), outcome, kind: "human-test", target: :pull_request)
          return
        end

        message = data["reporter_message"].to_s
        raise "waiting_for_human_test for issue ##{task.issue_number} needs reporter_message" if message.strip.empty?

        post_review_body(task, data["body"], outcome, kind: "review-comment")
        wait_for_human(task, message, outcome, kind: "human-test", target: :issue)
      end

      def post_review_body(task, body, outcome, kind:)
        return if body.to_s.strip.empty?

        @github.post_pr_comment(
          task.pr_number,
          body,
          kind: kind,
          model_signature: outcome.signature
        )
      end

      # A non-blocking comment changes nothing by itself, so reviewing the same
      # head again only repeats it. Wait for something to change instead: new
      # activity on the PR, or, while checks are still running, their end.
      def skip_repeat_review(task, snapshot, pull_request)
        last = task.metadata["commented_review"]
        return false unless last && last["head"] == pull_request["headRefOid"]

        unchanged = last["review"] == snapshot.review_signature && last["pr"] == snapshot.pull_request_signature
        pending = @config.reviewer_requires_green_checks? && @github.checks_pending?(pull_request)
        return false unless unchanged || pending

        @log.info("[#{task.id}] PR ##{task.pr_number} already reviewed at this head; waiting for " \
          "#{unchanged ? "new activity" : "its checks to finish"}")
        decide(task, "reviewer", "already_reviewed")
        @state.save_task(task)
        true
      end

      def remember_comment(task, pull_request, author_changes: false)
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        task.metadata["commented_review"] = {
          "author_changes" => author_changes,
          "head" => pull_request["headRefOid"],
          "review" => snapshot.review_signature,
          "pr" => snapshot.pull_request_signature
        }
      rescue => e
        @log.warn("[#{task.id}] could not remember the review comment: #{e.message}")
      end

      def refreshed_review_signature(task, fallback:)
        snapshot = TaskSnapshot.capture(task: task, github: @github)
        snapshot.review_signature || fallback
      rescue => e
        @log.warn("[#{task.id}] could not refresh review signature after comment: #{e.message}")
        fallback
      end
    end
  end
end
