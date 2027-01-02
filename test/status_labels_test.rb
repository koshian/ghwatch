# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class StatusLabelsTest < Minitest::Test
  class Github
    attr_reader :calls
    attr_accessor :fail

    attr_accessor :open, :updated
    attr_reader :since

    def initialize
      @calls = []
      @open = []
      @updated = []
      @since = []
    end

    def open_issues = @open

    def open_items_updated_since(time)
      @since << time
      @updated
    end

    def sync_issue_state_label(number, **options)
      raise "permission denied" if fail

      @calls << [number, options.fetch(:label)]
    end
  end

  def test_state_changes_and_restart_sync_human_waits_and_preserve_active_tasks
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      github = Github.new
      labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}))
      state.status_labels = labels
      task = Ghwatch::Task.for_issue(7, branch: "issue-7", worktree: nil)
      state.save_task(task)
      task.state = "waiting_for_human_input"
      state.save_task(task)
      state.save_task(task)
      assert_equal [[7, "ghwatch:implementing"], [7, "ghwatch:waiting-for-human-input"]], github.calls
      labels.sync_all
      assert_equal [7, "ghwatch:waiting-for-human-input"], github.calls.last

      old = Ghwatch::Task.for_pr(8)
      old.issue_number = 7
      old.state = "done"
      state.save_task(old)
      assert_equal [[7, "ghwatch:waiting-for-human-input"], [8, nil]], github.calls.last(2)
      task.state = "waiting_for_human_test"
      state.save_task(task)
      assert_equal [7, "ghwatch:waiting-for-human-test"], github.calls.last
      task.state = Ghwatch::Task::SPLIT_WAIT
      task.pr_number = 9
      state.save_task(task)
      assert_equal [[7, "ghwatch:waiting-for-split-dependencies"], [9, "ghwatch:waiting-for-split-dependencies"]], github.calls.last(2)
    end
  end

  def test_every_open_issue_shows_why_it_is_or_is_not_worked_on
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      github = Github.new
      labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}))
      state.status_labels = labels
      github.open = [{"number" => 3, "labels" => []}, {"number" => 4, "labels" => [{"name" => "bug"}, {"name" => "ghwatch:untriaged"}]}]
      labels.sync_all
      assert_equal [[3, "ghwatch:untriaged"]], github.calls, "an issue already labelled is not written again"

      state.save_assessment(3, status: "deferred", reason: "waits for #2", comment: nil, signature: "s", at: 100)
      state.save_assessment(4, status: "discussion", reason: "idea", comment: "q", signature: "s", at: 100)
      assert_equal [[3, "ghwatch:deferred"], [4, "ghwatch:needs-discussion"]], github.calls.last(2)

      task = Ghwatch::Task.for_issue(3, branch: "issue-3", worktree: nil)
      task.metadata["state_since"] = 200
      state.save_task(task)
      assert_equal [3, "ghwatch:implementing"], github.calls.last
      task.state = "done"
      state.save_task(task)
      assert_equal [3, "ghwatch:done"], github.calls.last, "the assessment before the task is older"

      state.save_assessment(3, status: "followup", reason: "verify", comment: nil, signature: "t", at: 300)
      assert_equal [3, "ghwatch:followup"], github.calls.last
    end
  end

  def test_only_issues_updated_since_the_last_sync_are_looked_at_besides_open_ones
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      github = Github.new
      state.status_labels = nil
      100.times do |number|
        task = Ghwatch::Task.for_issue(number + 1, branch: "issue-#{number + 1}", worktree: nil)
        task.state = "done"
        state.save_task(task)
      end
      active = Ghwatch::Task.for_issue(200, branch: "issue-200", worktree: nil)
      active.pr_number = 201
      active.state = "waiting_for_review"
      state.save_task(active)
      labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}))
      github.open = [{"number" => 200, "labels" => [{"name" => "ghwatch:waiting-for-review"}]}]
      github.updated = [{"number" => 200, "labels" => [{"name" => "ghwatch:waiting-for-review"}]},
        {"number" => 201, "labels" => [{"name" => "ghwatch:implementing"}]}]

      labels.sync_all
      assert_equal [[201, "ghwatch:waiting-for-review"]], github.calls,
        "only a changed PR is written; the closed issues of finished tasks are never read"
      assert_equal [nil], github.since, "the first sync looks at every open one"

      github.calls.clear
      github.updated = []
      labels.sync_all
      assert_empty github.calls
      assert_in_delta Time.now.to_i - Ghwatch::StatusLabels::SINCE_MARGIN, github.since.last, 5

      # After a restart, an active task's PR not updated since is labelled once.
      restarted = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}))
      restarted.sync_all
      assert_equal [[201, "ghwatch:waiting-for-review"]], github.calls
      refute_nil github.since.last
    end
  end

  def test_permission_failure_does_not_prevent_persistence_and_is_retried
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      github = Github.new
      github.fail = true
      log = StringIO.new
      state.status_labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}), log: Ghwatch::Log.new(log))
      task = Ghwatch::Task.for_issue(7, branch: "issue-7", worktree: nil)
      state.save_task(task)
      assert_equal "implementing", state.task(task.id).state
      assert_includes log.string, "could not sync status label"
      github.fail = false
      state.save_task(task)
      assert_equal [[7, "ghwatch:implementing"]], github.calls
    end
  end

  def test_disabled_sync_does_not_write
    state = Object.new
    github = Github.new
    labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({"github" => {"status_labels" => false}}))
    labels.sync(Ghwatch::Task.for_issue(7, branch: "issue-7", worktree: nil))
    labels.sync_all
    assert_empty github.calls
  end

  def test_pull_requests_carry_their_task_state_until_merged
    Dir.mktmpdir do |directory|
      state = Ghwatch::StateStore.new(File.join(directory, "state.sqlite3"))
      github = Github.new
      state.status_labels = Ghwatch::StatusLabels.new(state: state, github: github, config: Ghwatch::Config.new({}))

      external = Ghwatch::Task.for_pr(8)
      state.save_task(external)
      assert_equal [[8, "ghwatch:waiting-for-review"]], github.calls
      external.metadata["review_only"] = true
      external.metadata["commented_review"] = {"author_changes" => false}
      state.save_task(external)
      assert_equal [[8, "ghwatch:waiting-for-review"]], github.calls
      external.metadata["commented_review"]["author_changes"] = true
      state.save_task(external)
      assert_equal [8, "ghwatch:waiting-for-author"], github.calls.last
      assert_includes Ghwatch::StatusLabels::MANAGED, "ghwatch:waiting-for-author"
      external.metadata.delete("commented_review")
      state.save_task(external)
      assert_equal [8, "ghwatch:waiting-for-review"], github.calls.last

      task = Ghwatch::Task.for_issue(7, branch: "issue-7", worktree: nil)
      state.save_task(task)
      task.pr_number = 9
      task.state = "waiting_for_human_input"
      state.save_task(task)
      assert_equal [[7, "ghwatch:waiting-for-human-input"], [9, "ghwatch:waiting-for-human-input"]], github.calls.last(2)

      task.state = "continuing"
      state.save_task(task)
      assert_equal [9, "ghwatch:changes-requested"], github.calls.last

      # The PR was closed and the task went back to the worker: the old PR is cleared.
      task.pr_number = nil
      task.state = "implementing"
      state.save_task(task)
      assert_equal [[7, "ghwatch:implementing"], [9, nil]], github.calls.last(2)

      task.pr_number = 10
      task.state = "finalizing"
      state.save_task(task)
      assert_equal [10, nil], github.calls.last
    end
  end

  class Api < Ghwatch::Github
    attr_accessor :current, :available
    attr_reader :writes

    def initialize
      super(project: nil, command: nil)
      @writes = []
      @available = []
    end

    def repo_name = "owner/project"

    private

    def gh_api_paginated(path)
      names = path.include?("/issues/") ? current : available
      names.map { |name| {"name" => name} }
    end

    def gh(*args)
      @writes << args
      ""
    end
  end

  def test_api_adds_new_label_and_removes_only_managed_old_labels
    api = Api.new
    api.current = ["bug", "ghwatch:priority", "ghwatch:implementing"]
    api.sync_issue_state_label(7, label: "ghwatch:waiting-for-human-test", managed_labels: Ghwatch::StatusLabels::LABELS.values, color: "d876e3", description: "state")
    assert_equal "label", api.writes[0][0]
    assert_equal ["api", "--method", "POST", "repos/owner/project/issues/7/labels", "-f", "labels[]=ghwatch:waiting-for-human-test"], api.writes[1]
    assert_equal ["api", "--method", "DELETE", "repos/owner/project/issues/7/labels/ghwatch%3Aimplementing"], api.writes[2]
    assert_equal 3, api.writes.length
    api.current = ["bug", "ghwatch:waiting-for-human-test"]
    api.writes.clear
    api.sync_issue_state_label(7, label: "ghwatch:waiting-for-human-test", managed_labels: Ghwatch::StatusLabels::LABELS.values, color: "d876e3", description: "state")
    assert_empty api.writes
  end
end
