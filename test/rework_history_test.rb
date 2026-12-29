# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# Each time a PR goes back to the worker, why it did is kept, so the worker
# and reviewers can tell when the rounds circle around one mechanism, and the
# person asked at the limit can see how it got there.
class ReworkHistoryTest < Minitest::Test
  class HumanChannel
    attr_reader :asked

    def initialize = @asked = []

    def wait(task:, body:, outcome:, kind:, target:)
      @asked << body
      task.human_marker = "marker"
    end
  end

  def setup
    @channel = HumanChannel.new
    @config = OpenStruct.new(retry_after: 60, human_language: "English")
    @machine = Ghwatch::StateMachine.new(github: nil, config: @config, human_channel: @channel,
      log: Ghwatch::Log.new(StringIO.new))
    @task = Ghwatch::Task.for_issue(7, branch: "ghwatch/issue-7", worktree: "/w/7")
    @task.pr_number = 9
    @task.state = "waiting_for_review"
  end

  def review(summary, solved: nil, simplify: nil, theme: nil, repeats: nil, options: nil)
    rework = {"source" => "review", "summary" => summary, "main_problem_solved" => solved, "simplify" => simplify,
              "theme" => theme, "repeats_theme" => repeats, "options" => options}.compact
    @machine.apply_result(@task, "reviewer", "changes_requested", rework: rework)
    @task.state = "waiting_for_review" unless @task.state == "waiting_for_human_input"
  end

  def test_rounds_are_kept_and_shown_to_the_worker_and_the_reviewer
    review("URL boundary misses a closing quote", solved: false)
    @task.state = "ready_to_merge"
    @machine.react(@task, {"checks_failed" => {head: "h2", failed: ["CI"]}})
    @machine.apply_result(@task, "reviewer", "ci_regression", head: "h2", failed: ["CI"])
    @task.state = "changes_requested"

    assert_equal [
      {"round" => 1, "source" => "review", "summary" => "URL boundary misses a closing quote", "main_problem_solved" => false},
      {"round" => 2, "source" => "checks", "summary" => "Required CI checks failed: CI"}
    ], @task.metadata["rework_history"]

    builder = Ghwatch::ContextBuilder.new(config: @config)
    [builder.worker(task: @task, issue: nil, pull_request: nil),
      builder.reviewer(task: @task, issue: nil, pull_request: {"headRefOid" => "h3"})].each do |context|
      assert_includes context, "Rework round: 2 of #{Ghwatch::StateMachine::REWORK_LIMIT}"
      assert_includes context, "1. review: URL boundary misses a closing quote\n2. checks: Required CI checks failed: CI"
    end
  end

  def test_a_task_never_sent_back_is_not_told_about_rounds
    context = Ghwatch::ContextBuilder.new(config: @config).worker(task: @task, issue: nil, pull_request: nil)
    refute_includes context, "Rework round"
  end

  # A new task (a split part, say) has no PR and no review: told about a
  # "PR review discussion", a worker went looking for one and asked a person.
  def test_a_new_task_is_told_it_is_new_work_not_rework
    task = Ghwatch::Task.for_issue(8, branch: "ghwatch/issue-8", worktree: "/w/8")
    context = Ghwatch::ContextBuilder.new(config: @config).worker(task: task, issue: nil, pull_request: nil)
    refute_includes context, "Rework requested"
    assert_includes context, "No pull request yet: this is new work"

    task.pr_number = 9
    task.state = "changes_requested"
    context = Ghwatch::ContextBuilder.new(config: @config).worker(task: task, issue: nil, pull_request: nil)
    assert_includes context, "Rework requested: see PR review discussion"
    task.metadata["rework_reason"] = "narrow the PR"
    context = Ghwatch::ContextBuilder.new(config: @config).worker(task: task, issue: nil, pull_request: nil)
    assert_includes context, "Rework requested: narrow the PR"
  end

  def test_the_person_asked_at_the_limit_sees_the_rounds_whether_the_issue_is_solved_and_what_to_simplify
    review("quote not excluded", solved: false)
    review("full stop not excluded", simplify: "Shorten only a pasted text that is a single URL")
    review("& in the query cut off")
    review("boundary check is quadratic in the input length", solved: true, simplify: "Shorten only a pasted text that is a single URL")

    assert_equal "waiting_for_human_input", @task.state
    message = @channel.asked.last
    assert_includes message, "Rework rounds:\n1. review: quote not excluded\n2. review: full stop not excluded\n" \
      "3. review: & in the query cut off\n4. review: boundary check is quadratic in the input length"
    assert_includes message, "As the reviewer sees it, the issue's own problem is solved."
    assert_includes message, "Ways to simplify:\n- Shorten only a pasted text that is a single URL"
    refute_includes message.sub("Ways to simplify:\n- Shorten", ""), "Shorten only", "each idea once"

    @machine.react(@task, {"reply" => {question: {}, replies: []}})
    refute @task.metadata.key?("rework_history"), "a reply starts a fresh set of rounds"
  end

  def test_the_question_is_in_japanese_when_people_read_japanese
    @config.human_language = "ja"
    @task.metadata["rework_rounds"] = Ghwatch::StateMachine::REWORK_LIMIT
    review("下書きを戻す仕組みに競合が残る", solved: true, simplify: "下書きを戻す仕組みを外す")

    message = @channel.asked.last
    assert_includes message, "差し戻しの経緯:\n1. レビュー: 下書きを戻す仕組みに競合が残る"
    assert_includes message, "本題(Issue の問題)は、レビュアーの見立てでは解決済みです。"
    assert_includes message, "単純化の候補:\n- 下書きを戻す仕組みを外す"
  end

  def test_long_reasons_are_cut_and_unknown_values_dropped
    @machine.apply_result(@task, "reviewer", "changes_requested",
      rework: {"source" => "review", "summary" => "x" * 500, "main_problem_solved" => "maybe", "simplify" => " "})
    round = @task.metadata["rework_history"].last
    assert_equal Ghwatch::StateMachine::REWORK_SUMMARY_LENGTH + 2, round["summary"].length
    refute round.key?("main_problem_solved")
    refute round.key?("simplify")
  end

  def test_a_third_review_round_in_a_row_on_one_theme_asks_a_person_instead
    review("saving on quit is lost when the file cannot be written", solved: true, theme: "save on quit")
    @task.state = "ready_to_merge"
    @machine.react(@task, {"checks_failed" => {head: "h2", failed: ["CI"]}})
    @machine.apply_result(@task, "reviewer", "ci_regression", head: "h2", failed: ["CI"])
    @task.state = "waiting_for_review"
    review("closing twice skips the save", theme: "save on quit", repeats: true)
    assert_equal "waiting_for_review", @task.state, "twice in a row still goes back to the worker"

    review("Ctrl+Q skips the save", theme: "save on quit", repeats: true,
      options: ["Save in the one place the app quits: the rare paths stay unsaved", "Close the PR: nothing is saved automatically"])
    assert_equal "waiting_for_human_input", @task.state
    assert_equal "changes_requested", @task.metadata["resume_state"]
    message = @channel.asked.last
    assert_includes message, "round #{Ghwatch::StateMachine::THEME_LIMIT} in a row on one theme (save on quit)"
    assert_includes message, "- Save in the one place the app quits: the rare paths stay unsaved"
    assert_includes message, "3. review [theme: save on quit, same as before]: closing twice skips the save"
  end

  def test_a_new_theme_starts_a_new_run
    review("blocks the UI thread", theme: "background save")
    review("the lock is held while connecting", theme: "background save", repeats: true)
    review("a completion condition is not met", theme: "dialog")
    assert_equal "waiting_for_review", @task.state
    refute_empty @task.metadata["rework_history"]
    assert_empty @channel.asked
  end

  def test_reviewers_are_told_what_may_block_and_how_to_report_the_rest
    contract = Ghwatch::Result.contract_for("deep_reviewer")
    assert_includes contract, "a defect or regression this PR introduces or makes worse"
    assert_includes contract, "A problem the base branch already has is not blocking"
    assert_includes contract, "by reading the base branch's code"
    assert_includes contract, "first ask whether it is needed at all"
    assert_includes contract, "must be keyed by the thing it guards"
    assert_includes contract, "or a check the worker left for a person, is unverified"
    assert_includes contract, "existing problems and out of scope"
    assert_includes contract, "at most #{Ghwatch::StateMachine::THEME_LIMIT - 1} times in a row"
  end

  def test_a_maintainer_asking_for_code_changes_during_a_check_sends_the_pr_back_without_a_round
    @task.state = "checking_test_result"
    @task.metadata["rework_rounds"] = 2
    @task.metadata["rework_reason"] = "Resolve conflicts"
    @machine.apply_result(@task, "test_judge", "changes_requested", rework: {"source" => "test", "summary" => "read the store only when saved"})
    assert_equal "changes_requested", @task.state
    assert_equal 2, @task.metadata["rework_rounds"]
    refute @task.metadata.key?("rework_reason"), "the worker reads what the maintainer asked in the discussion"
    assert_empty @channel.asked
  end

  def test_the_test_judge_is_told_not_to_ask_again_when_code_changes_were_asked_for
    contract = Ghwatch::Result.contract_for("test_judge")
    assert_includes contract, "passed|problem|changes_requested|incomplete"
    assert_includes contract, "Never ask the person to check again"
    assert_includes contract, "start or rebuild the test build"
  end

  def test_reviewers_include_reused_builds_in_the_download_list
    %w[reviewer deep_reviewer].each do |role|
      contract = Ghwatch::Result.contract_for(role).split.join(" ")
      assert_includes contract, "every required Actions run ID once in test_build_runs, including already successful runs"
      assert_includes contract, "Never cancel a run you have not seen fail"
      assert_includes contract, "Never write that a build will follow later"
    end
  end

  def test_a_check_left_for_a_person_is_not_listed_as_blocking_and_measurements_wait_for_the_code
    contract = Ghwatch::Result.contract_for("reviewer")
    assert_includes contract, "A check left for a person is not a finding"
    assert_includes contract, "Measure in a round without blocking findings"
    assert_includes contract, "Reuse an earlier round's measurements"
  end

  def test_a_person_is_not_asked_to_build_from_source_when_there_is_a_test_build
    contract = Ghwatch::Result.contract_for("reviewer")
    assert_includes contract, "Commands\nto build it from source are a test subject only for a project without a test build"
    assert_includes contract, "never ask the person to build it themselves"
    assert_includes Ghwatch::Result.contract_for("test_judge"), "A maintainer's instruction on how checks may be asked"
  end
end
