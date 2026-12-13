# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# A project's instructions may tell agents to make a worktree of their own;
# the triage, run from the repository root, made dozens. What they made goes
# once they are done, unless it may be someone's or holds work.
class AgentWorktreesTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("ghwatch-agent-worktrees")
    @root = Pathname(@directory).join("repository")
    @processes = Pathname(@directory).join("proc").tap(&:mkpath)
    @command = Ghwatch::Command.new
    git("init", "--bare", Pathname(@directory).join("origin.git").to_s, chdir: @directory)
    git("init", "-b", "master", @root.to_s, chdir: @directory)
    git("-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "--allow-empty", "-m", "Base")
    git("remote", "add", "origin", Pathname(@directory).join("origin.git").to_s)
    git("push", "-q", "origin", "master")
    git("fetch", "-q", "origin")
    @manager = Ghwatch::WorktreeManager.new(
      project: Ghwatch::Project.new(root: @root, git_dir: @root.join(".git")),
      config: OpenStruct.new(worktree_root: ".worktrees"), github: nil,
      command: @command, log: Ghwatch::Log.new(StringIO.new), processes: @processes.to_s
    )
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def git(*args, chdir: @root)
    result = @command.run("git", *args, chdir: chdir)
    raise result.text unless result.success?

    result.stdout
  end

  def path(name) = @root.join(".worktrees", name)

  def add(name, *args)
    git("worktree", "add", "-q", *args, path(name).to_s, "origin/master")
    path(name)
  end

  def test_what_an_agent_made_goes_once_it_is_done
    manual = add("by-hand", "--detach")
    @manager.watch_agent_run(@root) do
      add("triage-scratch", "--detach").join("target").tap(&:mkpath)
      add("triage-branch", "-b", "triage/1")
      add("issue-5", "--detach")
      git("-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "--allow-empty", "-m", "Work",
        chdir: add("with-commit", "--detach"))
      add("with-file", "--detach").join("notes.txt").write("draft\n")
      busy = add("busy", "--detach")
      @processes.join("42").mkpath
      File.symlink(busy.join("src").to_s, @processes.join("42/cwd").to_s)
    end

    refute path("triage-scratch").exist?
    refute path("triage-branch").exist?
    refute_includes git("branch"), "triage/1"
    assert path("issue-5").exist?, "ghwatch's own worktrees are its to remove"
    assert path("with-commit").exist?, "a commit on no remote branch is work"
    assert path("with-file").exist?, "changes are work"
    assert path("busy").exist?, "a process works in it"
    assert manual.exist?, "what was there before is not the agent's"
  end

  def test_a_worktree_stays_while_a_run_that_saw_it_appear_is_going
    @manager.watch_agent_run(@root) do
      @manager.watch_agent_run(@root) { add("scratch", "--detach") }
      assert path("scratch").exist?, "the other run may be using it"
    end
    refute path("scratch").exist?
  end

  def test_runs_in_a_task_worktree_are_not_watched
    task = add("issue-6", "--detach")
    @manager.watch_agent_run(task) { add("scratch", "--detach") }
    assert path("scratch").exist?
  end
end
