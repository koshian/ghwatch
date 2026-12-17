# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# The tables in StateMachine are the specification. These expectations are
# written out by hand, independently of the tables, so a change to a table is
# a deliberate change to this file too.
class StateMachineTest < Minitest::Test
  class Github
    attr_reader :calls

    def initialize = @calls = []

    def close_pull_request(number, comment:) = @calls << [:close, number]

    def delete_branch(branch) = @calls << [:delete, branch]

    def own_branch?(pr) = true

    def post_issue_comment(number, body, kind:, model_signature: nil) = @calls << [:comment, number, kind]
  end

  class Worktrees
    attr_reader :calls
    attr_accessor :base_only

    def initialize
      @calls = []
      @base_only = false
    end

    # A push that only merged the base in keeps the PR's changes.
    def same_changes?(task, base:, from:, to:)
      @calls << [:compare, base, from, to]
      base_only
    end

    def cleanup(task) = @calls << :cleanup

    def cleanup_review(task) = @calls << :cleanup_review

    def reimplement(task, pr) = "#{task.branch}-after-#{pr.fetch("number")}"
  end

  # A task with an issue in a representative state of each group.
  STATES = {
    splitting: "splitting",
    worker: "changes_requested",
    review: "waiting_for_review",
    checking: "checking_test_result",
    dependency: "waiting_for_dependency",
    build: "waiting_for_test_build",
    merge: "ready_to_merge",
    wait_work: "waiting_for_human_input",
    wait_final: "waiting_for_human_test",
    finalizing: "finalizing"
  }.freeze

  # Next state for a task with an issue; nil = no reaction. "same" = the
  # state does not change but the rule applies.
  REACTIONS = {
    "pr_merged" => {worker: "finalizing", review: "finalizing", checking: "finalizing", dependency: "finalizing", build: "finalizing", merge: "finalizing", wait_work: "finalizing"},
    "issue_closed" => {splitting: "done", worker: "done", review: "done", checking: "done", dependency: "done", build: "done", merge: "done", wait_work: "done", wait_final: "done",
                       finalizing: "done"},
    "handed_off" => {splitting: "done", worker: "done", review: "done", checking: "done", dependency: "done", build: "done", merge: "done", wait_work: "done", wait_final: "done",
                     finalizing: "done"},
    "reimplement" => {worker: "implementing", review: "implementing", checking: "implementing", dependency: "implementing", build: "implementing", merge: "implementing",
                      wait_work: "implementing"},
    "pr_closed" => {worker: "implementing", review: "implementing", checking: "implementing", dependency: "implementing", build: "implementing", merge: "implementing",
                    wait_work: "implementing"},
    "pr_missing" => {review: "continuing", checking: "continuing", dependency: "continuing", build: "continuing", merge: "continuing", wait_work: "continuing",
                     finalizing: "continuing"},
    "pr_found" => {worker: "waiting_for_review", wait_work: "same"},
    "conflict" => {worker: "same", review: "changes_requested", checking: "changes_requested", dependency: "changes_requested", build: "changes_requested", merge: "changes_requested"},
    "checks_failed" => {worker: "same", merge: "waiting_for_review", wait_work: "waiting_for_review"},
    "pushed" => {worker: "same", review: "same", checking: "waiting_for_review", build: "waiting_for_review", merge: "waiting_for_review",
                 wait_work: "waiting_for_review"},
    "split_blocked" => {wait_work: "waiting_for_split_dependencies"},
    "split_ready" => {wait_work: "waiting_for_review"},
    "reply" => {wait_work: "waiting_for_review", wait_final: "finalizing"},
    "old_ci_wait" => {wait_work: "waiting_for_review"},
    "draft_refused" => {wait_work: "waiting_for_review"},
    "diagnostic_request" => {wait_work: "waiting_for_review"},
    "final_evidence" => {wait_final: "finalizing"},
    "activity" => {worker: "same", review: "same", build: "waiting_for_review", merge: "waiting_for_review"}
  }.freeze

  RESULTS = {
    "splitter" => {
      "split" => "done", "keep_pr" => "waiting_for_review", "narrow" => "changes_requested", "no_split" => "implementing",
      "waiting_for_human_input" => "waiting_for_human_input", "failed" => "same"
    },
    "worker" => {
      "ci_pending" => "same",
      "waiting_for_review" => "waiting_for_review", "waiting_for_human_input" => "waiting_for_human_input",
      "continue" => "continuing", "done" => "waiting_for_review", "merged" => "finalizing", "deferred" => "done",
      "no_pr" => "continuing", "no_pr_limit" => "waiting_for_human_input", "no_change_needed" => "waiting_for_human_input",
      "no_change" => "same", "not_handed_off" => "continuing",
      "handoff_failed" => "waiting_for_human_input", "failed" => "same", "needs_split" => "splitting"
    },
    "reviewer" => {
      "issue_first" => "waiting_for_split_dependencies",
      "waiting_for_dependency" => "waiting_for_dependency", "ci_regression" => "changes_requested",
      "draft_wait" => "same",
      "draft_ready" => "waiting_for_review",
      "rerunning" => "ready_to_merge",
      "branch_updated" => "same", "merge" => "ready_to_merge", "split" => "splitting", "changes_requested" => "changes_requested",
      "author_changes" => "waiting_for_review", "workspace_diverged" => "waiting_for_human_input",
      "waiting_for_human_input" => "waiting_for_human_input", "waiting_for_human_test" => "waiting_for_human_test",
      "test_build" => "waiting_for_test_build", "comment" => "same", "retry" => "same", "already_reviewed" => "same", "pr_changed" => "same", "failed" => "same"
    },
    "dependency" => {"pending" => "same", "updating" => "same", "resolved" => "ready_to_merge", "changed" => "waiting_for_review"},
    "test_build" => {"ready" => "waiting_for_human_test", "failed" => "waiting_for_review"},
    "test_judge" => {
      "passed" => "ready_to_merge", "problem" => "changes_requested", "changes_requested" => "changes_requested", "incomplete" => "waiting_for_human_test",
      "delegated" => "waiting_for_review",
      "author_changes" => "waiting_for_review",
      "pr_changed" => "waiting_for_review", "retry" => "same", "failed" => "same"
    },
    "merge" => {
      "ci_failed" => "waiting_for_review",
      "pr_changed" => "waiting_for_review", "pending" => "same", "manual" => "same", "no_merge" => "same",
      "refused" => "waiting_for_human_input", "checks_failed" => "waiting_for_human_input",
      "merged" => "finalizing"
    },
    "finalizer" => {
      "not_merged" => "continuing", "no_issue" => "done", "done" => "done", "not_resolved" => "done",
      "waiting_for_human_input" => "waiting_for_human_input", "waiting_for_human_test" => "waiting_for_human_test",
      "retry" => "same", "failed" => "same"
    }
  }.freeze

  RESULT_FROM = {"dependency" => "waiting_for_dependency", "splitter" => "splitting", "worker" => "implementing", "reviewer" => "waiting_for_review",
                 "test_judge" => "checking_test_result", "test_build" => "waiting_for_test_build", "merge" => "ready_to_merge", "finalizer" => "finalizing"}.freeze

  def setup
    @github = Github.new
    @worktrees = Worktrees.new
    @machine = Ghwatch::StateMachine.new(github: @github, config: OpenStruct.new(retry_after: 60, checks_poll_interval: 60),
      worktrees: @worktrees, log: Ghwatch::Log.new(StringIO.new))
  end

  def task_in(group)
    task = Ghwatch::Task.for_issue(7, branch: "ghwatch/issue-7", worktree: "/w/7")
    task.pr_number = 9
    task.state = STATES.fetch(group)
    if %i[wait_work wait_final].include?(group)
      task.human_marker = "marker"
      task.metadata["human_conversation_number"] = 9
      task.metadata["resume_state"] = (group == :wait_final) ? "finalizing" : "waiting_for_review"
    end
    task
  end

  def context(event)
    return {pull_request: {"number" => 9}} if event == "reimplement"

    {"pr_found" => {pr_number: 9, draft: false}, "checks_failed" => {head: "h", failed: ["macOS"], new: true},
     "conflict" => {new: true}, "pushed" => {head: "h2", from: "h", base: "main"}}.fetch(event, {})
  end

  def test_every_reaction_matches_the_specification
    STATES.each_key do |group|
      REACTIONS.each do |event, expected|
        task = task_in(group)
        before = task.state
        applied = @machine.react(task, {event => context(event)})
        want = expected[group]
        if want.nil?
          assert_nil applied, "#{event} in #{group} should not react"
          assert_equal before, task.state
        else
          assert_equal event, applied, "#{event} in #{group} should react"
          assert_equal((want == "same") ? before : want, task.state, "#{event} in #{group}")
        end
      end
    end
  end

  def test_merging_the_base_in_does_not_end_a_wait_or_the_check_of_a_test_result
    @worktrees.base_only = true
    %i[wait_work checking].each do |group|
      task = task_in(group)
      assert_nil @machine.react(task, {"pushed" => context("pushed")}), group
      assert_equal STATES.fetch(group), task.state
      assert_equal "marker", task.human_marker if group == :wait_work
    end
    assert_includes @worktrees.calls, [:compare, "main", "h", "h2"]

    # Elsewhere a push is news either way.
    task = task_in(:merge)
    assert_equal "pushed", @machine.react(task, {"pushed" => context("pushed")})
    assert_equal "waiting_for_review", task.state
  end

  def test_the_tables_have_no_rules_the_specification_lacks
    Ghwatch::StateMachine::REACTIONS.each do |event, _description, rules|
      assert_equal REACTIONS.fetch(event).keys.sort, rules.keys.sort, event
    end
    assert_equal REACTIONS.keys, Ghwatch::StateMachine::REACTIONS.map(&:first)
    Ghwatch::StateMachine::RESULTS.each { |role, rules| assert_equal RESULTS.fetch(role).keys.sort, rules.keys.sort, role }
  end

  def test_every_result_matches_the_specification
    RESULTS.each do |role, results|
      results.each do |result, want|
        task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil)
        task.pr_number = 9
        task.state = RESULT_FROM.fetch(role)
        before = task.state
        @machine.apply_result(task, role, result, pull_request: nil)
        assert_equal((want == "same") ? before : want, task.state, "#{role} #{result}")
      end
    end
    assert_raises(ArgumentError) { @machine.apply_result(task_in(:review), "reviewer", "unheard_of") }
  end

  def test_splitting_during_the_work_returns_to_it_or_narrows_it
    task = task_in(:review)
    @machine.apply_result(task, "reviewer", "split")
    assert_equal ["splitting", "waiting_for_review"], [task.state, task.metadata["split_resume"]]
    task.last_review_signature = "reviewed"
    @machine.apply_result(task, "splitter", "no_split")
    assert_equal ["waiting_for_review", nil, nil], [task.state, task.metadata["split_resume"], task.last_review_signature],
      "the PR is reviewed again"

    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil)
    @machine.apply_result(task, "worker", "needs_split")
    assert_equal "implementing", task.metadata["split_resume"]
    @machine.apply_result(task, "splitter", "narrow")
    assert_equal "continuing", task.state, "without a PR the worker goes on"
  end

  def test_the_first_event_in_table_order_wins
    task = task_in(:review)
    # Merging a PR that says "Fixes #7" closes the issue in the same moment.
    assert_equal "pr_merged", @machine.react(task, {"issue_closed" => {}, "pr_merged" => {}})
    assert_equal "finalizing", task.state
  end

  def test_leaving_a_wait_clears_it_and_a_reply_resumes_where_it_stopped
    task = task_in(:wait_work)
    task.metadata["resume_state"] = "ready_to_merge"
    @machine.react(task, {"reply" => {}})
    assert_equal "ready_to_merge", task.state
    assert_nil task.human_marker
    refute task.metadata.key?("resume_state")
    refute task.metadata.key?("human_conversation_number")
    assert task.retry_due?

    task = task_in(:wait_work)
    @machine.react(task, {"pr_merged" => {}})
    assert_nil task.human_marker
    refute task.metadata.key?("resume_state")
  end

  def test_starting_a_wait_records_where_to_resume
    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil)
    task.state = "changes_requested"
    @machine.apply_result(task, "worker", "waiting_for_human_input")
    assert_equal "changes_requested", task.metadata["resume_state"]
    assert_nil task.retry_at
    task.state = "ready_to_merge"
    @machine.apply_result(task, "merge", "refused")
    assert_equal "waiting_for_review", task.metadata["resume_state"]
  end

  def test_closing_the_issue_abandons_the_pr_and_branch
    task = task_in(:review)
    @machine.react(task, {"issue_closed" => {}})
    assert_equal [[:close, 9], [:delete, "ghwatch/issue-7"]], @github.calls
    assert_includes @worktrees.calls, :cleanup
    assert task.done?
  end

  def test_handing_off_leaves_the_pr_and_branch_and_stops_the_task
    task = task_in(:wait_work)
    @machine.react(task, {"handed_off" => {}})
    assert_equal "done", task.state
    assert task.metadata["handed_off"]
    assert_nil task.human_marker
    assert_includes @worktrees.calls, :cleanup
    assert_empty @github.calls, "the PR stays open and its branch on GitHub"
  end

  def test_a_pr_ghwatch_only_reviews_never_goes_to_the_worker
    task = Ghwatch::Task.for_pr(395)
    task.metadata["review_only"] = true
    task.state = "waiting_for_review"
    assert_equal "pushed", @machine.react(task, {"conflict" => {}, "pushed" => {head: "h2", from: "h1"}}),
      "a conflict is the author's to resolve; a later event still applies"
    assert_equal "waiting_for_review", task.state
    task.state = "ready_to_merge"
    assert_equal "checks_failed", @machine.react(task, {"checks_failed" => {head: "h3", failed: ["CI"]}})
    assert_equal "waiting_for_review", task.state

    task.state = "waiting_for_human_input"
    task.human_marker = "m"
    task.metadata["resume_state"] = "changes_requested"
    @machine.react(task, {"reply" => {question: {}, replies: []}})
    assert_equal "waiting_for_review", task.state, "the answer goes to the reviewer"
  end

  def test_reimplement_only_for_the_closed_worker_pr
    task = task_in(:wait_work)
    task.metadata.merge!("rework_rounds" => 3, "passed_test" => "old", "split_parts" => {"part" => 8})
    task.last_review_signature = "old"
    pr = {"number" => 9, "state" => "CLOSED", "headRefName" => task.branch, "labels" => [{"name" => "ghwatch:reimplement"}]}
    snapshot = OpenStruct.new(issue: {"state" => "OPEN"}, pull_request: pr)
    observer = Ghwatch::Observer.new(github: @github, config: OpenStruct.new)
    refute observer.events(task, snapshot).key?("reimplement")
    task.metadata["worker_pr"] = 9
    pr["labels"] << "ghwatch:no-merge"
    refute observer.events(task, snapshot).key?("reimplement")
    pr["labels"].pop
    assert_equal "reimplement", @machine.react(task, observer.events(task, snapshot))
    assert_equal "implementing", task.state
    assert_equal "ghwatch/issue-7-after-9", task.branch
    assert_nil task.pr_number
    assert_nil task.human_marker
    assert_nil task.last_review_signature
    assert_equal 9, task.metadata["discarded_pr"]
    assert_equal({"part" => 8}, task.metadata["split_parts"])
    assert_empty task.metadata.keys & %w[worker_pr rework_rounds passed_test resume_state]
    assert_equal [[:comment, 7, "reimplement"]], @github.calls
    assert task.retry_due?
  end

  def test_a_no_merge_pr_closed_by_a_person_ends_the_task_instead_of_opening_another
    task = task_in(:merge)
    @machine.react(task, {"pr_closed" => {no_merge: true, pr_number: 9}})
    assert task.done?
    assert_includes @github.calls, [:comment, 7, "no-merge-closed"]
    assert_includes @worktrees.calls, :cleanup

    task = task_in(:review)
    @github.calls.clear
    @machine.react(task, {"pr_closed" => {no_merge: false, pr_number: 9}})
    assert_equal "implementing", task.state, "any other PR closed unmerged is opened again"
    assert_empty @github.calls
  end

  def test_tasks_without_an_issue_end_with_their_pr_and_keep_its_number
    task = Ghwatch::Task.for_pr(9)
    @machine.react(task, {"pr_closed" => {}})
    assert task.done?
    assert_equal 9, task.pr_number
    task = Ghwatch::Task.for_pr(9)
    @machine.react(task, {"pr_merged" => {}})
    assert task.done?
    task = Ghwatch::Task.for_pr(9)
    @machine.react(task, {"pr_missing" => {}})
    assert_equal "waiting_for_review", task.state
  end

  def test_guards_limit_repeated_reactions
    task = task_in(:worker)
    task.retry_at = Time.now.to_i + 600
    assert_nil @machine.react(task, {"conflict" => {new: false}})
    refute task.retry_due?
    assert_equal "conflict", @machine.react(task, {"conflict" => {new: true}})
    assert task.retry_due?

    task = task_in(:merge)
    @machine.react(task, {"checks_failed" => {head: "h", failed: ["macOS"]}})
    assert_equal "waiting_for_review", task.state
    refute task.metadata.key?("rework_rounds")
    task.state = "ready_to_merge"
    assert_nil @machine.react(task, {"checks_failed" => {head: "h", failed: ["macOS"]}}), "once per head"
  end

  def test_a_review_replaces_an_older_rework_reason
    task = task_in(:review)
    @machine.react(task, {"conflict" => {}})
    assert_includes task.metadata["rework_reason"], "conflicts"
    task.state = "waiting_for_review"
    @machine.apply_result(task, "reviewer", "changes_requested")
    refute task.metadata.key?("rework_reason")
  end

  def test_a_draft_pr_is_only_recorded
    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil)
    @machine.react(task, {"pr_found" => {pr_number: 9, draft: true}})
    assert_equal "implementing", task.state
    assert_equal 9, task.pr_number
  end

  class HumanChannel
    attr_reader :asked

    def initialize = @asked = []

    def wait(task:, body:, outcome:, kind:, target:)
      @asked << [target, body]
      task.human_marker = "marker"
    end
  end

  def test_after_three_rework_rounds_a_person_decides_and_conflicts_do_not_count
    channel = HumanChannel.new
    @machine.human_channel = channel
    task = task_in(:review)
    Ghwatch::StateMachine::REWORK_LIMIT.times do
      @machine.apply_result(task, "reviewer", "changes_requested")
      assert_equal "changes_requested", task.state
      @machine.react(task, {"conflict" => {new: true}}) # worker state: runs now, not counted
      task.state = "waiting_for_review"
    end
    @machine.react(task, {"conflict" => {}})
    assert_equal "changes_requested", task.state, "a conflict is not a round"
    task.state = "ready_to_merge"
    @machine.react(task, {"checks_failed" => {head: "h9", failed: ["CI"]}})
    assert_equal "waiting_for_review", task.state
    @machine.apply_result(task, "reviewer", "ci_regression", head: "h9", failed: ["CI"])
    assert_equal "waiting_for_human_input", task.state
    assert_equal "changes_requested", task.metadata["resume_state"]
    assert_equal :pull_request, channel.asked.last.first
    assert_includes channel.asked.last.last, "3"
    assert_includes channel.asked.last.last, "Required CI checks failed on h9", "the question gives this round's reason"

    @machine.react(task, {"reply" => {question: {}, replies: []}})
    assert_equal "changes_requested", task.state
    refute task.metadata.key?("rework_rounds"), "a reply gives a fresh set of rounds"
  end

  def test_a_review_that_reaches_the_limit_is_given_as_the_reason_not_an_older_conflict
    channel = HumanChannel.new
    @machine.human_channel = channel
    task = task_in(:review)
    task.metadata["rework_rounds"] = Ghwatch::StateMachine::REWORK_LIMIT
    @machine.react(task, {"conflict" => {}})
    task.state = "waiting_for_review"
    @machine.apply_result(task, "reviewer", "changes_requested")
    assert_equal "waiting_for_human_input", task.state
    assert_includes channel.asked.last.last, "Last reason: the latest review"
    refute_includes channel.asked.last.last, "conflicts"
  end

  def test_three_continues_in_a_row_ask_a_person_and_any_other_result_resets_them
    channel = HumanChannel.new
    @machine.human_channel = channel
    task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil)
    @machine.apply_result(task, "worker", "continue")
    @machine.apply_result(task, "worker", "no_change")
    @machine.apply_result(task, "worker", "continue")
    @machine.apply_result(task, "worker", "continue")
    assert_equal "continuing", task.state
    @machine.apply_result(task, "worker", "continue")
    assert_equal "waiting_for_human_input", task.state
    assert_equal "continuing", task.metadata["resume_state"]
    assert_equal :issue, channel.asked.last.first, "no PR yet: ask on the issue"
  end

  def test_architecture_document_matches_the_tables
    document = File.read(File.expand_path("../ARCHITECTURE.md", __dir__))
    generated = document[/#{Regexp.escape(Ghwatch::StateMachine::DOC_BEGIN)}\n(.*?)#{Regexp.escape(Ghwatch::StateMachine::DOC_END)}/mo, 1]
    assert generated, "ARCHITECTURE.md lacks the generated section"
    assert_equal Ghwatch::StateMachine.markdown, generated, "run `rake docs` to regenerate ARCHITECTURE.md"
  end
end
