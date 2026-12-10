# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"
require "tmpdir"

# GitHub sorts merged PRs into the sections of its generated release notes by
# label, as the repository's .github/release.yml says. ghwatch labels issues
# in triage, carries the label to the PR and has the reviewer correct it;
# a label a person put stays.
class ReleaseCategoriesTest < Minitest::Test
  RELEASE_YML = <<~YAML
    changelog:
      exclude:
        labels: [ignore-for-release]
      categories:
        - title: New Features
          labels: [feature]
        - title: Bug Fixes
          labels: [bug, regression]
        - title: Internal
          labels: [internal, "ghwatch:done"]
        - title: Other Changes
          labels: ["*"]
  YAML

  class Github < Ghwatch::Github
    attr_accessor :files, :items
    attr_reader :reads, :comments

    def initialize
      super(project: nil, command: nil)
      @files = {".github/release.yml" => RELEASE_YML}
      @items = Hash.new { |hash, number| hash[number] = [] }
      @reads = 0
      @comments = []
    end

    def default_branch_file(path)
      @reads += 1
      @files[path]
    end

    def repository_labels = [{"name" => "bug", "description" => "Something isn't working"}, {"name" => "feature", "description" => nil}]

    def labels_of(number) = @items[number].dup

    def add_issue_label(number, label, color:, description:) = (@items[number] << label unless @items[number].include?(label))

    def remove_issue_label(number, label) = @items[number].delete(label)

    def review_signature(pr) = "review"

    def post_pr_comment(number, body, kind:, model_signature: nil) = @comments << [number, kind]
  end

  def setup
    @directory = Dir.mktmpdir
    @state = Ghwatch::StateStore.new(File.join(@directory, "state.sqlite3"))
    @github = Github.new
    @now = 1_000
    @categories = Ghwatch::ReleaseCategories.new(github: @github, state: @state, log: Ghwatch::Log.new(StringIO.new),
      clock: -> { @now })
  end

  def teardown = FileUtils.rm_rf(@directory)

  def test_the_categories_are_the_repositorys_own_without_the_catch_all_or_ghwatchs_labels
    assert_equal [
      {"label" => "feature", "section" => "New Features", "description" => ""},
      {"label" => "bug", "section" => "Bug Fixes", "description" => "Something isn't working"},
      {"label" => "regression", "section" => "Bug Fixes", "description" => ""},
      {"label" => "internal", "section" => "Internal", "description" => ""}
    ], @categories.list
    @categories.list
    assert_equal 1, @github.reads, "read once in a while, not each time"

    @github.files = {".github/release.yaml" => "changelog:\n  categories:\n    - title: Fixes\n      labels: [fix]\n"}
    @now += Ghwatch::ReleaseCategories::REFRESH
    assert_equal ["fix"], @categories.labels
  end

  def test_a_repository_without_release_categories_gets_no_labels
    @github.files = {}
    refute @categories.enabled?
    assert_nil @categories.apply(3, "bug")
    assert_empty @github.items[3]
    assert_equal "", Ghwatch::ContextBuilder.new(config: nil).send(:release_categories, @categories.list, :triage)
  end

  def test_ghwatch_corrects_its_own_label_but_keeps_a_persons
    assert_equal "feature", @categories.apply(3, "feature")
    assert_equal "bug", @categories.apply(3, "bug")
    assert_equal ["bug"], @github.items[3], "ghwatch's earlier label gives way"
    assert_nil @categories.apply(3, "support"), "not one of the repository's categories"

    @github.items[4] = ["feature", "help wanted"]
    assert_equal "feature", @categories.apply(4, "bug"), "a person put feature"
    assert_equal ["feature", "help wanted"], @github.items[4]

    @github.items[3] << "regression"
    assert_equal "regression", @categories.apply(3, "bug"), "a person added regression beside ghwatch's bug"
    assert_equal ["regression"], @github.items[3]
  end

  def test_a_new_pr_takes_its_issues_label_as_whoever_put_it
    worker = Ghwatch::Actions::Worker.new(worktrees: nil, command: nil, project: nil, config: OpenStruct.new, state: @state,
      github: @github, roles: nil, context_builder: nil, human_channel: nil, log: Ghwatch::Log.new(StringIO.new),
      categories: @categories)
    task = Ghwatch::Task.for_issue(3, branch: "b", worktree: nil)
    task.pr_number = 10
    @categories.apply(3, "feature")
    worker.send(:carry_category, task)
    assert_equal ["feature"], @github.items[10]
    @categories.apply(10, "bug")
    assert_equal ["bug"], @github.items[10], "carried by ghwatch, so the review may correct it"
    worker.send(:carry_category, task)
    assert_equal ["bug"], @github.items[10], "a PR with a category keeps it when handed to review again"

    @github.items[5] = ["bug"]
    task = Ghwatch::Task.for_issue(5, branch: "b", worktree: nil)
    task.pr_number = 11
    worker.send(:carry_category, task)
    @categories.apply(11, "internal")
    assert_equal ["bug"], @github.items[11], "a person labelled the issue, so the PR's label is theirs too"
  end

  def test_the_reviewer_labels_the_pr_for_what_it_changes
    reviewer = Ghwatch::Actions::Reviewer.new(project: nil, config: OpenStruct.new(retry_after: 60), state: @state,
      github: @github, roles: nil, context_builder: nil, human_channel: nil, log: Ghwatch::Log.new(StringIO.new),
      categories: @categories)
    task = Ghwatch::Task.for_pr(12)
    task.metadata["review_only"] = true
    reviewer.send(:apply_result, task, {"headRefOid" => "h"},
      OpenStruct.new(data: {"status" => "split", "body" => "Fine.", "category" => "internal"}, signature: "codex"))
    assert_equal ["internal"], @github.items[12]
  end

  def test_roles_are_told_the_categories_and_what_to_do_with_them
    builder = Ghwatch::ContextBuilder.new(config: OpenStruct.new)
    task = Ghwatch::Task.for_issue(3, branch: "b", worktree: nil)
    list = @categories.list
    assert_includes builder.triage(candidates: [], previous_assessments: {}, categories: list), "- bug (section \"Bug Fixes\"): Something isn't working"
    assert_includes builder.worker(task: task, issue: nil, pull_request: nil, categories: list), "The PR title is a line of the release notes"
    assert_includes builder.reviewer(task: task, issue: nil, pull_request: {"headRefOid" => "h"}, categories: list),
      "Give category: the label that fits what this PR actually changes"
    assert_includes builder.triage(candidates: [], previous_assessments: {}, categories: list), "When none of them fits, give null"
    refute_includes builder.worker(task: task, issue: nil, pull_request: nil), "Release note categories"
    %w[triage reviewer splitter].each { |role| assert_includes Ghwatch::Result.contract_for(role), "\"category\"" }
  end
end
