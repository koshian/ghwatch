# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "ostruct"

class GithubPrTest < Minitest::Test
  class Github < Ghwatch::Github
    def closing_issues_references(number) = []

    def issue_comments(number) = []

    def repo_name = "koshian/cayenchat"

    private

    def gh_api_paginated(path) = []
  end

  def fetch(payload)
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(
      argv: [], stdout: JSON.generate(payload), stderr: "", exit_code: 0, timed_out: false
    )
    command.expect(:run, result) do |*args, **options|
      args.first(5) == ["gh", "pr", "view", "164", "--json"] &&
        args.fetch(5).split(",").include?("headRepositoryOwner")
    end
    github = Github.new(project: OpenStruct.new(root: "."), command: command)
    pull_request = github.pull_request(164)
    command.verify
    pull_request
  end

  def test_cli_head_repository_is_normalized_using_owner_login
    pull_request = fetch(
      "number" => 164,
      "headRepository" => {"id" => "repository-id", "name" => "cayenchat"},
      "headRepositoryOwner" => {"name" => "Display Name", "login" => "koshian"}
    )
    assert_equal "koshian/cayenchat", pull_request.dig("headRepository", "nameWithOwner")
  end

  def test_fork_head_repository_uses_its_owner
    pull_request = fetch(
      "headRepository" => {"name" => "fork"},
      "headRepositoryOwner" => {"login" => "contributor"}
    )
    assert_equal "contributor/fork", pull_request.dig("headRepository", "nameWithOwner")
  end

  def test_deleted_head_repository_is_not_replaced_with_base_repository
    pull_request = fetch("headRepository" => nil, "headRepositoryOwner" => nil)
    assert_nil pull_request["headRepository"]
  end

  def test_ready_checks_for_new_commits_and_conversion_back_to_draft
    pr = {"state" => "OPEN", "isDraft" => true, "headRefOid" => "abc", "timelineItems" => {"nodes" => []}}
    command = Minitest::Mock.new
    github = Github.new(project: OpenStruct.new(root: "."), command: command)
    [pr.merge("headRefOid" => "other"), pr.merge("timelineItems" => {"nodes" => [{"__typename" => "ConvertToDraftEvent"}]}), pr].each do |item|
      result = Ghwatch::Command::Result.new(argv: [], stdout: JSON.generate(data: {repository: {pullRequest: item}}),
        stderr: "", exit_code: 0, timed_out: false)
      command.expect(:run, result) do |*args, **options|
        args.first(3) == ["gh", "api", "graphql"] && args.last.include?("CONVERT_TO_DRAFT_EVENT")
      end
      command.expect(:run, result) { |*args, **options| args == %w[gh pr ready 164] } if item == pr
      assert_equal item == pr, github.ready_pull_request(164, expected_head: "abc")
    end
    command.verify
  end

  def test_latest_merge_is_read_from_recently_updated_prs
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(
      argv: [], stdout: JSON.generate([{"mergedAt" => "2026-10-09T07:51:13Z"}, {"mergedAt" => "2026-10-08T01:00:00Z"}]),
      stderr: "", exit_code: 0, timed_out: false
    )
    command.expect(:run, result) do |*args, **options|
      args.first(4) == ["gh", "pr", "list", "--state"] && args.each_cons(2).include?(["--search", "sort:updated-desc"])
    end
    github = Github.new(project: OpenStruct.new(root: "."), command: command)
    assert_equal Time.parse("2026-10-09T07:51:13Z").to_i, github.last_merged_at
    command.verify
  end

  def test_a_new_task_does_not_take_the_merged_pr_of_an_earlier_one_on_the_same_branch
    prs = [{"number" => 388, "state" => "MERGED", "createdAt" => "2026-10-14T18:49:39Z"}]
    command = Object.new
    command.define_singleton_method(:run) do |*args, **options|
      Ghwatch::Command::Result.new(argv: args, stdout: JSON.generate(prs), stderr: "", exit_code: 0, timed_out: false)
    end
    github = Github.new(project: OpenStruct.new(root: "."), command: command)
    assert_equal 388, github.pull_request_for_branch("ghwatch/issue-387")["number"]
    assert_nil github.pull_request_for_branch("ghwatch/issue-387", since: Time.parse("2026-10-15T02:38:00Z").to_i)

    prs.unshift({"number" => 395, "state" => "OPEN", "createdAt" => "2026-10-15T03:00:00Z"})
    assert_equal 395, github.pull_request_for_branch("ghwatch/issue-387", since: Time.parse("2026-10-15T02:38:00Z").to_i)["number"]
  end

  def reference(payload)
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(argv: [], stdout: JSON.generate(payload), stderr: "", exit_code: 0, timed_out: false)
    command.expect(:run, result) { |*args, **options| args == ["gh", "api", "repos/koshian/cayenchat/issues/7"] }
    Github.new(project: OpenStruct.new(root: "."), command: command).reference(7)
  end

  def test_a_reference_tells_merged_prs_and_how_an_issue_was_closed
    assert_equal [5, 6], reference("number" => 7, "state" => "open", "body" => "Depends on: #5, #7\n依存: #6\nSee #8")["dependencies"]
    assert_equal({"number" => 7, "kind" => "pull_request", "title" => "PR", "state" => "merged", "closedAt" => "2026-10-11T00:53:48Z"},
      reference("title" => "PR", "state" => "closed", "closed_at" => "2026-10-11T00:53:49Z",
        "pull_request" => {"merged_at" => "2026-10-11T00:53:48Z"}))
    assert_equal({"number" => 7, "kind" => "pull_request", "title" => "PR", "state" => "closed", "closedAt" => "2026-10-12T00:00:00Z"},
      reference("title" => "PR", "state" => "closed", "closed_at" => "2026-10-12T00:00:00Z", "pull_request" => {"merged_at" => nil}))
    assert_equal({"number" => 7, "kind" => "issue", "title" => "Issue", "state" => "closed", "closedAs" => "completed",
                  "closedAt" => "2026-10-13T00:00:00Z"},
      reference("title" => "Issue", "state" => "closed", "state_reason" => "completed", "closed_at" => "2026-10-13T00:00:00Z"))
    assert_equal({"number" => 7, "kind" => "issue", "title" => "Issue", "state" => "open"},
      reference("title" => "Issue", "state" => "open", "state_reason" => "reopened", "closed_at" => "2026-10-13T00:00:00Z"))
  end
end
