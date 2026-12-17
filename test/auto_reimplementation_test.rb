# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

class AutoReimplementationTest < Minitest::Test
  PROPOSAL = {
    "status" => "reimplement", "body" => "The PR duplicates input routing.",
    "reason" => "The queue and its lifecycle account for the entire implementation.",
    "evidence" => "The existing dispatcher passed the focus-switch test.",
    "alternative" => "Route the key through the existing dispatcher in the widget.",
    "regression_tests" => "Retain the focus-switch and double-input cases."
  }.freeze

  class Github < Ghwatch::Github
    attr_reader :pr, :source
    attr_accessor :after_label

    def initialize
      super(project: nil, command: nil)
      @source = {"number" => 7, "state" => "OPEN"}
      @pr = {"number" => 9, "state" => "OPEN", "headRefOid" => "tested", "headRefName" => "worker",
             "headRepository" => {"nameWithOwner" => repo_name}, "baseRefName" => default_branch,
             "labels" => [], "comments" => []}
    end

    def repo_name = "owner/repo"
    def default_branch = "main"
    def issue(number) = source.dup
    def pull_request(number) = JSON.parse(JSON.generate(pr))
    def post_issue_comment(number, body, **) = nil

    def post_pr_comment(number, body, kind:, **)
      marker = marker_for(kind)
      pr["comments"] << {"body" => "#{body}\n#{marker}"}
      marker
    end

    def add_issue_label(number, label, **)
      pr["labels"] << label
      after_label&.call
    end

    def remove_issue_label(number, label) = pr["labels"].delete(label)
    def close_pull_request(number) = pr["state"] = "CLOSED"
  end

  def setup
    @github = Github.new
    @pr = @github.pr
    @task = Ghwatch::Task.for_issue(7, branch: "worker", worktree: nil, state: "waiting_for_review")
    @task.pr_number = @task.metadata["worker_pr"] = 9
    @config = OpenStruct.new(retry_after: 60)
    @state = Ghwatch::StateStore.new(":memory:")
    worktrees = Object.new
    def worktrees.shared_review?(task) = false
    def worktrees.prepare_review(task, pr, state:) = "/review"
    def worktrees.end_shared_review(task, trigger:) = false
    def worktrees.record_workspace_changes(task, trigger:) = false
    def worktrees.cleanup_review(task) = nil
    def worktrees.reimplement(task, pr) = "worker-after-9"
    @roles = Object.new
    contexts = @contexts = []
    @roles.define_singleton_method(:run) do |role, context:, **|
      contexts << context
      data = (role == "reviewer") ? {"status" => "deep_review"} : PROPOSAL
      OpenStruct.new(role: role, success?: true, signature: "test", data: data)
    end
    @reviewer = Ghwatch::Actions::Reviewer.new(project: nil, config: @config, state: @state,
      worktrees: worktrees, github: @github, roles: @roles, log: Ghwatch::Log.new(StringIO.new),
      context_builder: Ghwatch::ContextBuilder.new(config: @config), human_channel: nil)
  end

  def test_first_review_can_restart_once_and_uses_the_existing_observer
    @reviewer.run(@task)
    assert_includes @contexts.last, "permits reimplement"
    assert_equal "CLOSED", @pr["state"]
    assert_equal "OPEN", @github.source["state"]
    assert_equal ["ghwatch:reimplement"], @pr["labels"]
    PROPOSAL.except("status").each_value { |text| assert_includes @pr["comments"].first["body"], text }
    snapshot = Ghwatch::TaskSnapshot.capture(task: @task, github: @github)
    events = Ghwatch::Observer.new(github: @github, config: @config).events(@task, snapshot)
    assert_equal "reimplement", @reviewer.send(:machine).react(@task, events)
    assert_equal "implementing", @task.state
    assert_equal 9, @task.metadata["discarded_pr"]

    @task.state = "waiting_for_review"
    @task.pr_number = @task.metadata["worker_pr"] = 10
    @pr.merge!("state" => "OPEN", "number" => 10, "headRefName" => @task.branch, "labels" => [], "comments" => [])
    @reviewer.run(@task)
    assert_includes @contexts.last, "Do not return reimplement"
    assert_equal "OPEN", @pr["state"]
    assert_empty @pr["comments"]
  end

  def test_only_deep_reviewer_with_a_complete_handoff_can_request_a_restart
    assert_raises(Ghwatch::Result::ProtocolError) { Ghwatch::Result.validate_reimplementation("reviewer", PROPOSAL) }
    Ghwatch::Result.validate_reimplementation("deep_reviewer", PROPOSAL)
    (PROPOSAL.keys - ["status"]).each do |field|
      assert_raises(Ghwatch::Result::ProtocolError) do
        Ghwatch::Result.validate_reimplementation("deep_reviewer", PROPOSAL.merge(field => " "))
      end
    end
  end

  def test_review_contracts_offer_different_decisions
    normal = Ghwatch::Result.contract_for("reviewer")
    deep = Ghwatch::Result.contract_for("deep_reviewer")
    assert_includes normal, "Return deep_review promptly"
    refute_includes normal, "|reimplement|"
    assert_includes deep, "|reimplement|"
    assert_includes deep, "Size alone never justifies"
    assert_equal PROPOSAL.keys, Ghwatch::Result.parse(deep).slice(*PROPOSAL.keys).keys
  end

  def test_external_prs_and_protected_or_unrelated_branches_are_left_alone
    original = @pr.dup
    [{"headRepository" => {"nameWithOwner" => "fork/repo"}}, {"headRefName" => "another"},
      {"baseRefName" => "release"}, {"labels" => ["ghwatch:no-merge"]},
      {"labels" => ["ghwatch:hands-off"]}, {"labels" => ["ghwatch:reimplement"]}].each do |change|
      @pr.replace(original.merge(change))
      @reviewer.run(@task)
      assert_equal "OPEN", @pr["state"]
      assert_empty @pr["comments"]
    end
    @pr.replace(original)
    @task.metadata.delete("worker_pr")
    @reviewer.run(@task)
    assert_empty @pr["comments"]
  end

  def test_a_push_during_labelling_cancels_the_close_and_removes_the_label
    @github.after_label = -> { @pr["headRefOid"] = "updated" }
    @reviewer.run(@task)
    assert_equal "OPEN", @pr["state"]
    assert_empty @pr["labels"]
    assert_nil @state.setting("auto_reimplemented:7")
  end

  def test_a_reply_in_addition_to_the_handoff_cancels_the_close
    @github.after_label = -> { @pr["comments"] << {"body" => "Please keep this implementation."} }
    @reviewer.run(@task)
    assert_equal "OPEN", @pr["state"]
    assert_empty @pr["labels"]
  end

  def test_a_changed_issue_cancels_the_close
    @github.after_label = -> { @github.source["state"] = "CLOSED" }
    @reviewer.run(@task)
    assert_equal "OPEN", @pr["state"]
    assert_empty @pr["labels"]
  end

  def test_a_failed_close_leaves_no_merge_blocking_label_on_an_open_pr
    def @github.close_pull_request(number) = raise("timeout")
    assert_raises(RuntimeError) { @reviewer.run(@task) }
    assert_empty @pr["labels"]
  end

  def test_a_timeout_after_github_closed_the_pr_preserves_the_restart
    def @github.close_pull_request(number)
      super
      raise "timeout"
    end
    assert_raises(RuntimeError) { @reviewer.run(@task) }
    assert_equal ["ghwatch:reimplement"], @pr["labels"]
    assert_equal "9", @state.setting("auto_reimplemented:7")
  end
end
