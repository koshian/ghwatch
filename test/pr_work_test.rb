# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"
require "minitest/mock"

class PrWorkTest < Minitest::Test
  class Github < Ghwatch::Github
    attr_reader :prs

    def initialize(prs)
      super(project: nil, command: nil)
      @prs = prs.to_h { |pr| [pr.fetch("number"), pr] }
    end

    def pull_request(number) = prs.fetch(number)

    def pull_request_for_branch(branch, since: nil) = nil

    def issue(number) = {"number" => number, "state" => "OPEN"}
  end

  class State
    attr_reader :tasks

    def initialize(tasks) = @tasks = tasks

    def save_task(task) = task

    def task(id) = tasks.find { |task| task.id == id }

    def task_for_issue(number) = tasks.find { |task| task.issue_number == number && !task.done? }
  end

  class Action
    def initialize(&block) = @block = block

    def run(task) = @block.call(task)

    def attempt_merge(task) = @block.call(task)
  end

  # A reviewer that records which of its actions ran; a passed test result
  # leads to the merge step, as the real judge's does.
  class Reviewer
    attr_reader :calls

    def initialize(github)
      @github = github
      @calls = []
    end

    def run(task) = @calls << :review

    def check_test_result(task)
      @calls << :check_test_result
      task.last_review_signature = @github.review_signature(@github.pull_request(task.pr_number))
      task.transition_to("ready_to_merge", retry_at: Time.now.to_i)
    end

    def attempt_merge(task) = @calls << :merge
  end

  def pr(number, mergeable: "MERGEABLE")
    {"number" => number, "state" => "OPEN", "mergeable" => mergeable, "headRefOid" => "head-#{number}", "isDraft" => false}
  end

  def engine(tasks, github:, worker:, reviewer: nil, finalizer: nil, require_green: false)
    Ghwatch::TaskEngine.new(
      state: State.new(tasks), github: github, worker_action: worker,
      reviewer_action: reviewer, finalizer_action: finalizer,
      human_channel: OpenStruct.new(reply_received?: false),
      config: OpenStruct.new(retry_after: 60, reviewer_requires_green_checks?: require_green),
      log: Ghwatch::Log.new(ENV["DEBUG_LOG"] ? $stdout : StringIO.new)
    )
  end

  def answered_part
    task = Ghwatch::Task.for_issue(3, branch: "b", worktree: nil, state: "waiting_for_human_input")
    task.human_marker = "<!-- ghwatch:human-question:x -->"
    task.metadata["resume_state"] = "continuing"
    github = Github.new([])
    issue = {"number" => 3, "state" => "OPEN", "body" => "親 Issue: #1\n依存: #2\n<!-- ghwatch:split-part:x -->",
             "comments" => [{"id" => 1, "body" => task.human_marker}, {"id" => 2, "body" => "Use the same crate."}]}
    github.define_singleton_method(:issue) { |number| issue }
    [task, github, issue]
  end

  def test_reply_waits_for_the_current_sibling_dependency_and_survives_a_restart
    task, github, issue = answered_part
    state = "open"
    github.define_singleton_method(:reference) { |number| {"number" => number, "state" => state} }
    runner = engine([task], github: github, worker: nil)
    runner.reconcile_all
    assert_equal "waiting_for_split_dependencies", task.state
    assert_nil task.human_marker
    refute task.uses_worker_slot?
    refute runner.due?
    assert_equal 0, runner.run_due

    task = Ghwatch::Task.from_row(task.to_row)
    issue["comments"].clear
    runner = engine([task], github: github, worker: nil)
    runner.reconcile_all
    refute runner.due?
    state = "closed"
    runner.reconcile_all
    assert_equal "continuing", task.state
    assert runner.due?(lane: :worker)
    assert_equal "Use the same crate.", task.metadata.dig("human_answer", "replies", 0, "body")
    refute task.metadata.key?("resume_state")
  end

  def test_review_waits_for_all_findings_even_after_push_and_restart
    task = Ghwatch::Task.for_issue(3, branch: "b", worktree: nil, state: Ghwatch::Task::SPLIT_WAIT)
    task.pr_number = 5
    task.metadata.merge!("resume_state" => "waiting_for_review", "review_dependencies" => [6, 7],
      "observed" => {"head" => "previous"})
    github = Github.new([pr(5)])
    closed = [6]
    github.define_singleton_method(:reference) { |n| {"number" => n, "state" => closed.include?(n) ? "closed" : "open"} }
    runner = engine([task], github: github, worker: nil)
    runner.reconcile_all
    refute runner.due?
    refute task.uses_worker_slot?
    task = Ghwatch::Task.from_row(task.to_row)
    runner = engine([task], github: github, worker: nil)
    closed << 7
    runner.reconcile_all
    assert_equal "waiting_for_review", task.state
    refute task.metadata.key?("review_dependencies")
    assert runner.due?(lane: :review)
  end

  def test_ordinary_issue_waits_for_a_declared_dependency_on_reply
    task, github, issue = answered_part
    issue["body"] = "依存: #2"
    github.define_singleton_method(:reference) { |n| {"number" => n, "state" => "open"} }
    engine([task], github: github, worker: nil).reconcile_all
    assert_equal Ghwatch::Task::SPLIT_WAIT, task.state
  end

  def test_reply_checks_parent_work_and_does_not_wait_for_the_parts_own_children
    task, github, issue = answered_part
    issue["body"] = "Parent: #1\nDepends on: #1\n<!-- ghwatch:split-part:x -->"
    issue["comments"] << {"id" => 3, "body" => "- [ ] #4\n<!-- ghwatch:split-plan:y -->"}
    parent = Ghwatch::Task.for_issue(1, branch: "a", worktree: nil, state: "done")
    parent.pr_number = 40
    pr_state = "closed"
    github.define_singleton_method(:reference) { |number| {"number" => number, "state" => (number == 40) ? pr_state : "open"} }
    runner = engine([task, parent], github: github, worker: nil)
    runner.reconcile_all
    refute runner.due?
    pr_state = "merged"
    runner.reconcile_all
    assert_equal "continuing", task.state
  end

  def test_unreadable_dependency_waits_until_removed_from_the_issue
    task, github, issue = answered_part
    def github.reference(number) = raise("HTTP 503")
    runner = engine([task], github: github, worker: nil)
    runner.reconcile_all
    assert_equal "waiting_for_split_dependencies", task.state
    issue["body"] = "Parent: #1\n<!-- ghwatch:split-part:x -->"
    runner.reconcile_all
    assert_equal "continuing", task.state
  end

  def test_a_push_does_not_bypass_a_split_wait_but_closing_the_issue_still_ends_it
    task, github, issue = answered_part
    task.pr_number = 10
    github.prs[10] = pr(10)
    def github.reference(number) = {"number" => number, "state" => "open"}
    runner = engine([task], github: github, worker: nil)
    runner.reconcile_all
    github.prs[10]["headRefOid"] = "new"
    runner.reconcile_all
    assert_equal "waiting_for_split_dependencies", task.state
    refute runner.due?
    issue["state"] = "CLOSED"
    def github.close_pull_request(number, comment:) = nil
    runner.reconcile_all
    assert_equal "done", task.state
  end

  def test_an_existing_failure_does_not_repeat_an_escalated_review_or_hide_the_reply
    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil, state: "waiting_for_review")
    task.pr_number = 9
    task.retry_at = 0
    task.metadata["rework_rounds"] = 2
    task.metadata["rework_history"] = [{"theme" => "A"}, {"theme" => "A", "repeats_theme" => true}]
    failure = {"name" => "Dependency advisories", "conclusion" => "FAILURE"}
    github = Github.new([pr(9).merge("statusCheckRollup" => [failure], "comments" => [])])
    marker = "<!-- ghwatch:human-question:q -->"
    channel = Object.new
    channel.define_singleton_method(:wait) do |task:, body:, **|
      task.human_marker = marker
      github.prs[9]["comments"] << {"id" => 1, "body" => body + marker}
    end
    machine = Ghwatch::StateMachine.new(github: github, config: OpenStruct.new, human_channel: channel,
      log: Ghwatch::Log.new(StringIO.new))
    review = Action.new do |current|
      machine.apply_result(current, "reviewer", "changes_requested", rework: {"theme" => "A", "repeats_theme" => true})
    end
    runner = engine([task], github: github, worker: nil, reviewer: review, require_green: true)
    assert_equal 1, runner.run_due(lane: :review)
    assert_equal "waiting_for_human_input", task.state
    assert_equal ["Dependency advisories"], task.metadata.dig("observed", "failed")
    refute task.metadata.key?("failed_checks_head")

    task = Ghwatch::Task.from_row(task.to_row)
    runner = engine([task], github: github, worker: nil, reviewer: review, require_green: true)
    2.times { runner.reconcile_all }
    assert_equal "waiting_for_human_input", task.state
    assert_equal marker, task.human_marker
    assert_equal 0, runner.run_due(lane: :review)
    assert_equal 3, task.metadata["rework_history"].size
    github.prs[9]["comments"] << {"id" => 2, "body" => "Continue."}
    runner.reconcile_all
    assert_equal "changes_requested", task.state
    assert_equal "Continue.", task.metadata.dig("human_answer", "replies", 0, "body")
    refute task.metadata.key?("rework_history")
  end

  def test_only_an_added_failure_interrupts_a_test_wait_at_the_same_head
    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil, state: "waiting_for_human_test")
    task.pr_number = 9
    task.human_marker = "question"
    task.metadata["resume_state"] = "checking_test_result"
    task.metadata["observed"] = {"head" => "head-9", "failed" => ["Linux", "macOS"]}
    github = Github.new([pr(9).merge("statusCheckRollup" => [{"name" => "Linux", "conclusion" => "FAILURE"}])])
    runner = engine([task], github: github, worker: nil, require_green: true)
    runner.reconcile_all
    assert_equal "waiting_for_human_test", task.state
    github.prs[9]["statusCheckRollup"] << {"name" => "Windows", "conclusion" => "FAILURE"}
    runner.reconcile_all
    assert_equal "waiting_for_review", task.state
    assert_equal "head-9", task.metadata["failed_checks_head"]
  end

  def test_failed_checks_end_a_human_wait_or_a_merge_wait_once_per_head
    waiting = Ghwatch::Task.for_issue(227, branch: "b", worktree: nil)
    waiting.pr_number = 231
    waiting.state = "waiting_for_human_input"
    waiting.human_marker = "marker"
    waiting.metadata["resume_state"] = "waiting_for_review"
    waiting.metadata["human_conversation_number"] = 231
    merging = Ghwatch::Task.for_issue(228, branch: "c", worktree: nil)
    merging.pr_number = 232
    merging.state = "ready_to_merge"
    merging.metadata["observed"] = {"head" => "head-232", "failed" => ["macOS ARM64"]}
    external = Ghwatch::Task.for_pr(233)
    external.state = "ready_to_merge"
    failing = [{"name" => "Linux", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
      {"name" => "macOS ARM64", "status" => "COMPLETED", "conclusion" => "FAILURE"}]
    github = Github.new([pr(231), pr(232), pr(233)])
    github.prs.each_value { |item| item["statusCheckRollup"] = failing }
    machine = engine([waiting, merging, external], github: github, worker: nil, require_green: true)
    machine.reconcile_all
    assert_equal "waiting_for_review", waiting.state
    assert_nil waiting.human_marker
    refute waiting.metadata.key?("rework_rounds")
    assert_equal "waiting_for_review", merging.state
    assert_equal "waiting_for_review", external.state

    # The worker could not push a fix and a person is asked again: not repeated for the same head.
    waiting.state = "waiting_for_human_input"
    waiting.metadata["resume_state"] = "waiting_for_review"
    github.prs[231]["statusCheckRollup"] = failing + [{"name" => "Windows", "conclusion" => "FAILURE"}]
    machine.reconcile_all
    assert_equal "waiting_for_human_input", waiting.state

    github.prs[231]["headRefOid"] = "new-head"
    machine.reconcile_all
    assert_equal "waiting_for_review", waiting.state
    assert_equal "new-head", waiting.metadata["failed_checks_head"]
  end

  def test_a_reply_that_arrives_during_a_backlog_of_reviews_is_handled_next
    waiting = Ghwatch::Task.for_issue(234, branch: "b", worktree: nil)
    waiting.pr_number = 235
    waiting.state = "waiting_for_human_test"
    waiting.human_marker = "<!-- ghwatch:human-test:q -->"
    waiting.metadata["resume_state"] = "waiting_for_review"
    backlog = [239, 240].map do |number|
      Ghwatch::Task.for_pr(number).tap { |task| task.retry_at = 0 }
    end
    issue_comments = [{"id" => 10, "body" => "Please test <!-- ghwatch:human-test:q -->"}]
    github = Github.new([pr(235), pr(239), pr(240)])
    github.define_singleton_method(:issue) { |number| {"number" => number, "state" => "OPEN", "comments" => issue_comments} }
    now = Time.now
    reviewed = []
    reviewer = Action.new do |task|
      reviewed << task.pr_number
      # The reporter answers while #239 is being reviewed, which takes a while.
      issue_comments << {"id" => 11, "body" => "It works now."} if task.pr_number == 239
      now += 600
      task.transition_to("waiting_for_human_test")
      task.metadata["resume_state"] = "waiting_for_review"
    end
    machine = engine([waiting, *backlog], github: github, worker: nil, reviewer: reviewer)
    machine.reconcile_all
    Time.stub(:now, -> { now }) { machine.run_due(scope: :pull_requests) }
    assert_equal [239, 235, 240], reviewed
  end

  def test_an_answer_to_a_reviewer_test_request_is_judged_instead_of_reviewed_again
    task = Ghwatch::Task.for_issue(234, branch: "b", worktree: nil)
    task.pr_number = 253
    task.state = "waiting_for_review"
    machine = Ghwatch::StateMachine.new(github: nil, config: OpenStruct.new(retry_after: 60), log: Ghwatch::Log.new(StringIO.new))
    machine.apply_result(task, "reviewer", "waiting_for_human_test")
    task.human_marker = "<!-- ghwatch:human-test:q -->"
    task.metadata["human_conversation_number"] = 234
    issue_comments = [{"id" => 10, "body" => "Please test <!-- ghwatch:human-test:q -->"},
      {"id" => 11, "body" => "All steps succeeded on Windows 10 and 11."}]
    github = Github.new([pr(253)])
    github.define_singleton_method(:issue) { |number| {"number" => number, "state" => "OPEN", "comments" => issue_comments} }
    reviewer = Reviewer.new(github)
    machine = engine([task], github: github, worker: nil, reviewer: reviewer)
    machine.reconcile_all
    assert_equal "checking_test_result", task.state
    machine.run_due(scope: :pull_requests)
    assert_equal [:check_test_result, :merge], reviewer.calls
  end

  def test_a_merged_pr_does_not_restart_finalizing_or_its_human_wait
    task = Ghwatch::Task.for_issue(138, branch: "b", worktree: nil)
    task.pr_number = 175
    task.state = "waiting_for_human_test"
    task.human_marker = "marker"
    task.metadata["resume_state"] = "finalizing"
    task.metadata["human_conversation_number"] = 138
    merged = pr(175).merge("state" => "MERGED", "mergedAt" => "2026-10-06T01:22:19Z")
    machine = engine([task], github: Github.new([merged]), worker: nil)
    machine.reconcile_all
    assert_equal "waiting_for_human_test", task.state

    task.state = "finalizing"
    task.metadata.delete("resume_state")
    task.retry_at = Time.now.to_i + 600
    machine.reconcile_all
    refute task.retry_due?
  end

  def test_a_pr_asking_to_run_again_now_is_reviewed_before_other_prs
    updated = Ghwatch::Task.for_pr(172)
    updated.state = "waiting_for_review"
    updated.retry_at = 0
    other = Ghwatch::Task.for_pr(200)
    other.state = "waiting_for_review"
    other.retry_at = 0
    events = []
    reviewer = Action.new do |task|
      if task.pr_number == 172 && !task.metadata["branch_updated_from"]
        events << [:update_branch, 172]
        task.metadata["branch_updated_from"] = "old"
        task.retry_at = Time.now.to_i
      else
        events << [:review, task.pr_number]
        task.transition_to("done")
      end
    end
    machine = engine([other, updated], github: Github.new([pr(172), pr(200)]), worker: nil, reviewer: reviewer)
    machine.run_due(scope: :pull_requests)
    assert_equal [[:update_branch, 172], [:review, 172], [:review, 200]], events
  end

  def test_a_conflict_waits_for_the_reply_and_is_resolved_before_newer_prs
    older = Ghwatch::Task.for_pr(164)
    older.state = "waiting_for_human_test"
    older.human_marker = "marker"
    older.metadata["resume_state"] = "waiting_for_review"
    older.metadata["human_conversation_number"] = 164
    newer = Ghwatch::Task.for_pr(170)
    newer.retry_at = 0
    github = Github.new([pr(164, mergeable: "CONFLICTING"), pr(170)])
    github.prs[164]["comments"] = [{"id" => 10, "body" => "Please test <!-- marker -->"}]
    events = []
    worker = Action.new do |task|
      events << [:worker, task.pr_number]
      github.prs[task.pr_number]["mergeable"] = "MERGEABLE"
      task.transition_to("waiting_for_review", retry_at: 0)
    end
    reviewer = Action.new do |task|
      if task.state == "ready_to_merge"
        events << [:merge, task.pr_number]
        task.transition_to("done")
      else
        events << [:review, task.pr_number, task.metadata.dig("human_answer", "replies", 0, "body")].compact
        # Like the real reviewer, remember what was approved.
        task.last_review_signature = github.review_signature(github.prs[task.pr_number])
        task.transition_to("ready_to_merge", retry_at: 0)
      end
    end
    machine = engine([newer, older], github: github, worker: worker, reviewer: reviewer)
    machine.reconcile_all
    assert_equal "waiting_for_human_test", older.state, "the question stands; the conflict is resolved after the reply"
    assert_equal "marker", older.human_marker

    github.prs[164]["comments"] << {"id" => 11, "body" => "Works for me."}
    machine.reconcile_all
    assert_equal "waiting_for_review", older.state
    machine.run_due(scope: :pull_requests)
    assert_equal [[:worker, 164], [:review, 164, "Works for me."], [:merge, 164], [:review, 170], [:merge, 170]], events
    assert older.done?
    assert newer.done?
  end

  def test_the_oldest_ready_task_runs_first_and_a_retry_that_becomes_due_is_chosen_in_order
    now = Time.at(1_000)
    older = Ghwatch::Task.for_pr(164)
    older.state = "changes_requested"
    older.retry_at = 1_010
    current = Ghwatch::Task.for_pr(174)
    current.retry_at = 0
    newer = Ghwatch::Task.for_pr(175)
    newer.retry_at = 0
    issue = Ghwatch::Task.for_issue(71, branch: "issue-71", worktree: nil)
    events = []
    action = Action.new do |task|
      events << (task.pr_number || :issue)
      now = Time.at(1_020) if task.pr_number == 174
      task.transition_to("done")
    end
    machine = engine([issue, newer, older, current], github: Github.new([pr(164), pr(174), pr(175)]), worker: action, reviewer: action)
    Time.stub(:now, -> { now }) { machine.run_due }
    # Issue #71 is older than every PR; #164's retry became due while #174 ran.
    assert_equal [:issue, 174, 164, 175], events
    assert older.done?
  end

  def test_only_waiting_prs_allow_issue_work_without_starting_pr_actions
    human_wait = Ghwatch::Task.for_pr(164)
    human_wait.state = "waiting_for_human_test"
    ci_wait = Ghwatch::Task.for_pr(170)
    ci_wait.state = "ready_to_merge"
    ci_wait.retry_at = Time.now.to_i + 3_600
    retry_wait = Ghwatch::Task.for_pr(174)
    retry_wait.state = "changes_requested"
    retry_wait.retry_at = Time.now.to_i + 3_600
    issue = Ghwatch::Task.for_issue(71, branch: "issue-71", worktree: nil)
    events = []
    action = Action.new { |task| events << task.id }
    machine = engine([human_wait, ci_wait, retry_wait, issue], github: nil, worker: action, reviewer: action)
    machine.run_due
    assert_equal ["issue-71"], events
  end

  def test_scheduler_drains_due_work_oldest_first_then_looks_for_issues
    now = Time.at(1_000)
    older = Ghwatch::Task.for_pr(164)
    older.state = "changes_requested"
    older.retry_at = 1_010
    after_triage = Ghwatch::Task.for_pr(170)
    after_triage.state = "changes_requested"
    after_triage.retry_at = 1_030
    current = Ghwatch::Task.for_pr(174)
    current.retry_at = 0
    issue = Ghwatch::Task.for_issue(71, branch: "issue-71", worktree: nil)
    events = []
    action = Action.new do |task|
      events << (task.pr_number || :issue)
      now = Time.at(1_020) if task.pr_number == 174
      task.transition_to("done")
    end
    machine = engine([older, after_triage, current, issue], github: Github.new([pr(164), pr(170), pr(174)]), worker: action, reviewer: action)
    # Keep the initial reconciliation from waking reviews: this test exercises scheduling.
    machine.define_singleton_method(:reconcile_all) {}
    intake = Object.new
    intake.define_singleton_method(:discover) {}
    triage = Object.new
    triage.define_singleton_method(:run) do
      events << :triage
      now = Time.at(1_040)
    end
    scheduler = Ghwatch::Scheduler.new(
      task_engine: machine, review_intake: intake, issue_triage: triage,
      config: OpenStruct.new(reload_if_changed!: false), github: nil
    )
    Time.stub(:now, -> { now }) { scheduler.cycle }
    # #164 came due while #174 ran; #170 is not due before triage and waits
    # for the next cycle.
    assert_equal [:issue, 174, 164, :triage], events
  end

  def test_a_comment_posted_while_the_agent_ran_answers_the_question_it_then_asked
    task = Ghwatch::Task.for_pr(164)
    task.state = "waiting_for_review"
    task.retry_at = 0
    github = Github.new([pr(164)])
    comments = github.prs[164]["comments"] = [{"id" => 10, "body" => "Please look at this."}]
    reviewer = Action.new do |item|
      # The reporter writes while the review runs; the review never sees it.
      comments << {"id" => 11, "body" => "All five worked on Windows 11 and 10."}
      comments << {"id" => 12, "body" => "Please test again <!-- ghwatch:human-test:q -->"}
      item.human_marker = "<!-- ghwatch:human-test:q -->"
      item.transition_to("waiting_for_human_test")
      item.metadata["resume_state"] = "waiting_for_review"
    end
    machine = engine([task], github: github, worker: nil, reviewer: reviewer)
    machine.reconcile_all
    machine.run_due(scope: :pull_requests)
    assert_equal "waiting_for_human_test", task.state
    assert_equal 10, task.metadata.dig("observed", "comment_id"), "the comment is still news after the action"

    machine.reconcile_all
    assert_equal "waiting_for_review", task.state
    assert_equal ["All five worked on Windows 11 and 10."], task.metadata.dig("human_answer", "replies").map { |reply| reply["body"] }
  end

  def test_conflicts_do_not_end_human_waits
    %w[UNKNOWN CONFLICTING].each do |mergeable|
      task = Ghwatch::Task.for_pr(164)
      task.state = "waiting_for_human_input"
      task.metadata["resume_state"] = "waiting_for_review"
      machine = engine([task], github: Github.new([pr(164, mergeable: mergeable)]), worker: nil)
      machine.reconcile_all
      assert_equal "waiting_for_human_input", task.state, mergeable
    end
  end

  def test_conflict_repair_failure_retains_retry_delay
    task = Ghwatch::Task.for_pr(164)
    task.state = "changes_requested"
    github = Github.new([pr(164, mergeable: "CONFLICTING")])
    calls = 0
    worker = Action.new { |item|
      calls += 1
      raise "repair failed"
    }
    machine = engine([task], github: github, worker: worker)
    machine.run_due(scope: :pull_requests)
    retry_at = task.retry_at
    machine.reconcile_all
    machine.run_due(scope: :pull_requests)
    assert_equal 1, calls
    assert_equal retry_at, task.retry_at
    assert_equal "changes_requested", task.state
  end

  def test_repeated_review_rework_cycles_are_bounded_and_persist_a_retry
    task = Ghwatch::Task.for_pr(164)
    task.retry_at = 0
    calls = 0
    worker = Action.new { |item|
      calls += 1
      item.transition_to("waiting_for_review", retry_at: 0)
    }
    github = Github.new([pr(164)])
    reviewer = Action.new { |item|
      calls += 1
      item.last_review_signature = github.review_signature(github.prs[164])
      item.transition_to("changes_requested", retry_at: 0)
    }
    machine = engine([task], github: github, worker: worker, reviewer: reviewer)
    machine.run_due(scope: :pull_requests)
    assert_equal Ghwatch::TaskEngine::MAX_ACTIONS_PER_TASK, calls
    assert task.retry_at
    refute task.retry_due?
  end

  def test_unchanged_state_runs_once_and_merges_can_continue_to_finalization
    task = Ghwatch::Task.for_pr(164)
    task.retry_at = 0
    calls = 0
    github = Github.new([pr(164)])
    action = Action.new do |item|
      calls += 1
      item.last_review_signature = github.review_signature(github.prs[164])
    end
    machine = engine([task], github: github, worker: nil, reviewer: action)
    machine.run_due(scope: :pull_requests)
    assert_equal 1, calls
    task.state = "ready_to_merge"
    task.retry_at = 0
    action = Action.new { |item| item.transition_to("finalizing", retry_at: 0) }
    finalizer = Action.new { |item| item.transition_to("done") }
    machine = engine([task], github: Github.new([pr(164)]), worker: nil, reviewer: action, finalizer: finalizer)
    machine.run_due(scope: :pull_requests)
    assert task.done?
  end

  def test_a_reply_during_rework_runs_the_worker_instead_of_skipping_to_review
    task = Ghwatch::Task.for_pr(167)
    task.state = "changes_requested"
    task.retry_at = Time.now.to_i + 3_600
    pull_request = pr(167).merge("comments" => [
      {"id" => 1, "body" => "old human reply"},
      {"id" => 2, "body" => "Prepare environment <!-- ghwatch:changes-requested:marker -->"}
    ])
    machine = engine([task], github: Github.new([pull_request]), worker: nil)
    machine.reconcile_all
    refute task.retry_due?, "what was there before is not news"

    pull_request["comments"] << {"id" => 3, "body" => "Please review again"}
    machine.reconcile_all
    assert_equal "changes_requested", task.state
    assert task.retry_due?
  end

  def test_ghwatch_comments_do_not_interrupt_rework_but_people_and_new_conflicts_do
    task = Ghwatch::Task.for_pr(167)
    task.state = "changes_requested"
    task.retry_at = Time.now.to_i + 3_600
    pull_request = pr(167).merge("comments" => [
      {"id" => 1, "body" => "old human reply"},
      {"id" => 2, "body" => "Fix code <!-- ghwatch:changes-requested:marker -->"}
    ])
    machine = engine([task], github: Github.new([pull_request]), worker: nil)
    machine.reconcile_all
    pull_request["comments"] << {"id" => 3, "body" => "Automated feedback <!-- ghwatch:review-comment:marker -->"}
    machine.reconcile_all
    assert_equal "changes_requested", task.state
    refute task.retry_due?

    pull_request["mergeable"] = "CONFLICTING"
    machine.reconcile_all
    assert_equal "changes_requested", task.state
    assert task.retry_due?
    task.retry_at = Time.now.to_i + 3_600
    machine.reconcile_all
    refute task.retry_due?, "a conflict already seen does not rerun the worker every poll"
  end

  def test_reconcile_releases_workspaces_only_for_human_waits_and_tolerates_failures
    waiting = Ghwatch::Task.for_pr(164)
    waiting.state = "waiting_for_human_test"
    waiting.human_marker = "marker"
    reviewing = Ghwatch::Task.for_pr(170)
    released = []
    worktrees = Object.new
    worktrees.define_singleton_method(:release_for_human_wait) do |task|
      released << task.id
      raise "review workspace has tracked changes"
    end
    log = StringIO.new
    machine = Ghwatch::TaskEngine.new(
      state: State.new([waiting, reviewing]), github: Github.new([pr(164), pr(170)]),
      worker_action: nil, reviewer_action: nil, finalizer_action: nil,
      human_channel: Object.new.tap { |channel| def channel.reply_received?(task) = false },
      config: OpenStruct.new(retry_after: 60), worktrees: worktrees, log: Ghwatch::Log.new(log)
    )
    machine.reconcile_all
    assert_equal ["pr-164"], released
    assert_equal "waiting_for_human_test", waiting.state
    assert_nil waiting.last_error
    assert_includes log.string, "could not release workspaces"
  end

  def test_next_retry_excludes_human_waits_and_completed_tasks
    waiting = Ghwatch::Task.for_pr(164)
    waiting.state = "waiting_for_human_input"
    waiting.retry_at = 1
    done = Ghwatch::Task.for_pr(166)
    done.state = "done"
    done.retry_at = 2
    ready = Ghwatch::Task.for_pr(167)
    ready.retry_at = 1_100
    machine = engine([waiting, done, ready], github: nil, worker: nil)
    assert_equal 1_100, machine.next_retry_at
  end
end
