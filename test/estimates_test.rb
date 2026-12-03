# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# Triage estimates each issue's size; ghwatch adds up what its work took and,
# once the issue is closed, the finalizer says how big it turned out to be.
class EstimatesTest < Minitest::Test
  class Github
    attr_reader :labels

    def initialize = @labels = []

    def sync_issue_state_label(number, label:, managed_labels:, **) = @labels << [number, label, managed_labels.size]
  end

  def test_sizes_are_kept_on_the_scale_and_compared
    assert_equal 5, Ghwatch::Estimates.size(5)
    assert_equal 7, Ghwatch::Estimates.size("7"), "a number between steps is allowed when torn"
    assert_nil Ghwatch::Estimates.size(0)
    assert_nil Ghwatch::Estimates.size(21)
    assert_nil Ghwatch::Estimates.size("large")
    assert_equal "hit", Ghwatch::Estimates.verdict(5, 5)
    assert_equal "under", Ghwatch::Estimates.verdict(3, 5)
    assert_equal "over", Ghwatch::Estimates.verdict(8, 5)
    assert_nil Ghwatch::Estimates.verdict(nil, 5)
  end

  def test_an_issue_keeps_the_estimate_it_started_with_and_adds_up_every_pr
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      state.start_estimate(7, size: 3, basis: "one dialog", at: 100)
      state.add_effort(7, role: "worker", seconds: 1200, pr_number: 10)
      state.add_effort(7, role: "reviewer", seconds: 600, pr_number: 10)
      state.start_estimate(7, size: 5, basis: "re-estimated", at: 200)
      state.add_effort(7, role: "worker", seconds: 300, pr_number: 11)

      estimate = state.estimate(7)
      assert_equal [3, "one dialog", 100], estimate.values_at(:size, :basis, :started_at)
      assert_equal({"worker" => 1500, "reviewer" => 600}, estimate[:effort]["seconds"])
      assert_equal({"worker" => 2, "reviewer" => 1}, estimate[:effort]["runs"])
      assert_equal [10, 11], estimate[:effort]["pull_requests"]
      summary = Ghwatch::Estimates.summary(estimate)
      assert_includes summary, "Estimated size: 3 (one dialog)"
      assert_includes summary, "worker 25 min in 2 run(s)"
      assert_includes summary, "Pull requests: #10, #11"

      state.add_effort(8, role: "worker", seconds: 60)
      assert_nil state.estimate(8)[:size], "work on an issue started before estimates is still counted"
    end
  end

  def test_closing_the_issue_records_and_labels_the_actual_size
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      state.start_estimate(7, size: 3, basis: "one dialog")
      github = Github.new
      log = StringIO.new
      finalizer = Ghwatch::Actions::Finalizer.new(worktrees: nil, project: nil, config: nil, state: state, github: github,
        roles: nil, context_builder: nil, human_channel: nil, log: Ghwatch::Log.new(log))

      finalizer.send(:record_actual_size, 7, {"actual_size" => 5, "actual_basis" => "two review rounds"})

      estimate = state.estimate(7)
      assert_equal [5, "two review rounds", "under"], estimate.values_at(:actual_size, :actual_basis, :verdict)
      assert_equal [[7, "actual:5", 13], [7, "estimate:under", 3]], github.labels
      assert_includes log.string, "estimated 3, took 5 (under)"

      github.labels.clear
      finalizer.send(:record_actual_size, 9, {"actual_size" => 2})
      assert_equal [[9, "actual:2", 13]], github.labels, "without an estimate there is no verdict"
      finalizer.send(:record_actual_size, 10, {})
      assert_includes log.string, "the finalizer gave no actual size"
    end
  end

  def test_the_finalizer_is_told_the_effort_and_asked_for_the_actual_size
    contract = Ghwatch::Result.contract_for("finalizer")
    assert_includes contract, "\"actual_size\""
    assert_includes contract, "5 takes about half a day"
    context = Ghwatch::ContextBuilder.new(config: OpenStruct.new).finalizer(task: Ghwatch::Task.for_issue(7, branch: "b", worktree: nil),
      issue: {}, pull_request: {}, estimate: {size: 3, basis: "one dialog", effort: {}})
    assert_includes context, "Estimated size: 3 (one dialog)"
  end

  def test_role_runs_report_how_long_they_took
    outcome = Ghwatch::RoleRunner::Outcome.new(success: true, role: "worker", runner: "codex", model: "m", data: {},
      error_kind: nil, error: nil, raw_output: "")
    assert_nil outcome.seconds
    assert_equal 42, outcome.with(seconds: 42).seconds
  end
end
