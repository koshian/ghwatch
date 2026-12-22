# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "ostruct"
require "stringio"

# With parallel_review, reviews run on a lane of their own while the worker
# runs, and the look at GitHub leaves alone a task another thread acts on.
class LanesTest < Minitest::Test
  class State
    attr_reader :tasks

    def initialize(tasks) = @tasks = tasks

    def save_task(task) = task

    def task(id) = tasks.find { |task| task.id == id }
  end

  class Github
    def issue(number) = {"number" => number, "state" => "OPEN", "comments" => []}

    def issue_signature(issue) = "issue"

    def pull_request(number) = {"number" => number, "state" => "OPEN", "headRefOid" => "head", "comments" => []}

    def pr_signature(pr) = "pr"

    def review_signature(pr) = "review"

    def pull_request_for_branch(branch, since: nil) = nil
  end

  def setup
    @issue = Ghwatch::Task.for_issue(1, branch: "issue-1", worktree: nil)
    @review = Ghwatch::Task.for_issue(2, branch: "issue-2", worktree: nil)
    @review.pr_number = 20
    @review.state = "waiting_for_review"
    @review.retry_at = Time.now.to_i
    @events = Queue.new
    @release = Queue.new
    events = @events
    release = @release
    worker = Object.new
    worker.define_singleton_method(:run) do |task|
      events << [:worker_started, task.id]
      release.pop
      task.transition_to("waiting_for_human_input")
    end
    reviewer = Object.new
    reviewer.define_singleton_method(:run) do |task|
      events << [:reviewed, task.id]
      task.transition_to("waiting_for_human_test")
    end
    @locks = Ghwatch::TaskLocks.new
    @state = State.new([@issue, @review])
    @engine = Ghwatch::TaskEngine.new(
      state: @state, github: Github.new, human_channel: nil, worker_action: worker,
      reviewer_action: reviewer, finalizer_action: nil, config: OpenStruct.new(retry_after: 60),
      log: Ghwatch::Log.new(StringIO.new), locks: @locks
    )
  end

  def test_a_review_runs_while_the_worker_is_busy
    worker = Ghwatch::Lane.new(name: :worker, task_engine: @engine, log: Ghwatch::Log.new(StringIO.new))
    review = Ghwatch::Lane.new(name: :review, task_engine: @engine, log: Ghwatch::Log.new(StringIO.new))
    worker.start
    assert_equal [:worker_started, "issue-1"], @events.pop(timeout: 5)
    assert worker.busy?

    review.start
    assert_equal [:reviewed, "issue-2"], @events.pop(timeout: 5), "the review does not wait for the worker"
    assert_equal "waiting_for_human_test", @review.state

    @release << true
    [worker, review].each(&:stop)
    [worker, review].each(&:join)
    assert_equal "waiting_for_human_input", @issue.state
  end

  def test_each_lane_runs_only_its_own_states
    assert_equal 1, @engine.run_due(lane: :review)
    assert_equal [:reviewed, "issue-2"], @events.pop(timeout: 1)
    assert_equal "implementing", @issue.state
    refute @engine.due?(lane: :review)
    assert @engine.due?(lane: :worker)
  end

  def test_a_failure_checking_for_more_work_is_logged_and_the_lane_can_resume
    %i[due? next_retry_at].each_with_index do |check, i|
      out = StringIO.new
      lane = Ghwatch::Lane.new(name: :review, task_engine: @engine, log: Ghwatch::Log.new(out))
      @review.state = "waiting_for_review"
      @review.retry_at = Time.now.to_i
      @engine.stub(check, ->(**) { raise Errno::ENOSPC }) do
        assert lane.start.join(5)
      end
      assert_equal [:reviewed, "issue-2"], @events.pop(timeout: 1)
      refute lane.busy?
      assert_includes out.string, "review lane failed: Errno::ENOSPC"

      other = Ghwatch::Task.for_pr(21 + i)
      other.retry_at = Time.now.to_i
      @state.tasks << other
      lane.start
      assert_equal [:reviewed, other.id], @events.pop(timeout: 5), out.string
      assert_includes out.string, "review lane exited unexpectedly; restarting"
      assert @events.empty?, "the completed review was not replayed"
    ensure
      lane.stop
      lane.join
    end
  end

  def test_an_unexpected_exit_during_work_does_not_leave_the_lane_busy_or_restart_in_a_loop
    engine = Object.new
    def engine.run_due(**) = Thread.exit
    lane = Ghwatch::Lane.new(name: :worker, task_engine: engine, log: Ghwatch::Log.new(StringIO.new))
    assert lane.start.join(5)
    refute lane.busy?
    Process.stub(:clock_gettime, 100) do
      assert lane.start.join(5)
      assert_nil lane.start
    end
    Process.stub(:clock_gettime, 100 + Ghwatch::Lane::IDLE_CHECK) do
      assert lane.start.join(5)
    end
    lane.stop
    assert_nil lane.start
  end

  def test_a_long_poll_checks_the_lanes_without_polling_github_or_waking_a_busy_worker
    lane = Ghwatch::Lane.new(name: :worker, task_engine: @engine, log: Ghwatch::Log.new(StringIO.new))
    lane.start
    assert_equal [:worker_started, "issue-1"], @events.pop(timeout: 5)
    scheduler = Ghwatch::Scheduler.new(task_engine: @engine, review_intake: nil, issue_triage: nil,
      config: nil, github: nil, log: Ghwatch::Log.new(StringIO.new))
    checks = []
    review = Object.new
    review.define_singleton_method(:start) { checks << :review }
    waits = []
    select = ->(_, _, _, seconds) {
      waits << seconds
      waits.size == 2
    }
    IO.stub(:select, select) { scheduler.send(:wait, 600, lanes: [lane, review]) }
    assert_equal [60, 60], waits
    assert_equal [:review], checks
    assert lane.busy?
    assert @events.empty?
  ensure
    lane.stop
    @release << true
    lane.join
  end

  def test_looking_at_github_leaves_a_task_another_thread_acts_on
    held = Queue.new
    done = Queue.new
    holder = Thread.new do
      @locks.synchronize(@review.id) do
        held << true
        done.pop
      end
    end
    held.pop
    looked_at = []
    capture = ->(task:, github:) do
      looked_at << task.id
      raise "stop here"
    end
    Ghwatch::TaskSnapshot.stub(:capture, capture) { @engine.reconcile_all }
    done << true
    holder.join
    assert_equal ["issue-1"], looked_at
  end

  def test_the_scheduler_looks_at_github_while_the_lanes_run_and_waits_for_them_to_stop
    looks = Queue.new
    engine = Object.new
    engine.define_singleton_method(:audit_review_workspaces) { |trigger:| nil }
    engine.define_singleton_method(:reconcile_all) { looks << :reconcile }
    engine.define_singleton_method(:run_due) { |**options| 0 }
    engine.define_singleton_method(:due?) { |lane:| false }
    engine.define_singleton_method(:next_retry_at) { |lane: nil| nil }
    intake = Object.new
    intake.define_singleton_method(:discover) {}
    triage = Object.new
    triage.define_singleton_method(:run) { looks << :triage }
    config = OpenStruct.new(parallel_review?: true, poll_interval: 60, reload_if_changed!: false)
    scheduler = Ghwatch::Scheduler.new(task_engine: engine, review_intake: intake, issue_triage: triage, config: config,
      github: OpenStruct.new(repo_name: "o/r"), log: Ghwatch::Log.new(StringIO.new))
    scheduler.define_singleton_method(:trap_signals) {}
    runner = Thread.new { scheduler.run }
    assert_equal [:reconcile, :triage].sort, [looks.pop(timeout: 5), looks.pop(timeout: 5)].sort

    scheduler.instance_variable_set(:@running, false)
    scheduler.instance_variable_get(:@wakeup_writer).write(".")
    assert runner.join(5), "the scheduler stops once the lanes have"
  end

  def test_a_pr_the_worker_opened_but_has_not_saved_is_not_taken_for_someone_elses
    github = OpenStruct.new(open_pull_requests: [{"number" => 776, "headRefName" => "issue-1"}, {"number" => 777, "headRefName" => "other"}])
    def github.pull_request(number) = {"number" => number}
    def github.pr_signature(pull_request) = "sig"
    def github.viewer_login = "koshian"
    state = State.new([@issue, @review])
    saved = []
    state.define_singleton_method(:task_for_pr) { |number| nil }
    state.define_singleton_method(:save_task) { |task| saved << task.pr_number }
    Ghwatch::ReviewIntake.new(config: OpenStruct.new(review_all_open_prs?: true), state: state, github: github,
      log: Ghwatch::Log.new(StringIO.new)).discover
    assert_equal [777], saved
  end

  def test_work_done_on_the_review_lane_has_the_worker_lane_triage_soon
    triaged = []
    triage = Object.new
    triage.define_singleton_method(:run) { triaged << :run }
    scheduler = Ghwatch::Scheduler.new(task_engine: nil, review_intake: nil, issue_triage: triage,
      config: OpenStruct.new(poll_interval: 600), github: nil, log: Ghwatch::Log.new(StringIO.new))
    scheduler.send(:triage_after, 0)
    scheduler.send(:triage_after, 0)
    assert_equal 1, triaged.size, "an idle worker lane triages once a poll"

    woken = []
    worker = Object.new
    worker.define_singleton_method(:wake) { woken << :wake }
    scheduler.send(:triage_soon, 1, worker)
    assert_equal [:wake], woken
    scheduler.send(:triage_after, 0)
    assert_equal 2, triaged.size, "a finalized merge is triaged without waiting out the poll"
    scheduler.send(:triage_after, 0)
    assert_equal 2, triaged.size
  end

  def test_when_both_lanes_have_nothing_left_what_they_wait_for_is_logged
    out = StringIO.new
    now = Time.now
    merge = Ghwatch::Task.for_issue(826, branch: "b", worktree: nil)
    merge.state = "ready_to_merge"
    merge.retry_at = (now + 120).to_i
    build = Ghwatch::Task.for_issue(795, branch: "c", worktree: nil)
    build.state = "waiting_for_test_build"
    build.metadata["test_build"] = {"check_at" => (now + 1200).to_i}
    person = Ghwatch::Task.for_issue(338, branch: "d", worktree: nil)
    person.state = "waiting_for_human_test"
    person.retry_at = (now - 3600).to_i
    @engine.instance_variable_set(:@state, State.new([merge, build, person]))
    scheduler = Ghwatch::Scheduler.new(task_engine: @engine, review_intake: nil, issue_triage: nil,
      config: OpenStruct.new(poll_interval: 600), github: nil, log: Ghwatch::Log.new(out))
    scheduler.instance_variable_set(:@next_check_at, now + 600)
    busy = OpenStruct.new(busy?: true)
    idle = OpenStruct.new(busy?: false)

    scheduler.send(:report_idle, [busy, idle])
    assert_empty out.string, "nothing is said while a lane still works"
    scheduler.send(:report_idle, [idle, idle])
    at = ->(seconds) { Time.at((now + seconds).to_i).strftime("%H:%M") }
    assert_includes out.string, "idle; next: issue-826 ready to merge #{at[120]}, GitHub #{at[600]}, issue-795 test build #{at[1200]}\n"
  end

  def test_the_looks_while_agents_run_check_every_label_once_a_poll
    engine = Object.new
    engine.define_singleton_method(:reconcile_all) {}
    intake = Object.new
    intake.define_singleton_method(:discover) {}
    labels = Object.new
    syncs = []
    labels.define_singleton_method(:sync_all) { syncs << :all }
    config = OpenStruct.new(poll_interval: 600, reload_if_changed!: false)
    scheduler = Ghwatch::Scheduler.new(task_engine: engine, review_intake: intake, issue_triage: nil, config: config,
      github: nil, status_labels: labels, log: Ghwatch::Log.new(StringIO.new))
    3.times { scheduler.send(:look_at_github) }
    assert_equal 1, syncs.size

    scheduler.instance_variable_set(:@labels_synced_at, Time.now - 600)
    scheduler.send(:look_at_github)
    assert_equal 2, syncs.size
  end
end
