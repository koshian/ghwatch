# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# An issue that turns out larger than one PR while it is worked on: the
# worker or the reviewer says so, and the splitter decides what the work
# under way keeps.
class SplitDuringWorkTest < Minitest::Test
  class Github < Ghwatch::Github
    attr_reader :comments, :closed
    attr_accessor :states

    def initialize
      super(project: nil, command: nil)
      @comments = []
      @closed = []
      @states = {}
    end

    def review_signature(pr) = "review"

    def post_pr_comment(number, body, kind:, model_signature: nil) = @comments << [number, kind]

    def post_issue_comment(number, body, kind:, model_signature: nil) = @comments << [number, kind]

    def close_issue(number, **) = @closed << number

    def reference(number) = {"number" => number, "state" => @states.fetch(number, "open"), "closedAs" => "completed"}
  end

  class State
    attr_accessor :estimates

    def initialize = @estimates = {}

    def save_task(task) = task

    def estimate(number) = @estimates[number]
  end

  def setup
    @github = Github.new
    @state = State.new
    @config = OpenStruct.new(retry_after: 60, human_language: "en", file_found_issues?: false, close_issue_after_merge?: true)
    @options = {project: nil, config: @config, state: @state, github: @github, roles: nil, context_builder: nil,
                human_channel: nil, log: Ghwatch::Log.new(StringIO.new)}
    @task = Ghwatch::Task.for_issue(4, branch: "b", worktree: nil)
    @task.pr_number = 5
  end

  def outcome(data) = OpenStruct.new(data: data, signature: "codex")

  def test_the_reviewer_sends_its_own_issue_to_the_splitter_with_the_review_posted
    @task.state = "waiting_for_review"
    reviewer = Ghwatch::Actions::Reviewer.new(**@options)
    reviewer.send(:apply_result, @task, {"headRefOid" => "h"},
      outcome({"status" => "split", "body" => "The cache is a part of its own.", "reason" => "two areas"}))
    assert_equal ["splitting", "waiting_for_review", "two areas"], [@task.state, *@task.metadata.values_at("split_resume", "split_reason")]
    assert_equal [[5, "review-split"]], @github.comments
  end

  def test_a_pr_ghwatch_only_reviews_is_not_split
    @task.state = "waiting_for_review"
    @task.metadata["review_only"] = true
    Ghwatch::Actions::Reviewer.new(**@options).send(:apply_result, @task, {"headRefOid" => "h"},
      outcome({"status" => "split", "body" => "Too large."}))
    assert_equal "waiting_for_review", @task.state
    assert_equal [[5, "review-comment"]], @github.comments
  end

  def test_the_worker_asks_for_a_split_and_is_told_when_the_work_overran
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, **@options)
    @task.state = "implementing"
    worker.send(:apply_result, @task, outcome({"status" => "needs_split", "reason" => "three screens"}))
    assert_equal ["splitting", "implementing", "three screens"], [@task.state, *@task.metadata.values_at("split_resume", "split_reason")]

    assert_nil worker.send(:split_note, @task)
    @state.estimates[4] = {size: 3, effort: {"seconds" => {"worker" => 4 * 3600, "reviewer" => 3600}}}
    assert_includes worker.send(:split_note, @task), "Agents have spent 5.0 hours on this issue, more than a developer would " \
      "for its estimated size 3 (about 3 hours). Time alone does not justify a split. Prefer finishing this PR."
    @task.metadata["split_declined"] = "One screen."
    assert_includes worker.send(:split_note, @task), "Do not return needs_split again"
    assert_includes Ghwatch::Result.contract_for("worker"), "needs_split"
    assert_includes Ghwatch::Result.contract_for("reviewer"), "|split|"
  end

  def test_the_issue_is_not_closed_with_its_own_pr_while_its_parts_are_open
    finalizer = Ghwatch::Actions::Finalizer.new(worktrees: nil, **@options)
    plan = {"body" => "- [ ] #20\n- [ ] #21\n\n<!-- ghwatch:split-plan:x -->"}
    snapshot = OpenStruct.new(issue: {"number" => 4, "state" => "OPEN", "comments" => [plan]})
    @github.states[20] = "closed"
    finalizer.send(:complete, @task, snapshot, outcome({}), {"comment" => "Kept part done."})
    assert_empty @github.closed
    assert_equal [[4, "completion"]], @github.comments

    @github.states[21] = "closed"
    finalizer.send(:complete, @task, snapshot, outcome({}), {"comment" => "All done.", "actual_size" => 3})
    assert_equal [4], @github.closed
  end

  def test_finalizing_a_second_split_requires_confirmation_of_every_parts_completion
    plans = [20, 21].map { |n| {"body" => "- [ ] ##{n}\n<!-- ghwatch:split-plan:#{n} -->"} }
    snapshot = OpenStruct.new(issue: {"number" => 4, "state" => "OPEN", "comments" => plans})
    finalizer = Ghwatch::Actions::Finalizer.new(worktrees: nil, **@options)
    @github.states[21] = "closed"
    finalizer.send(:complete, @task, snapshot, outcome({}), {})
    assert_empty @github.closed
    def @github.reference(number)
      raise "unavailable" if number == 20

      super
    end
    finalizer.send(:complete, @task, snapshot, outcome({}), {})
    assert_empty @github.closed
  end
end
