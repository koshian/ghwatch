# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

class StatusTest < Minitest::Test
  def test_recent_writes_exclude_old_runs_and_show_measurement_coverage
    Dir.mktmpdir do |dir|
      state = Ghwatch::StateStore.new(File.join(dir, "state.sqlite3"))
      now = Time.now.to_i
      state.record_agent_run(started_at: now - 100_000, seconds: 5, write_bytes: 99_000_000_000)
      state.record_agent_run(started_at: now - 90_000, seconds: 4000, write_bytes: 5_000_000_000, cancelled_write_bytes: 120_000_000)
      state.record_agent_run(started_at: now, seconds: 0)
      io = StringIO.new
      Ghwatch::Status.new(state: state, io: io).print
      assert_includes io.string, "1/2 runs measured"
      assert_includes io.string, "5.00 GB written, 0.12 GB cancelled"
    end
  end

  def test_shows_errors_workspace_changes_and_discussions
    task = Ghwatch::Task.for_issue(132, branch: "b", worktree: nil)
    task.state = "waiting_for_review"
    task.pr_number = 166
    task.last_error = "reserved review workspace already exists: /x/review-pr-166\nmore"
    task.metadata["workspace_changes"] = [{"at" => "2026-10-06T00:00:00Z", "trigger" => "at ghwatch startup",
                                           "files" => [" D .github/a.yml", " D .github/b.yml", " D .github/c.yml", " D .github/d.yml"]}]
    done = Ghwatch::Task.for_issue(1, branch: "c", worktree: nil)
    done.state = "done"
    done.last_error = "old"
    state = OpenStruct.new(tasks: [task, done], assessments: {1 => {status: "discussion", reason: "loose idea"}})
    io = StringIO.new
    Ghwatch::Status.new(state: state, io: io).print
    assert_includes io.string, "error: reserved review workspace already exists: /x/review-pr-166"
    assert_includes io.string, "review workspace changed at ghwatch startup at 2026-10-06T00:00:00Z: " \
      "D .github/a.yml, D .github/b.yml, D .github/c.yml (+1 more)"
    refute_includes io.string, "error: old"
    assert_match(/#1\s+discussion loose idea/, io.string)
  end
end
