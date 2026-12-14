# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# Problems a reviewer finds outside what the PR causes are filed as issues
# instead of blocking the PR or getting lost in the review.
class FoundIssuesTest < Minitest::Test
  class Github < Ghwatch::Github
    attr_reader :comments, :created
    attr_accessor :open_titles

    def initialize
      super(project: nil, command: nil)
      @comments = []
      @created = []
      @open_titles = {}
    end

    def repo_name = "o/r"

    def reference(number) = {"kind" => "issue", "state" => "open"}

    def rerun_failed_checks(pr) = true

    def review_signature(pr) = "review"

    def post_pr_comment(number, body, kind:, model_signature: nil) = @comments << body

    def open_issue_titled(title) = @open_titles[title] && {"number" => @open_titles[title], "title" => title}

    def create_issue(title, body, kind:, model_signature: nil)
      @created << [title, body, kind]
      100 + @created.size
    end
  end

  def setup
    @github = Github.new
    @config = OpenStruct.new(retry_after: 60, file_found_issues?: true, human_language: "en")
    @reviewer = Ghwatch::Actions::Reviewer.new(project: nil, config: @config, state: Struct.new(:x) {
      def save_task(task) = task
      def task_for_issue(number) = nil
    }.new,
      github: @github, roles: nil, context_builder: nil, human_channel: nil, log: Ghwatch::Log.new(StringIO.new))
    @task = Ghwatch::Task.for_issue(4, branch: "b", worktree: nil)
    @task.pr_number = 5
    @task.state = "waiting_for_review"
  end

  def review(new_issues)
    data = {"status" => "merge", "body" => "Looks good.", "new_issues" => new_issues}
    @reviewer.send(:apply_result, @task, {"headRefOid" => "h"}, OpenStruct.new(data: data, signature: "codex"))
  end

  def test_found_problems_are_filed_once_and_linked_in_the_review
    @github.open_titles["Settings are lost when the file cannot be written"] = 77
    review([{"title" => "Saving credentials blocks the UI thread", "body" => "Steps: ..."},
      {"title" => "Settings are lost when the file cannot be written", "body" => "Steps: ..."}])

    assert_equal [["Saving credentials blocks the UI thread", "Steps: ...\n\nFound while reviewing PR #5.", "found-issue"]], @github.created
    assert_includes @github.comments.last, "Filed as separate issues:\n- #101 Saving credentials blocks the UI thread\n" \
      "- #77 Settings are lost when the file cannot be written"
    assert_equal "ready_to_merge", @task.state

    @task.state = "waiting_for_review"
    review([{"title" => "Saving credentials blocks the UI thread", "body" => "Steps again"}])
    assert_equal 1, @github.created.size, "a later round links the issue it already filed"
    assert_includes @github.comments.last, "- #101 Saving credentials blocks the UI thread"
  end

  def ci_review(status, **data)
    @config[:reviewer_requires_green_checks?] = true
    @config.checks_poll_interval = 60
    pr = {"headRefOid" => "h", "statusCheckRollup" => [{"name" => "CI", "conclusion" => "FAILURE"}]}
    outcome = OpenStruct.new(role: "deep_reviewer", data: data.merge("status" => status), signature: "codex")
    @reviewer.send(:apply_result, @task, pr, outcome)
  end

  def test_dependency_and_other_findings_are_filed_once_and_linked
    blocker = {"title" => "Audit fails", "body" => "On the base branch"}
    other = {"title" => "Missing message", "body" => "Steps"}
    ci_review("waiting_for_dependency", "body" => "Blocked", "dependency" => blocker, "new_issues" => [blocker, other])
    assert_equal ["Audit fails", "Missing message"], @github.created.map(&:first)
    assert_equal 101, @task.metadata.dig("ci_dependency", "number")
    assert_equal "waiting_for_dependency", @task.state
    assert_includes @github.comments.last, "#102 Missing message"
    assert_includes @github.comments.last, "https://github.com/o/r/issues/101"
  end

  def test_early_returns_file_findings_without_posting_a_review_or_approving
    %w[retry merge rerun_checks].each_with_index do |status, index|
      issue = {"title" => "Finding #{index}", "body" => "Steps"}
      ci_review(status, "new_issues" => [issue])
      assert_equal index + 1, @github.created.size
      assert_equal((status == "rerun_checks") ? "ready_to_merge" : "waiting_for_review", @task.state)
    end
    assert_empty @github.comments
  end

  def test_nothing_is_filed_when_turned_off
    @config[:file_found_issues?] = false
    review([{"title" => "Saving credentials blocks the UI thread", "body" => "Steps: ..."}])
    assert_empty @github.created
    assert_equal "Looks good.", @github.comments.last
  end

  def test_a_filed_issue_is_not_a_maintainer_decision_for_triage
    issue = {"number" => 101, "title" => "t", "authorAssociation" => "OWNER",
             "body" => "Steps\n\n<!-- ghwatch:found-issue:abc -->"}
    compact = Ghwatch::ContextBuilder.new(config: @config).send(:compact_issue, issue)
    assert_equal false, compact["authorIsMaintainer"]
    assert compact["filedByGhwatch"]
  end
end
