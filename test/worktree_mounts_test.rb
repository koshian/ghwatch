# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"
require "tmpdir"

# A GUI test session leaves gvfs's FUSE mount inside a worktree; once its
# daemon is gone every lstat there fails, and the task could never be cleaned
# up. Mounts inside a worktree are detached before it is removed.
class WorktreeMountsTest < Minitest::Test
  class Command
    attr_reader :runs

    def initialize(fusermount: true)
      @fusermount = fusermount
      @runs = []
    end

    def run(*args, **)
      @runs << args
      ok = (args.first == "fusermount") ? @fusermount : false
      Ghwatch::Command::Result.new(argv: args, stdout: "", stderr: "", exit_code: ok ? 0 : 1, timed_out: false)
    end
  end

  def manager(command)
    Ghwatch::WorktreeManager.new(project: OpenStruct.new(root: Pathname("/repo")), config: nil, github: nil,
      command: command, log: Ghwatch::Log.new(StringIO.new))
  end

  def with_mounts(lines)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "mounts")
      File.write(file, lines.join("\n") + "\n")
      yield file
    end
  end

  def test_mounts_inside_a_worktree_are_detached_deepest_first
    command = Command.new
    with_mounts([
      "gvfsd-fuse /run/user/1000/gvfs fuse.gvfsd-fuse rw 0 0",
      "gvfsd-fuse /repo/.worktrees/issue-1/target/tmp/a/run/gvfs fuse.gvfsd-fuse rw 0 0",
      "gvfsd-fuse /repo/.worktrees/issue-1/target/tmp/my\\040dir/run/gvfs fuse.gvfsd-fuse rw 0 0",
      "tmpfs /repo/.worktrees/issue-1/target tmpfs rw 0 0",
      "gvfsd-fuse /repo/.worktrees/issue-10/run/gvfs fuse.gvfsd-fuse rw 0 0"
    ]) do |mounts|
      manager(command).send(:unmount_inside, Pathname("/repo/.worktrees/issue-1"), mounts: mounts)
    end
    assert_equal [
      ["fusermount", "-uz", "/repo/.worktrees/issue-1/target/tmp/my dir/run/gvfs"],
      ["fusermount", "-uz", "/repo/.worktrees/issue-1/target/tmp/a/run/gvfs"],
      ["fusermount", "-uz", "/repo/.worktrees/issue-1/target"]
    ], command.runs
  end

  def test_nothing_is_removed_across_a_mount_that_cannot_be_detached
    command = Command.new(fusermount: false)
    with_mounts(["tmpfs /repo/.worktrees/issue-1/target tmpfs rw 0 0"]) do |mounts|
      error = assert_raises(RuntimeError) do
        manager(command).send(:unmount_inside, Pathname("/repo/.worktrees/issue-1"), mounts: mounts)
      end
      assert_includes error.message, "could not unmount /repo/.worktrees/issue-1/target"
    end
    assert_equal %w[fusermount umount], command.runs.map(&:first)
  end
end
