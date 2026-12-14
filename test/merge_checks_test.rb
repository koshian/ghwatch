# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

class MergeChecksTest < Minitest::Test
  class Github < Ghwatch::Github
    attr_accessor :pr
    attr_reader :reruns, :comments

    def initialize(pr)
      super(project: nil, command: nil)
      @pr = pr
      @reruns = []
      @comments = []
    end

    def issue(number) = {"number" => number, "state" => "OPEN"}

    def issue_signature(issue) = "issue"

    def pull_request(number) = @pr

    def pr_signature(pr) = "pr"

    def review_signature(pr) = "review"

    def rerun_failed_checks(pr) = @reruns << pr["headRefOid"]

    def rerun_stalled_checks(pr) = @reruns << "stalled #{pr["headRefOid"]}"

    attr_accessor :runs, :own

    def dispatches = @dispatches ||= []

    attr_accessor :no_dispatch

    def dispatch_workflow(workflow, ref:)
      raise "HTTP 422: Workflow does not have 'workflow_dispatch' trigger" if no_dispatch

      dispatches << [workflow, ref]
    end

    def updates = @updates ||= []

    def update_pull_request_branch(number, expected_head:) = updates << expected_head

    def workflow_jobs(id)
      [{"name" => "macOS ARM64", "conclusion" => "success", "html_url" => "https://example.com/mac"},
        {"name" => "Windows ARM64", "conclusion" => "failure"}]
    end

    def rerun_final_checks(id) = @reruns << id

    def dispatched_runs(workflow, head_sha:) = (@runs || {}).fetch(head_sha, [])

    def own_branch?(pr) = @own != false

    def mergeable?(pr) = false

    def merge_pull_request(number, method:) = raise("must not merge")

    def post_pr_comment(number, body, kind:, model_signature: nil) = @comments << [number, kind]

    def labels = @labels ||= []

    def add_issue_label(number, label, **) = labels << [number, label]

    private

    # macOS jobs here were never taken by a runner.
    def never_ran?(check) = check["name"] == "macOS"
  end

  class HumanChannel
    attr_reader :asked

    def initialize = @asked = []

    def wait(task:, body:, outcome:, kind:, target:)
      @asked << body
      task.human_marker = "marker"
    end
  end

  def checks(linux)
    [{"name" => "Linux x86_64", "status" => "COMPLETED", "conclusion" => linux,
      "detailsUrl" => "https://github.com/o/r/actions/runs/39/job/11"},
      {"name" => "Windows", "status" => "COMPLETED", "conclusion" => "SUCCESS"}]
  end

  def setup
    @github = Github.new({"number" => 5, "state" => "OPEN", "mergeable" => "MERGEABLE", "headRefOid" => "h1",
                          "statusCheckRollup" => checks("FAILURE")})
    @human = HumanChannel.new
    @task = Ghwatch::Task.for_issue(4, branch: "b", worktree: nil)
    @task.pr_number = 5
    @task.state = "ready_to_merge"
    @task.last_review_signature = "review"
    config = OpenStruct.new(auto_merge?: true, reviewer_requires_green_checks?: true, merge_method: "merge", retry_after: 600,
      checks_poll_interval: 60)
    @reviewer = Ghwatch::Actions::Reviewer.new(project: nil, config: config, state: Struct.new(:x) { def save_task(task) = task }.new,
      github: @github, roles: nil, context_builder: nil, human_channel: @human, log: Ghwatch::Log.new(StringIO.new))
  end

  def test_a_no_merge_pr_is_never_merged_and_says_so_once_per_head
    @github.pr["labels"] = [{"name" => "ghwatch:no-merge"}]
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    @reviewer.attempt_merge(@task)
    assert_equal "ready_to_merge", @task.state
    assert_equal [[5, "no-merge"]], @github.comments
    assert_in_delta Time.now.to_i + 600, @task.retry_at, 2, "it waits for a person to close it"
    @reviewer.attempt_merge(@task)
    assert_equal [[5, "no-merge"]], @github.comments, "said once for this head"
    @github.pr["headRefOid"] = "h2"
    @reviewer.attempt_merge(@task)
    assert_equal 2, @github.comments.size
  end

  def test_a_result_saying_the_pr_is_not_to_be_merged_labels_it
    @reviewer.send(:mark_no_merge, @task, {"no_merge" => true})
    @reviewer.send(:mark_no_merge, @task, {"no_merge" => false})
    @reviewer.send(:mark_no_merge, @task, {})
    assert_equal [[5, "ghwatch:no-merge"]], @github.labels
    assert_includes Ghwatch::Result.contract_for("worker"), "Set no_merge to true when the issue or a maintainer says"
    assert_includes Ghwatch::Result.contract_for("reviewer"), "do not ask for specification or documentation updates"
  end

  def test_an_approved_pr_with_failed_checks_reruns_them_once_then_asks
    @reviewer.attempt_merge(@task)
    assert_equal ["h1"], @github.reruns
    assert_equal "ready_to_merge", @task.state
    assert_in_delta Time.now.to_i + 60, @task.retry_at, 2, "checks are looked at again after checks_poll_interval"

    @github.pr["statusCheckRollup"].first["status"] = "IN_PROGRESS"
    @reviewer.attempt_merge(@task)
    assert_equal ["h1"], @github.reruns, "running checks are waited for"
    assert_empty @human.asked

    @github.pr["statusCheckRollup"] = checks("FAILURE")
    @reviewer.attempt_merge(@task)
    assert_equal ["h1"], @github.reruns
    assert_equal "waiting_for_human_input", @task.state
    assert_equal "waiting_for_review", @task.metadata["resume_state"]
    assert_includes @human.asked.first, "Linux x86_64"
  end

  def test_a_new_head_gets_its_own_rerun
    @reviewer.attempt_merge(@task)
    @github.pr["headRefOid"] = "h2"
    @reviewer.attempt_merge(@task)
    assert_equal %w[h1 h2], @github.reruns
    assert_empty @human.asked
  end

  def macos(conclusion, status: "COMPLETED")
    {"name" => "macOS", "status" => status, "conclusion" => conclusion, "detailsUrl" => "https://github.com/o/r/actions/runs/40/job/12"}
  end

  def test_jobs_no_runner_took_are_run_again_with_longer_waits_and_not_reworked
    @github.pr["statusCheckRollup"] = checks("SUCCESS") + [macos("CANCELLED")]
    assert_empty @github.failed_checks(@github.pr), "nothing in the PR failed"
    assert_equal ["macOS"], @github.stalled_checks(@github.pr)

    @reviewer.attempt_merge(@task)
    assert_equal ["stalled h1"], @github.reruns, "the first is run again at once"
    @reviewer.attempt_merge(@task)
    assert_equal ["stalled h1"], @github.reruns, "then after 15 minutes"
    @task.metadata["stalled_reruns"]["at"] -= 900
    @reviewer.attempt_merge(@task)
    assert_equal 2, @github.reruns.size
    @task.metadata["stalled_reruns"]["at"] -= 1800
    @reviewer.attempt_merge(@task)
    assert_equal 3, @github.reruns.size
    assert_equal "ready_to_merge", @task.state
    assert_empty @human.asked

    @task.metadata["stalled_reruns"] = {"head" => "h1", "count" => 5, "at" => 0}
    @reviewer.attempt_merge(@task)
    assert_equal "waiting_for_human_input", @task.state
    assert_includes @human.asked.first, "found no runner for macOS"
  end

  def diagnostic_worker
    @task.state = "implementing"
    @github.pr.merge!("headRefName" => @task.branch, "headRepository" => {"nameWithOwner" => "o/r"})
    @config = @reviewer.instance_variable_get(:@config)
    @config.final_checks_workflow = "ci.yml"
    Ghwatch::Actions::Worker.new(project: nil, config: @config, state: @reviewer.instance_variable_get(:@state),
      github: @github, roles: nil, context_builder: nil, human_channel: @human, worktrees: nil, command: nil)
  end

  def test_worker_resumes_from_failed_diagnostic_ci_without_asking_a_person
    worker = diagnostic_worker
    outcome = OpenStruct.new(data: {"status" => "needs_ci", "pr" => 5})
    worker.send(:apply_result, @task, outcome)
    assert_equal [["ci.yml", "b"]], @github.dispatches
    worker.run(@task)
    assert_equal "implementing", @task.state
    assert_in_delta Time.now.to_i + 60, @task.retry_at, 2
    run = {"id" => 20, "run_attempt" => 1, "status" => "in_progress"}
    @github.runs = {"h1" => [run]}
    worker.run(@task)
    run["status"] = "completed"
    run["conclusion"] = "failure"
    refute worker.send(:waiting_for_ci?, @task, @github.pr)
    refute @task.metadata.key?("diagnostic_ci")
    context = Ghwatch::ContextBuilder.new(config: @config).worker(task: @task, issue: @github.issue(4), pull_request: @github.pr)
    assert_includes context, "Windows ARM64"
    assert_includes context, "Inspect the logs"
    worker.send(:apply_result, @task, outcome)
    assert_equal 1, @github.dispatches.length
    assert_empty @human.asked
  end

  def test_diagnostic_ci_reuses_runs_and_stops_waiting_on_push
    worker = diagnostic_worker
    @github.runs = {"h1" => [{"id" => 21, "run_attempt" => 1, "status" => "queued"}]}
    worker.send(:request_ci, @task, {"pr" => 5})
    assert_empty @github.dispatches
    @github.pr["headRefOid"] = "h2"
    refute worker.send(:waiting_for_ci?, @task, @github.pr)
    @github.own = false
    worker.send(:request_ci, @task, {"pr" => 5})
    assert_empty @github.dispatches
    assert_raises(RuntimeError) { worker.send(:request_ci, @task, {"pr" => 6}) }
  end

  def test_a_worker_question_about_running_a_test_resumes_implementation
    diagnostic_worker
    @task.state = "waiting_for_human_input"
    @task.human_marker = "<!-- ghwatch:human-question:x -->"
    @task.metadata["resume_state"] = "implementing"
    question = {"id" => 1, "body" => "Windows で次を実行し、結果を共有してください。 `cargo test --locked` #{@task.human_marker}"}
    issue = @github.issue(4).merge("comments" => [question])
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    snapshot = OpenStruct.new(issue: issue, pull_request: @github.pr)
    observer = Ghwatch::Observer.new(github: @github, config: @config)
    events = observer.events(@task, snapshot)
    issue["comments"] << {"id" => 2, "body" => "Done", "user" => {"login" => "person"}}
    assert observer.events(@task, snapshot).key?("reply")
    refute observer.events(@task, snapshot).key?("diagnostic_request")
    @reviewer.send(:machine).react(@task, events)
    assert_equal "implementing", @task.state
    assert_nil @task.human_marker
  end

  def test_questions_cannot_bypass_automation_checks
    data = {"status" => "waiting_for_human_input", "question" => "Please run cargo test"}
    assert_raises(Ghwatch::Result::ProtocolError) { Ghwatch::Result.validate_human_input(data) }
    data["input_kind"] = "access"
    data["automation_limit"] = "Forbidden by GitHub"
    assert_raises(Ghwatch::Result::ProtocolError) { Ghwatch::Result.validate_human_input(data) }
    Ghwatch::Result.validate_human_input(data.merge("question" => "Can you grant access to Actions?"))
  end

  def failed_workflow
    @reviewer.instance_variable_get(:@config).final_checks_workflow = "ci.yml"
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    run = {"id" => 42, "run_attempt" => 1, "status" => "completed", "conclusion" => "failure"}
    @github.runs = {"h1" => [run.merge("id" => 41, "conclusion" => "success"), run]}
    @reviewer.attempt_merge(@task)
    assert_equal "waiting_for_review", @task.state
    run
  end

  def test_a_waiver_requires_evidence_and_expires_on_rerun
    run = failed_workflow
    outcome = OpenStruct.new(data: {"status" => "merge", "body" => "Reviewed"}, signature: "reviewer")
    @reviewer.send(:apply_result, @task, @github.pr, outcome)
    assert_equal "waiting_for_review", @task.state
    outcome.data["final_checks_exception"] = "Windows also fails on master"
    @reviewer.send(:apply_result, @task, @github.pr, outcome)
    assert_equal "ready_to_merge", @task.state
    assert_nil @reviewer.send(:final_checks, @task, @github.pr)
    builder = Ghwatch::ContextBuilder.new(config: OpenStruct.new)
    context = builder.finalizer(task: @task, issue: @github.issue(4), pull_request: @github.pr)
    assert_includes context, "Windows also fails on master"
    assert_includes context, "https://example.com/mac"
    run["run_attempt"] = 2
    @reviewer.attempt_merge(@task)
    assert_equal "waiting_for_review", @task.state
    refute @task.metadata["final_checks"].key?("exception")
  end

  def test_dispatched_failure_in_pr_rollup_still_goes_to_review
    failed_workflow
    @task.state = "ready_to_merge"
    @task.last_review_signature = "review"
    failed = checks("FAILURE").first.merge("detailsUrl" => "https://github.com/o/r/actions/runs/42/job/77")
    @github.pr["statusCheckRollup"] << failed
    @reviewer.attempt_merge(@task)
    assert_equal "waiting_for_review", @task.state
    assert_empty @github.reruns
    assert_equal 3, @github.pr["statusCheckRollup"].size
  end

  def test_transient_failure_reruns_only_the_selected_run
    failed_workflow
    outcome = OpenStruct.new(data: {"status" => "rerun_final_checks"})
    @reviewer.send(:apply_result, @task, @github.pr, outcome)
    assert_equal [42], @github.reruns
    assert_equal "ready_to_merge", @task.state
    @reviewer.attempt_merge(@task)
    assert_equal "ready_to_merge", @task.state
  end

  def test_old_finalizer_wait_is_reassessed_without_reposting
    config = @reviewer.instance_variable_get(:@config)
    config.final_checks_workflow = "ci.yml"
    @github.pr.merge!("state" => "MERGED", "mergedAt" => "now")
    @task.state = "waiting_for_human_test"
    @task.human_marker = "old"
    @task.metadata.merge!("resume_state" => "finalizing", "final_checks" => {"at" => 1, "head" => "h1"})
    snapshot = Ghwatch::TaskSnapshot.capture(task: @task, github: @github)
    observer = Ghwatch::Observer.new(github: @github, config: config)
    @reviewer.send(:machine).react(@task, observer.events(@task, snapshot))
    assert_equal "finalizing", @task.state
    action = Ghwatch::Actions::Finalizer.new(project: nil, config: config, state: nil, github: @github,
      worktrees: nil, roles: nil, context_builder: nil, human_channel: @human)
    outcome = OpenStruct.new(data: {"status" => "waiting_for_human_test", "comment" => "Please retry"})
    action.send(:apply_result, @task, snapshot, outcome)
    assert_empty @human.asked
    assert_equal "old", @task.human_marker
    refute observer.events(@task, snapshot).key?("final_evidence")
  end

  def test_manual_requests_require_a_task_automation_limit_and_results
    data = {"status" => "waiting_for_human_test", "human_task" => "Check contrast", "automation_limit" => "Needs actual display", "verified" => "CI passed"}
    %w[reviewer deep_reviewer finalizer].each do |role|
      Ghwatch::Result.validate_human_test(role, data)
      %w[human_task automation_limit verified].each do |field|
        assert_raises(Ghwatch::Result::ProtocolError) { Ghwatch::Result.validate_human_test(role, data.merge(field => " ")) }
      end
    end
  end

  def test_the_final_checks_start_once_on_the_approved_head_and_are_waited_for
    @reviewer.instance_variable_get(:@config).final_checks_workflow = "ci.yml"
    @github.pr["headRefName"] = "ghwatch/issue-4"
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    @reviewer.attempt_merge(@task)
    assert_equal [["ci.yml", "ghwatch/issue-4"]], @github.dispatches
    assert_equal "ready_to_merge", @task.state

    @reviewer.attempt_merge(@task)
    assert_equal 1, @github.dispatches.size, "not started again while GitHub has not listed the run"

    @github.runs = {"h1" => [{"id" => 42, "run_attempt" => 1, "status" => "in_progress"}]}
    @reviewer.attempt_merge(@task)
    assert_equal 1, @github.dispatches.size
    assert_equal "ready_to_merge", @task.state

    @github.runs = {"h1" => [{"id" => 42, "run_attempt" => 1, "status" => "completed", "conclusion" => "success"}]}
    assert_nil @reviewer.send(:final_checks, @task, @github.pr), "done: the head's checks decide"

    @github.pr["headRefOid"] = "h2"
    @reviewer.send(:final_checks, @task, @github.pr)
    assert_equal 2, @github.dispatches.size, "a new head gets its own"
  end

  def test_a_branch_without_the_trigger_is_updated_from_its_base_once_then_a_person_is_asked
    @reviewer.instance_variable_get(:@config).final_checks_workflow = "ci.yml"
    @github.no_dispatch = true
    @github.pr["headRefName"] = "ghwatch/issue-4"
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    @reviewer.attempt_merge(@task)
    assert_equal ["h1"], @github.updates
    assert_equal "ready_to_merge", @task.state

    @reviewer.attempt_merge(@task)
    assert_equal "ready_to_merge", @task.state, "GitHub is given time to update it"
    @task.metadata["final_checks_update"]["at"] -= 600
    @reviewer.attempt_merge(@task)
    assert_equal ["h1"], @github.updates, "not updated twice for one head"
    assert_equal "waiting_for_human_input", @task.state
    assert_includes @human.asked.first, "no `workflow_dispatch` trigger"
  end

  def test_final_checks_are_not_started_while_the_prs_own_checks_fail_or_run
    @reviewer.instance_variable_get(:@config).final_checks_workflow = "ci.yml"
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    @github.pr["statusCheckRollup"].first["status"] = "IN_PROGRESS"
    @reviewer.attempt_merge(@task)
    assert_empty @github.dispatches
  end

  def test_final_checks_cannot_start_on_a_fork_and_say_so_once
    @reviewer.instance_variable_get(:@config).final_checks_workflow = "ci.yml"
    @github.own = false
    @github.pr["statusCheckRollup"] = checks("SUCCESS")
    2.times { @reviewer.attempt_merge(@task) }
    assert_empty @github.dispatches
    assert_equal [[5, "final-checks"]], @github.comments
  end

  def test_github_tells_a_job_no_runner_took_by_its_missing_steps_and_runner
    command = Object.new
    calls = []
    command.define_singleton_method(:run) do |*args, **options|
      calls << args
      stdout = case args
      in [_, "repo", "view", *] then '{"nameWithOwner":"o/r"}'
      in [_, "api", "repos/o/r/actions/jobs/12"] then '{"steps":[],"runner_name":null}'
      in [_, "api", "repos/o/r/actions/jobs/13"] then '{"steps":[{"name":"Build"}],"runner_name":"GitHub Actions 7"}'
      end
      Ghwatch::Command::Result.new(argv: args, stdout: stdout, stderr: "", exit_code: 0, timed_out: false)
    end
    github = Ghwatch::Github.new(project: OpenStruct.new(root: "."), command: command)
    ran = macos("CANCELLED").merge("name" => "Windows", "detailsUrl" => "https://github.com/o/r/actions/runs/40/job/13")
    pr = {"statusCheckRollup" => [macos("CANCELLED"), ran]}
    assert_equal ["macOS"], github.stalled_checks(pr)
    assert_equal ["Windows"], github.failed_checks(pr), "a job cancelled while running is a failure"
    assert_equal 1, calls.count { |args| args.last == "repos/o/r/actions/jobs/12" }, "each job is asked once"
  end

  def test_github_reruns_the_failed_jobs_of_each_failed_run_once
    command = Object.new
    calls = []
    command.define_singleton_method(:run) do |*args, **options|
      calls << args
      Ghwatch::Command::Result.new(argv: args, stdout: "", stderr: "", exit_code: 0, timed_out: false)
    end
    github = Ghwatch::Github.new(project: OpenStruct.new(root: "."), command: command)
    pr = {"statusCheckRollup" => checks("FAILURE") + checks("CANCELLED")}
    github.rerun_failed_checks(pr)
    assert_equal [%w[gh run rerun 39 --failed]], calls
  end
end
