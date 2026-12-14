# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# A build in a task worktree takes tens of gigabytes. It goes once nothing
# builds there again, and directories Git forgot do not stay.
class IdleBuildTest < Minitest::Test
  class Worktrees
    attr_reader :released, :leftovers_in_use

    def initialize = @released = []
    def remove_leftovers(in_use) = @leftovers_in_use = in_use
    def cleanup_review(task) = task.metadata.delete("review_worktree")

    def release_build_outputs(task, why:)
      @released << task.state
      true
    end
  end

  class State
    def initialize(tasks) = @tasks = tasks
    def tasks = @tasks
    def task(id) = @tasks.find { |task| task.id == id }
    def save_task(task) = task
  end

  def setup
    @task = Ghwatch::Task.for_issue(1, branch: "ghwatch/issue-1", worktree: "/w/issue-1", state: "waiting_for_review")
    @worktrees = Worktrees.new
    @engine = Ghwatch::TaskEngine.new(
      state: State.new([@task]), github: nil, human_channel: Object.new, worker_action: nil, reviewer_action: nil,
      finalizer_action: nil, config: Ghwatch::Config.new({}), worktrees: @worktrees, machine: Object.new,
      observer: Object.new, log: Ghwatch::Log.new(StringIO.new)
    )
  end

  def test_the_build_goes_once_the_pr_is_approved_and_again_after_new_work
    @engine.send(:release_idle_build, @task)
    assert_empty @worktrees.released, "the reviewer uses the worker's build"

    @task.state = "ready_to_merge"
    @task.metadata["review_worktree"] = "/w/review-pr-2"
    @engine.send(:release_idle_build, @task)
    @engine.send(:release_idle_build, @task)
    @task.state = "finalizing"
    @engine.send(:release_idle_build, @task)
    assert_equal %w[ready_to_merge], @worktrees.released
    refute @task.metadata.key?("review_worktree")

    @task.state = "changes_requested"
    @engine.send(:release_idle_build, @task)
    @task.state = "ready_to_merge"
    @engine.send(:release_idle_build, @task)
    assert_equal %w[ready_to_merge ready_to_merge], @worktrees.released
  end

  def test_leftovers_are_looked_for_with_the_worktrees_tasks_use
    @task.metadata["review_worktree"] = "/w/review-pr-2"
    @engine.remove_leftover_worktrees
    assert_equal %w[/w/issue-1 /w/review-pr-2], @worktrees.leftovers_in_use
  end
end

class LeftoverWorktreeTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("ghwatch-leftovers")
    @root = Pathname(@directory)
    @command = Ghwatch::Command.new
    run_git("init", "-b", "master")
    run_git("-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "--allow-empty", "-m", "Base")
    @manager = Ghwatch::WorktreeManager.new(
      project: Ghwatch::Project.new(root: @root, git_dir: @root.join(".git")),
      config: OpenStruct.new(worktree_root: ".worktrees"), github: nil,
      command: @command, log: Ghwatch::Log.new(StringIO.new)
    )
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def run_git(*args)
    result = @command.run("git", *args, chdir: @root)
    raise result.text unless result.success?
  end

  def forgotten(name)
    path = @root.join(".worktrees", name)
    run_git("worktree", "add", "--detach", path.to_s)
    FileUtils.rm_rf(@root.join(".git/worktrees", name))
    path.join("target").mkpath
    path
  end

  def test_directories_git_forgot_are_removed_unless_a_task_uses_them
    gone = forgotten("issue-7")
    used = forgotten("issue-8")
    review = forgotten("review-pr-9")
    other = @root.join(".worktrees/issue-10").tap(&:mkpath)
    other.join(".git").write("gitdir: /elsewhere/.git/worktrees/other\n")
    notes = @root.join(".worktrees/issue-14").tap(&:mkpath)
    notes.join("notes.txt").write("someone else's\n")
    @root.join(".git/info/exclude").write("target/\n")
    halfway = forgotten("issue-13")
    halfway.children.reject { |child| child.basename.to_s == "target" }.each { |child| FileUtils.rm_rf(child) }
    named = forgotten("issue-11-investigate")
    live = @root.join(".worktrees/issue-12")
    run_git("worktree", "add", "--detach", live.to_s)

    @manager.remove_leftovers([used.to_s])
    refute gone.exist?
    refute review.exist?
    assert used.exist?
    assert other.exist?, "another repository's worktree is kept"
    refute halfway.exist?, "what a removal that stopped halfway left goes"
    assert notes.exist?, "files the repository does not ignore are kept"
    assert named.exist?, "only ghwatch's own names are looked at"
    assert live.exist?
  end
end
