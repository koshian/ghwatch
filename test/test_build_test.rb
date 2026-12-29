# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# A reviewer that needs a person to run a test build starts it and hands
# ghwatch the request; ghwatch waits for the build and posts the request
# with links to it, or sends the PR back to the reviewer if it fails.
class TestBuildTest < Minitest::Test
  class Github < Ghwatch::Github
    attr_reader :comments
    attr_accessor :runs, :history, :artifacts

    def initialize
      super(project: nil, command: nil)
      @comments = []
      @runs = {}
      @history = []
      @artifacts = {}
    end

    def repo_name = "o/r"

    def review_signature(pr) = "review"

    def post_pr_comment(number, body, kind:, model_signature: nil) = @comments << [:pr, body]

    def workflow_run(id) = @runs.fetch(Integer(id))

    def successful_workflow_runs(workflow_id, limit:) = @history

    def run_artifacts(id) = @artifacts.fetch(id, [])
  end

  class HumanChannel
    attr_reader :asked

    def initialize = @asked = []

    def wait(task:, body:, outcome:, kind:, target:)
      @asked << [target, body]
      task.human_marker = "marker"
    end
  end

  class State
    def initialize = @tasks = {}

    def save_task(task) = @tasks[task.id] = task

    def task(id) = @tasks[id]

    def tasks = @tasks.values
  end

  def setup
    @now = 1_000_000
    @github = Github.new
    @github.runs[42] = {"id" => 42, "workflow_id" => 7, "status" => "queued", "conclusion" => nil,
                        "html_url" => "https://github.com/o/r/actions/runs/42", "display_title" => "Test Build e8cf171 (linux-x86_64)"}
    @human = HumanChannel.new
    @state = State.new
    @test_builds = Ghwatch::TestBuilds.new(github: @github, clock: -> { @now })
    config = OpenStruct.new(retry_after: 60, human_language: "en")
    @reviewer = Ghwatch::Actions::Reviewer.new(project: nil, config: config, state: @state, github: @github, roles: nil,
      context_builder: nil, human_channel: @human, log: Ghwatch::Log.new(StringIO.new), test_builds: @test_builds)
    @watcher = Ghwatch::TestBuildWatcher.new(state: @state, reviewer: @reviewer, test_builds: @test_builds,
      locks: Ghwatch::TaskLocks.new, log: Ghwatch::Log.new(StringIO.new), clock: -> { @now })
    @task = Ghwatch::Task.for_issue(656, branch: "b", worktree: nil)
    @task.pr_number = 663
    @task.state = "waiting_for_review"
  end

  def review(runs = [42])
    data = {"status" => "waiting_for_human_test", "body" => "Please try SCRAM.", "reporter_message" => "Please try SCRAM on IRCnet.",
            "human_check" => "run", "test_build_runs" => runs}
    @reviewer.send(:apply_result, @task, {"headRefOid" => "h"}, OpenStruct.new(data: data, signature: "codex"))
    @state.save_task(@task)
  end

  def span(minutes) = {"created_at" => "2026-10-28T01:00:00Z", "updated_at" => format("2026-10-28T01:%02d:00Z", minutes)}

  def blocked_review(reason, kind: "access", role: "reviewer")
    data = {"status" => "waiting_for_human_input", "input_kind" => kind,
            "automation_limit" => reason, "body" => "Please restore access."}
    @reviewer.send(:apply_result, @task, {"headRefOid" => "h"}, OpenStruct.new(data: data, role: role, signature: "codex"))
  end

  def test_unreachable_actions_retries_twice_across_restarts_then_asks_on_the_pr
    %w[reviewer deep_reviewer].each do |role|
      blocked_review("GitHub API が No route to hostで失敗", role: role)
      @task = Ghwatch::Task.from_row(@task.to_row)
      assert_equal "waiting_for_review", @task.state
      assert_in_delta Time.now.to_i + 60, @task.retry_at, 2
      assert_equal "review", @task.last_review_signature
      refute @task.metadata.key?("reviewed_heads")
      assert_nil @task.human_marker
      assert_empty @human.asked
      assert_empty @github.comments
    end

    blocked_review("connect: no route to host")
    assert_equal "waiting_for_human_input", @task.state
    assert_nil @task.retry_at
    assert_equal [[:pull_request, "Please restore access."]], @human.asked
  end

  def test_recovery_hands_the_run_to_the_watcher_and_resets_the_retry_count
    2.times { blocked_review("connect: network is unreachable", kind: "environment_setup") }
    review
    assert_equal "waiting_for_test_build", @task.state
    assert_equal [42], @task.metadata.dig("test_build", "runs")
    refute @task.metadata.key?("route_retries")
    assert_empty @human.asked
  end

  def test_permission_errors_and_decisions_are_still_asked_immediately
    blocked_review("HTTP 403: not allowed to dispatch workflows")
    assert_equal "waiting_for_human_input", @task.state
    @task.transition_to("waiting_for_review")
    blocked_review("Should the app show No route to host?", kind: "decision")
    assert_equal 2, @human.asked.size
  end

  def test_the_request_waits_for_the_build_and_goes_out_with_its_links
    @github.history = [span(12), span(10), span(11)]
    review
    assert_equal "waiting_for_test_build", @task.state
    assert_empty @github.comments, "nothing is posted before the build is done"
    assert_empty @human.asked
    assert_equal @now + 11 * 60, @task.metadata.dig("test_build", "check_at"), "the usual time of the workflow"

    @now += 11 * 60
    @watcher.check_due
    assert_equal "waiting_for_test_build", @task.state
    assert_equal @now + Ghwatch::TestBuildWatcher::POLL, @state.task(@task.id).metadata.dig("test_build", "check_at")

    @now += Ghwatch::TestBuildWatcher::POLL
    @github.runs[42].merge!("status" => "completed", "conclusion" => "success")
    @github.artifacts[42] = [{"id" => 9, "name" => "cayenchat-test-e8cf171-linux-x86_64-isolated.deb"}]
    @watcher.check_due

    task = @state.task(@task.id)
    assert_equal "waiting_for_human_test", task.state
    assert_equal "checking_test_result", task.metadata["resume_state"]
    refute task.metadata.key?("test_build")
    target, body = @human.asked.last
    assert_equal :issue, target
    assert_includes body, "Please try SCRAM on IRCnet."
    assert_includes body, "- [Test Build e8cf171 (linux-x86_64)](https://github.com/o/r/actions/runs/42)\n" \
      "  - [cayenchat-test-e8cf171-linux-x86_64-isolated.deb](https://github.com/o/r/actions/runs/42/artifacts/9)"
    assert_includes @github.comments.last.last, "Please try SCRAM.\n\n**Test build**"
  end

  def test_a_reused_build_contributes_downloads_without_shortening_the_new_builds_wait
    @github.runs[41] = @github.runs[42].merge("id" => 41, "status" => "completed", "conclusion" => "success",
      "created_at" => Time.at(@now - 3600).utc.iso8601, "html_url" => "https://github.com/o/r/actions/runs/41")
    @github.artifacts[41] = [{"id" => 8, "name" => "CayenChat"}, {"id" => 7, "name" => "expired", "expired" => true}]
    @github.artifacts[42] = [{"id" => 9, "name" => "Cayenslate"}]
    review([41, 42, 41])
    @now += 5 * 60
    @watcher.check_due
    assert_equal "waiting_for_test_build", @task.state
    assert_empty @human.asked
    assert_empty @github.comments

    @github.runs[42].merge!("status" => "completed", "conclusion" => "success")
    @now += Ghwatch::TestBuildWatcher::POLL
    @watcher.check_due
    [@human.asked.last.last, @github.comments.last.last].each do |body|
      assert_equal 1, body.scan("[CayenChat](https://github.com/o/r/actions/runs/41/artifacts/8)").size
      assert_equal 1, body.scan("[Cayenslate](https://github.com/o/r/actions/runs/42/artifacts/9)").size
      refute_includes body, "expired"
    end
  end

  def test_each_outstanding_build_has_time_to_finish_from_its_own_start
    @github.runs[41] = @github.runs[42].merge("id" => 41, "status" => "in_progress",
      "created_at" => Time.at(@now - 20 * 60).utc.iso8601)
    @github.runs[42]["created_at"] = Time.at(@now).utc.iso8601
    plan = @test_builds.plan([41, 42])
    assert_equal @now + 5 * 60, plan["check_at"]
    assert_equal @now + 30 * 60, plan["deadline"]
  end

  def test_already_successful_builds_are_announced_on_the_next_poll
    @github.runs[42].merge!("status" => "completed", "conclusion" => "success")
    @github.artifacts[42] = [{"id" => 9, "name" => "Cayenslate"}]
    review
    @watcher.check_due
    assert_equal "waiting_for_human_test", @task.state
    assert_includes @human.asked.last.last, "[Cayenslate](https://github.com/o/r/actions/runs/42/artifacts/9)"
  end

  def test_the_wait_counts_from_when_the_build_started
    @github.history = [span(12), span(10), span(11)]
    @github.runs[42]["created_at"] = Time.at(@now - 8 * 60).utc.iso8601
    review
    assert_equal @now + 3 * 60, @task.metadata.dig("test_build", "check_at"), "the reviewer worked on for 8 minutes"
    assert_equal @now - 8 * 60 + 3 * 11 * 60, @task.metadata.dig("test_build", "deadline")

    @task = Ghwatch::Task.for_issue(657, branch: "c", worktree: nil)
    @task.pr_number = 664
    @task.state = "waiting_for_review"
    @github.runs[42]["created_at"] = Time.at(@now - 20 * 60).utc.iso8601
    review
    assert_equal @now, @task.metadata.dig("test_build", "check_at"), "a build past its usual time is looked at now"
  end

  def test_without_earlier_runs_the_first_look_is_after_five_minutes
    review
    assert_equal @now + 5 * 60, @task.metadata.dig("test_build", "check_at")
  end

  def test_a_failed_build_goes_back_to_the_reviewer_with_why
    review
    @now += 5 * 60
    @github.runs[42].merge!("status" => "completed", "conclusion" => "failure")
    @watcher.check_due

    task = @state.task(@task.id)
    assert_equal "waiting_for_review", task.state
    assert_nil task.last_review_signature
    assert_includes task.metadata["test_build_failure"], "https://github.com/o/r/actions/runs/42 (failure)"
    assert_empty @human.asked
    context = Ghwatch::ContextBuilder.new(config: OpenStruct.new).send(:test_build_failure, task)
    assert_includes context, "Read its logs"
  end

  def test_a_build_that_never_finishes_goes_back_to_the_reviewer
    review
    @now = @task.metadata.dig("test_build", "deadline") + 1
    @github.runs[42]["status"] = "in_progress"
    @watcher.check_due
    assert_equal "waiting_for_review", @state.task(@task.id).state
    assert_includes @state.task(@task.id).metadata["test_build_failure"], "did not finish in time"
  end

  def test_the_watcher_thread_stops_when_asked
    @watcher.start
    @watcher.stop
    refute @watcher.instance_variable_get(:@thread).alive?
  end
end
