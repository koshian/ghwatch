# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "minitest/mock"

class PrIdentityTest < Minitest::Test
  class Github
    attr_accessor :pr
    attr_reader :comments, :lookups

    def initialize
      @comments = []
      @lookups = []
    end

    def issue(number)
      {"number" => number, "state" => "OPEN", "author" => {"login" => "reporter"}}
    end

    def pull_request(number)
      @lookups << number
      raise "not a pull request" unless pr && pr["number"] == number

      pr
    end

    def pull_request_for_branch(branch, since: nil)
      pr if pr && pr["headRefName"] == branch
    end

    def issue_signature(issue)
      "issue"
    end

    def pr_signature(pr)
      "pr"
    end

    def review_signature(pr)
      "review"
    end

    def post_issue_comment(number, body, **options)
      @comments << [:issue, number, body]
      "marker"
    end

    def post_pr_comment(number, body, **options)
      @comments << [:pr, number, body]
      "marker"
    end

    def owner_login = "koshian"

    def repo_name = "koshian/demo"

    def viewer_login = "koshian"

    def ready_pull_request(number, expected_head:)
      @comments << [:ready, number, expected_head]
      true
    end

    def human_comments_after(number, marker:)
      @lookups << number
      ["reply"]
    end
  end

  class State
    attr_reader :tasks

    def initialize(task)
      @tasks = [task]
    end

    def save_task(task)
      task
    end

    def task(id) = tasks.find { |task| task.id == id }

    def estimate(number) = nil

    def add_effort(number, **) = nil
  end

  class Action
    attr_reader :calls

    def initialize
      @calls = []
    end

    def run(task)
      @calls << task.pr_number
    end
  end

  def setup
    @task = Ghwatch::Task.for_issue(160, branch: "ghwatch/issue-160", worktree: nil)
    @github = Github.new
    @state = State.new(@task)
    @config = OpenStruct.new(retry_after: 60)
    @reviewer = Action.new
    @finalizer = Action.new
    @human_channel = Ghwatch::HumanChannel.new(github: @github)
    @engine = Ghwatch::TaskEngine.new(
      state: @state, github: @github, config: @config, human_channel: @human_channel,
      worker_action: Action.new, reviewer_action: @reviewer, finalizer_action: @finalizer
    )
  end

  def create_pr
    @github.pr = {"number" => 164, "headRefName" => @task.branch, "state" => "OPEN", "isDraft" => false}
  end

  def action_options
    {
      project: OpenStruct.new(root: "."), config: @config, state: @state, github: @github,
      roles: nil, context_builder: nil, human_channel: @human_channel
    }
  end

  def test_missing_pr_prevents_review_and_finalization_and_a_later_pr_resumes_review
    %w[waiting_for_review ready_to_merge finalizing].each do |state|
      @task.transition_to(state, retry_at: 0)
      @engine.run_due
      assert_equal "continuing", @task.state
      assert @task.retry_at
      assert_nil @task.pr_number
    end
    assert_empty @reviewer.calls
    assert_empty @finalizer.calls
    assert_empty @github.comments

    create_pr
    @engine.reconcile_all
    @engine.run_due
    assert_equal 160, @task.issue_number
    assert_equal 164, @task.pr_number
    assert_equal [164], @reviewer.calls
  end

  def test_worker_does_not_store_an_issue_number_as_a_pr_number
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    outcome = OpenStruct.new(data: {"status" => "waiting_for_review", "pr" => 160})
    assert_raises(RuntimeError) { worker.send(:apply_result, @task, outcome) }
    assert_nil @task.pr_number
    assert_equal "implementing", @task.state
    assert_equal [160], @github.lookups
    assert_empty @github.comments
  end

  def test_worker_cannot_replace_an_assigned_pr_or_request_review_with_conflicts
    create_pr
    @task.pr_number = 164
    @task.state = "changes_requested"
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    @github.pr["mergeable"] = "CONFLICTING"
    outcome = OpenStruct.new(data: {"status" => "waiting_for_review", "pr" => 164})
    assert_raises(RuntimeError) { worker.send(:apply_result, @task, outcome) }
    @github.pr["number"] = 165
    @github.pr["mergeable"] = "MERGEABLE"
    outcome.data["pr"] = 165
    assert_raises(RuntimeError) { worker.send(:apply_result, @task, outcome) }
    assert_equal 164, @task.pr_number
    assert_equal "changes_requested", @task.state
    assert_empty @github.comments
  end

  def test_reviewer_environment_request_waits_on_the_pr_and_reply_resumes_review
    create_pr
    @task.pr_number = 164
    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    body = "Install fontconfig and fonts-dejavu-core: sudo apt install fontconfig fonts-dejavu-core. Verify with fc-match, then reply on this PR."
    reviewer.send(:apply_result, @task, @github.pr, OpenStruct.new(
      data: {"status" => "waiting_for_human_input", "body" => body}, signature: "reviewer"
    ))
    assert_equal "waiting_for_human_input", @task.state
    assert_equal 164, @task.metadata["human_conversation_number"]
    assert_equal "waiting_for_review", @task.metadata["resume_state"]
    assert_nil @task.retry_at
    assert_equal [[:pr, 164, "@koshian\n\n#{body}"]], @github.comments
    @engine.run_due
    assert_empty @reviewer.calls
    @engine.reconcile_all
    assert_equal "waiting_for_human_input", @task.state, "no reply yet"
    @github.pr["comments"] = [{"id" => 1, "body" => "question <!-- marker -->"}, {"id" => 2, "body" => "Installed."}]
    @engine.reconcile_all
    assert_equal "waiting_for_review", @task.state
    @engine.run_due
    assert_equal [164], @reviewer.calls
  end

  def test_unreachable_host_keeps_issue_work_in_its_current_phase
    roles = Object.new
    def roles.run(role, **)
      data = {"status" => "waiting_for_human_input", "input_kind" => "access",
              "automation_limit" => "connect: EHOSTUNREACH", "question" => "Restore access?", "comment" => "Restore access?"}
      Ghwatch::RoleRunner::Outcome.new(success: true, role: role, runner: "test", model: "test",
        data: data, error_kind: nil, error: nil, raw_output: "")
    end
    options = action_options.merge(roles: roles, context_builder: Ghwatch::ContextBuilder.new(config: @config),
      log: Ghwatch::Log.new(StringIO.new))
    [
      ["splitting", Ghwatch::Actions::Splitter.new(**options)],
      ["implementing", Ghwatch::Actions::Worker.new(**options, worktrees: nil, command: Ghwatch::Command.new)],
      ["finalizing", Ghwatch::Actions::Finalizer.new(**options, worktrees: nil)]
    ].each do |state, action|
      task = Ghwatch::Task.for_issue(160, branch: "b", worktree: nil, state: state)
      if state == "finalizing"
        task.pr_number = 164
        @github.pr = {"number" => 164, "state" => "MERGED", "mergedAt" => "2026-10-16T08:00:00Z"}
      end
      action.run(task)
      assert_equal state, task.state
      assert_in_delta Time.now.to_i + 60, task.retry_at, 2
      assert_empty @github.comments
    end
  end

  def test_reconciliation_recovers_a_review_wait_without_a_retry_or_a_pr
    @task.transition_to("waiting_for_review")
    @engine.reconcile_all
    assert_equal "continuing", @task.state
    assert @task.retry_at
    assert_empty @reviewer.calls
  end

  def test_github_uses_pr_lookup_and_does_not_fall_back_to_the_issues_api
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(argv: [], stdout: "", stderr: "not a pull request", exit_code: 1, timed_out: false)
    command.expect(:run, result) do |*args, **options|
      args.first(4) == ["gh", "pr", "view", "160"]
    end
    github = Ghwatch::Github.new(project: OpenStruct.new(root: "."), command: command)
    assert_raises(RuntimeError) { github.pull_request(160) }
    command.verify
  end

  def test_invalid_worker_pr_result_is_retried_without_poisoning_the_task
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(argv: [], stdout: "head", stderr: "", exit_code: 0, timed_out: false)
    2.times { command.expect(:run, result) { |*args, **options| args.first == "git" } }
    outcome = Ghwatch::RoleRunner::Outcome.new(
      success: true, role: "worker", runner: "test", model: "test",
      data: {"status" => "waiting_for_review", "pr" => 160},
      error_kind: nil, error: nil, raw_output: ""
    )
    roles = Minitest::Mock.new
    roles.expect(:run, outcome) { |role, **options| role == "worker" }
    worker = Ghwatch::Actions::Worker.new(
      worktrees: nil, command: command,
      **action_options.merge(roles: roles, context_builder: Ghwatch::ContextBuilder.new(config: @config))
    )
    engine = Ghwatch::TaskEngine.new(
      state: @state, github: @github, config: @config, human_channel: @human_channel,
      worker_action: worker, reviewer_action: @reviewer, finalizer_action: @finalizer,
      log: Ghwatch::Log.new(StringIO.new)
    )
    engine.run_due
    assert_nil @task.pr_number
    assert_equal "implementing", @task.state
    assert @task.retry_at
    assert_match(/not a pull request/, @task.last_error)
    assert_empty @reviewer.calls
    assert_empty @github.comments
    command.verify
    roles.verify
  end

  def test_worker_retries_without_a_pr_a_few_times_then_asks
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    %w[done waiting_for_review].each do |status|
      worker.send(:apply_result, @task, OpenStruct.new(data: {"status" => status}))
      assert_equal "continuing", @task.state
      assert @task.retry_at
      assert_nil @task.pr_number
    end
    worker.send(:apply_result, @task, OpenStruct.new(data: {"status" => "waiting_for_human_test"}))
    assert_equal "waiting_for_human_input", @task.state
    assert_equal "continuing", @task.metadata["resume_state"]
    kind, number, body = @github.comments.last
    assert_equal [:issue, @task.issue_number], [kind, number]
    assert_match(/no PR/, body)
  end

  def test_work_that_needs_no_change_goes_to_a_person_with_what_the_worker_found
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    worker.send(:apply_result, @task, OpenStruct.new(data: {"status" => "done", "summary" => "Sharing it would add three switches; not worth it."},
      signature: "worker"))
    assert_equal "waiting_for_human_input", @task.state
    assert_nil @task.retry_at
    assert_nil @task.pr_number
    kind, number, body = @github.comments.last
    assert_equal [:issue, @task.issue_number], [kind, number]
    assert_includes body, "Sharing it would add three switches"
  end

  def test_worker_human_test_proposal_is_persisted_and_reviewed_before_notifying_a_person
    create_pr
    preparation = {
      "commit" => "tested-sha", "verified" => ["automated checks passed"],
      "remaining" => ["native OS behavior"], "test_subject" => "build URL and startup instructions",
      "steps" => ["Enable the feature and check the expected result"]
    }
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    outcome = OpenStruct.new(data: {
      "status" => "waiting_for_human_test", "pr" => 164,
      "question" => "Please test native OS behavior", "test_preparation" => preparation
    })
    worker.send(:apply_result, @task, outcome)
    assert_equal "waiting_for_review", @task.state
    assert_equal 164, @task.pr_number
    assert @task.retry_due?
    assert_nil @task.human_marker
    assert_empty @github.comments

    restored = Ghwatch::Task.from_row(@task.to_row)
    assert_equal preparation, restored.metadata["test_preparation"]
    context = Ghwatch::ContextBuilder.new(config: @config).reviewer(
      task: restored, issue: @github.issue(160), pull_request: @github.pr
    )
    assert_includes context, "tested-sha"
    assert_includes context, "Please test native OS behavior"

    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    reviewer.send(:apply_result, restored, @github.pr, OpenStruct.new(
      data: {"status" => "changes_requested", "body" => "Prepare the required test build first"},
      signature: "reviewer"
    ))
    assert_equal "changes_requested", restored.state
    assert restored.uses_worker_slot?
    assert_nil restored.human_marker
    assert_equal [[:pr, 164, "Prepare the required test build first"]], @github.comments
  end

  def create_draft
    create_pr
    @github.pr.merge!("isDraft" => true, "headRefOid" => "abc", "author" => {"login" => "koshian"},
      "headRepository" => {"nameWithOwner" => "koshian/demo"})
  end

  def test_worker_created_draft_becomes_ready_after_handoff
    roles = Minitest::Mock.new
    outcome = Ghwatch::RoleRunner::Outcome.new(success: true, role: "worker", runner: "test", model: "test",
      data: {"status" => "waiting_for_review", "pr" => 164}, error_kind: nil, error: nil, raw_output: "")
    roles.expect(:run, outcome) do |role, **options|
      create_draft
      role == "worker"
    end
    command = OpenStruct.new
    def command.run(*) = OpenStruct.new(success?: true, stdout: "")
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: command,
      **action_options.merge(roles: roles, context_builder: Ghwatch::ContextBuilder.new(config: @config)))
    worker.run(@task)
    assert_equal "waiting_for_review", @task.state
    assert_equal 164, @task.metadata["worker_pr"]
    assert_empty @github.comments.select { |kind, *| kind == :ready }
    @github.comments.clear
    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    reviewer.run(@task)
    assert_equal [[:ready, 164, "abc"]], @github.comments
    assert @task.retry_due?
    reviewer.run(@task)
    assert_equal 1, @github.comments.length, "do not repeat while GitHub still shows a draft"
    refute @task.retry_due?
  end

  def test_unpushed_changes_prevent_draft_handoff
    create_draft
    @task.metadata["worker_pr"] = 164
    worktrees = Object.new
    def worktrees.handoff_problem(*) = {path: "w", changed: [], unpushed: ["abc"]}
    worker = Ghwatch::Actions::Worker.new(worktrees: worktrees, command: nil, **action_options)
    worker.send(:apply_result, @task, OpenStruct.new(data: {"status" => "waiting_for_review", "pr" => 164}))
    assert_equal "continuing", @task.state
    refute @task.metadata.key?("draft_handoff")
    assert_empty @github.comments
  end

  def test_drafts_are_left_alone_without_a_matching_handoff
    create_draft
    @task.pr_number = 164
    @task.state = "waiting_for_review"
    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    reviewer.run(@task)
    handoff = @github.pr.slice("number", "headRefOid")
    @task.metadata["draft_handoff"] = handoff.merge("headRefOid" => "old")
    reviewer.run(@task)
    @task.metadata["draft_handoff"] = handoff
    @task.metadata["external_pr"] = true
    reviewer.run(@task)
    @task.metadata.delete("external_pr")
    @task.metadata["draft_handoff"] = handoff
    @github.pr["author"]["login"] = "someone-else"
    reviewer.run(@task)
    @task.state = "ready_to_merge"
    reviewer.attempt_merge(@task)
    assert_equal "waiting_for_review", @task.state
    assert_empty @github.comments
  end

  def test_old_draft_merge_refusal_recovers_only_for_the_reviewed_head
    create_draft
    @task.pr_number = 164
    @task.state = "waiting_for_human_input"
    @task.last_error = "merge refused: Pull Request is still a draft (mergePullRequest)"
    @task.human_marker = "old-marker"
    @task.metadata.merge!("resume_state" => "waiting_for_review", "reviewed_heads" => {"pr" => 164, "reviewer" => "abc"})
    @github.pr["comments"] = [{"id" => 3, "user" => {"login" => "koshian"}, "body" => "<!-- ghwatch:worker-summary:x -->"}]
    @github.pr["headRefOid"] = "changed"
    @engine.reconcile_all
    assert @task.waiting_for_human?
    @task.metadata["observed"] = {"head" => "abc"}
    @github.pr["headRefOid"] = "abc"
    @engine.reconcile_all
    assert_equal "waiting_for_review", @task.state
    assert_nil @task.human_marker
    assert_nil @task.last_error
    Ghwatch::Actions::Reviewer.new(**action_options).run(@task)
    assert_equal [[:ready, 164, "abc"]], @github.comments
  end

  def test_worker_validates_branch_before_storing_pr_identity
    create_pr
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    outcome = OpenStruct.new(data: {"status" => "waiting_for_review", "pr" => "164"})
    @github.pr["headRefName"] = "unrelated"
    assert_raises(RuntimeError) { worker.send(:apply_result, @task, outcome) }
    assert_nil @task.pr_number
    @github.pr["headRefName"] = @task.branch
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **action_options)
    worker.send(:apply_result, @task, outcome)
    assert_equal 164, @task.pr_number
    assert_equal "waiting_for_review", @task.state
  end

  def test_finalizer_does_not_run_for_a_missing_or_unmerged_pr
    finalizer = Ghwatch::Actions::Finalizer.new(worktrees: nil, **action_options)
    finalizer.run(@task)
    assert_equal "continuing", @task.state
    create_pr
    @task.pr_number = 164
    finalizer.run(@task)
    assert_equal "waiting_for_review", @task.state
    assert_empty @github.comments
  end

  def test_a_merge_that_did_not_resolve_the_issue_is_reported_and_ends_the_task_for_new_work
    @github.pr = {"number" => 423, "headRefName" => @task.branch, "state" => "MERGED", "mergedAt" => "2026-10-16T08:00:00Z"}
    @task.pr_number = 423
    @task.state = "finalizing"
    roles = Object.new
    roles.define_singleton_method(:run) do |role, **options|
      Ghwatch::RoleRunner::Outcome.new(success: true, role: "finalizer", runner: "test", model: "test",
        data: {"status" => "not_resolved", "comment" => "Fast right-to-left drags still lose the first characters; work continues.",
               "reason" => "reporter still sees it"},
        error_kind: nil, error: nil, raw_output: "")
    end
    context_builder = Ghwatch::ContextBuilder.new(config: @config)
    Ghwatch::Actions::Finalizer.new(worktrees: nil, **action_options.merge(roles: roles, context_builder: context_builder)).run(@task)
    assert_equal [[:issue, 160, "Fast right-to-left drags still lose the first characters; work continues."]], @github.comments
    assert_equal "done", @task.state, "triage judges the issue again and starts new work"
  end

  def test_review_test_request_mentions_reporter_on_the_issue_and_detects_issue_reply
    create_pr
    @task.pr_number = 164
    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    missing = OpenStruct.new(data: {"status" => "waiting_for_human_test", "body" => "## Good\nReview"}, signature: "reviewer")
    assert_raises(RuntimeError) { reviewer.send(:apply_result, @task, @github.pr, missing) }
    assert_empty @github.comments

    outcome = OpenStruct.new(data: {"status" => "waiting_for_human_test", "body" => "## Good\nReview",
                                    "reporter_message" => "The cursor is now light on dark input fields. Please try this build."}, signature: "reviewer")
    reviewer.send(:apply_result, @task, @github.pr, outcome)
    assert_equal [[:pr, 164, "## Good\nReview"],
      [:issue, 160, "@reporter\n\nThe cursor is now light on dark input fields. Please try this build."]], @github.comments
    assert_equal "waiting_for_human_test", @task.state
    restored = Ghwatch::Task.from_row(@task.to_row)
    assert @human_channel.reply_received?(restored)
    assert_equal [160], @github.lookups
  end

  def test_pr_only_test_request_uses_pr_and_existing_mention_is_not_duplicated
    task = Ghwatch::Task.for_pr(164)
    outcome = OpenStruct.new(signature: "reviewer")
    @human_channel.wait(task: task, body: "Test this PR", outcome: outcome,
      kind: "human-test", target: :pull_request)
    assert_equal [[:pr, 164, "@koshian\n\nTest this PR"]], @github.comments
    @human_channel.wait(task: @task, body: "@reporter please test", outcome: outcome,
      kind: "human-test")
    assert_equal [:issue, 160, "@reporter please test"], @github.comments.last
  end

  def test_deleted_reporter_does_not_prevent_issue_test_request
    def @github.issue(number) = {"number" => number, "state" => "OPEN", "author" => nil}
    outcome = OpenStruct.new(signature: "reviewer")
    @human_channel.wait(task: @task, body: "Test build: https://example.com/build", outcome: outcome,
      kind: "human-test", target: :pull_request)
    assert_equal [[:issue, 160, "Test build: https://example.com/build"]], @github.comments
    assert_equal 160, @task.metadata["human_conversation_number"]
  end

  def test_existing_issue_waits_still_detect_replies_on_the_issue
    @task.human_marker = "old-marker"
    assert @human_channel.reply_received?(@task)
    assert_equal [160], @github.lookups
  end

  def test_non_blocking_review_comments_schedule_another_review
    create_pr
    @task.pr_number = 164
    reviewer = Ghwatch::Actions::Reviewer.new(**action_options)
    @task.state = "waiting_for_review"
    reviewer.send(:apply_result, @task, @github.pr, OpenStruct.new(
      data: {"status" => "comment", "body" => "Wait for CI completion"}, signature: "reviewer"
    ))
    assert_equal "waiting_for_review", @task.state
    assert @task.retry_at
    refute @task.retry_due?
  end

  def test_existing_review_wait_without_retry_is_recovered
    create_pr
    @task.pr_number = 164
    @task.state = "waiting_for_review"
    @task.last_review_signature = "review"
    @task.last_pr_signature = "pr"
    @engine.reconcile_all
    assert @task.retry_at
    refute @task.retry_due?
    @engine.run_due
    assert_empty @reviewer.calls
  end

  def test_ci_completion_wakes_pending_review_without_invalidating_accepted_review
    github = Ghwatch::Github.new(project: nil, command: nil)
    before = {"state" => "OPEN", "headRefOid" => "same", "statusCheckRollup" => [
      {"status" => "IN_PROGRESS", "conclusion" => ""}
    ]}
    after = before.merge("statusCheckRollup" => [{"status" => "COMPLETED", "conclusion" => "SUCCESS"}])
    @task.last_review_signature = github.review_signature(before)
    @task.last_pr_signature = github.pr_signature(before)
    snapshot = Ghwatch::TaskSnapshot.new(
      issue: nil, pull_request: after, issue_signature: nil,
      pull_request_signature: github.pr_signature(after), review_signature: github.review_signature(after)
    )
    observer = Ghwatch::Observer.new(github: github, config: OpenStruct.new(reviewer_requires_green_checks?: true))
    @task.state = "waiting_for_review"
    assert observer.events(@task, snapshot).key?("activity")

    @task.state = "ready_to_merge"
    refute observer.events(@task, snapshot).key?("activity")
  end
end
