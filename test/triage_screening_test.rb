# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

class TriageScreeningTest < Minitest::Test
  class Github
    attr_accessor :issues, :merged_at, :closed_at
    attr_reader :read

    def initialize(issues)
      @issues = issues.to_h { |issue| [issue["number"], issue] }
      @merged_at = nil
      @read = []
    end

    def open_issues = @issues.values.map { |issue| issue.slice("number", "updatedAt", "body", "labels") }

    def issue(number)
      @read << number
      @issues.fetch(number)
    end

    def issue_content_signature(issue) = "#{issue["number"]}:#{issue["body"]}"

    def open_pull_requests = [{"number" => 172, "title" => "Start at login"}]

    def last_merged_at = @merged_at

    def last_closed_issue_at = @closed_at

    def reference(number)
      state, closed_as = if closed[number]
        ["closed", (closed[number] == true) ? "completed" : closed[number]]
      else
        ["open", nil]
      end
      {"number" => number, "kind" => "issue", "state" => state, "closedAs" => closed_as}.compact
    end

    def closed = @closed ||= {}

    def closed_issues = @closed_issues ||= []

    def close_issue(number, **)
      closed_issues << number
      closed[number] = true
      issues.delete(number)
    end

    def labels = @labels ||= []

    def sync_issue_state_label(number, label:, **) = labels << [number, label]

    def comments = @comments ||= []

    def post_issue_comment(number, body, **) = comments << [number, body]
  end

  class State
    attr_reader :started
    attr_accessor :tasks

    def initialize
      @assessments = {}
      @started = []
      @tasks = []
    end

    def assessment(number) = @assessments[number]

    def save_assessment(number, status:, reason:, comment:, signature:, at: Time.now.to_i, issue_updated_at: nil,
      size: nil, size_basis: nil, wait_for: nil)
      previous = @assessments[number] || {}
      @assessments[number] = {status: status, reason: reason, comment: comment, wait_for: wait_for,
                              issue_signature: signature, issue_updated_at: issue_updated_at, updated_at: at,
                              size: size || previous[:size], size_basis: size ? size_basis : previous[:size_basis]}
    end

    def start_estimate(number, size:, basis:) = (@estimates ||= {})[number] ||= {size: size, basis: basis}

    def estimate(number) = (@estimates ||= {})[number]

    def touch_assessment(number, signature:, issue_updated_at:)
      @assessments[number].merge!(issue_signature: signature, issue_updated_at: issue_updated_at)
    end

    def backdate(number, seconds) = @assessments[number][:updated_at] -= seconds

    def active = @active ||= []

    def task_for_issue(number) = active.include?(number) ? Ghwatch::Task.for_issue(number, branch: "b", worktree: nil) : nil

    def save_task(task)
      (@states ||= {})[task.issue_number] = task.state
      @started << task.issue_number
    end

    def task_state(number) = @states[number]

    # Kept only by a test that sets it to a hash.
    attr_accessor :settings

    def set_setting(key, value) = settings && (settings[key] = value)

    def setting(key) = settings&.fetch(key, nil)
  end

  class Roles
    attr_reader :calls, :contexts, :cwd

    def initialize(&decide)
      @decide = decide
      @calls = []
      @contexts = []
    end

    def run(role, context:, cwd:)
      @cwd = cwd
      @contexts << context
      numbers = context.scan(/"number": (\d+)/).flatten.map(&:to_i).uniq
      @calls << numbers
      data = @decide.call(numbers)
      OpenStruct.new(success?: true, data: data, signature: "llm")
    end
  end

  class Client
    attr_reader :calls, :states, :questions

    def initialize(answers) = (@answers = answers) && (@calls = []) && (@states = []) && (@questions = [])

    def evaluate(state:, questions:)
      number = state.dig("issue", "number")
      @calls << number
      @states << state
      @questions << questions.keys
      raise Ghwatch::Jev::Error, "HTTP 529: overloaded" if @answers[number] == :error
      return {"model" => "jev-1.14.0", "answers" => @answers[number]} if @answers[number].is_a?(Hash)

      choice, confidence = @answers.fetch(number)
      {"model" => "jev-1.13.0", "answers" => {"status" => {"type" => "choice", "choice" => choice, "confidence" => confidence}}}
    end
  end

  def setup
    @github = Github.new([issue(1), issue(2), issue(3)])
    @state = State.new
    @log = StringIO.new
    @config = Ghwatch::Config.new(TomlRB.load_file(File.expand_path("../lib/ghwatch/default_config.toml", __dir__)).merge(
      "triage" => {"reassess_after" => "1d", "screening" => {"enabled" => true, "min_confidence" => 0.8}}
    ))
    @worktrees = Object.new
    def @worktrees.prepare_triage = "/w/ghwatch-triage"
    def @worktrees.prepare(number) = ["ghwatch/issue-#{number}", "/w/#{number}"]
  end

  def issue(number, body: "body") = {"number" => number, "title" => "Issue #{number}", "body" => body, "comments" => []}

  def triage(roles, client, categories: nil)
    screening = Ghwatch::IssueScreening.new(config: @config, log: Ghwatch::Log.new(@log), client: client)
    Ghwatch::IssueTriage.new(project: OpenStruct.new(root: "."), config: @config, state: @state, github: @github,
      roles: roles, worktrees: @worktrees, context_builder: Ghwatch::ContextBuilder.new(config: @config),
      log: Ghwatch::Log.new(@log), screening: screening, categories: categories)
  end

  def assessed(numbers, status: "deferred")
    {"selected_issues" => [], "assessments" => numbers.map { |number| {"issue" => number, "status" => status, "reason" => "llm"} }}
  end

  def test_only_unsettled_issues_reach_the_llm_and_unchanged_ones_are_not_judged_again
    client = Client.new(1 => ["followup", 0.93], 2 => ["deferred", 0.5], 3 => ["ready", 0.99])
    roles = Roles.new { |numbers| assessed(numbers) }
    triage(roles, client).run
    assert_equal [1, 2, 3], client.calls
    assert_equal [[2, 3]], roles.calls
    assert_equal "/w/ghwatch-triage", roles.cwd
    assert_equal "settled by jev-1.13.0 screening", @state.assessment(1)[:reason]

    triage(roles, client).run
    assert_equal [1, 2, 3], client.calls, "unchanged issues must not be screened again"
    assert_equal [[2, 3]], roles.calls

    @github.issues[2] = issue(2, body: "edited")
    triage(roles, client).run
    assert_equal [1, 2, 3, 2], client.calls
    assert_equal [[2, 3], [2]], roles.calls
  end

  def test_unavailable_checkout_leaves_the_issue_for_the_next_poll
    client = Client.new(1 => ["followup", 0.93], 2 => ["deferred", 0.5], 3 => ["skip", 0.99])
    roles = Roles.new { |numbers| assessed(numbers) }
    triage = triage(roles, client)
    @worktrees.stub(:prepare_triage, nil) { triage.run }
    assert_empty roles.calls
    assert_nil @state.assessment(2)
    triage.run
    assert_equal [[2]], roles.calls
  end

  def test_deferred_issues_are_judged_again_after_a_merge_or_when_stale
    client = Client.new(1 => ["deferred", 0.95], 2 => ["skip", 0.95], 3 => ["followup", 0.95])
    roles = Roles.new { |numbers| assessed(numbers) }
    triage(roles, client).run
    assert_equal [1, 2, 3], client.calls

    @state.backdate(1, 10)
    @github.merged_at = Time.now.to_i - 5
    triage(roles, client).run
    assert_equal [1, 2, 3, 1], client.calls, "only the deferred issue waits on a merge"

    @state.backdate(2, 2 * 86_400)
    triage(roles, client).run
    assert_equal [1, 2, 3, 1, 2], client.calls
  end

  # Put off to 1.3.0 and screened as deferred since; once ghwatch works on
  # 1.3.0, the LLM judges it again, told which milestones are worked on.
  def test_issues_are_judged_again_by_the_llm_when_the_active_milestones_change
    @state.settings = {}
    @github.issues = {1 => issue(1).merge("milestone" => {"title" => "1.3.0"})}
    client = Client.new(1 => ["deferred", 0.95])
    roles = Roles.new { |numbers| assessed(numbers) }
    @config = Ghwatch::Config.new(@config.data.merge("triage" => @config.data["triage"].merge("active_milestones" => ["1.2.0", "1.3.0"])))
    triage(roles, client).run
    assert_equal 1, roles.calls.size, "the first judgement goes to the LLM"
    assert_includes roles.contexts.last, "ghwatch now works on the milestone(s) 1.2.0, 1.3.0"
    assert_includes roles.contexts.last, "\"milestone\": \"1.3.0\""

    @state.settings["active_milestones_changed_at"] -= 100
    @state.backdate(1, 10)
    @github.merged_at = Time.now.to_i - 5
    triage(roles, client).run
    assert_equal [1, 1], client.calls, "screening keeps it deferred"
    assert_equal 1, roles.calls.size

    @state.backdate(1, 10)
    @github.merged_at = nil
    @config = Ghwatch::Config.new(@config.data.merge("triage" => @config.data["triage"].merge("active_milestones" => ["1.3.0"])))
    triage(roles, client).run
    assert_equal 2, roles.calls.size, "judged before the change: the LLM judges it again"
    assert_equal [1, 1], client.calls
    assert_includes roles.contexts.last, "put it off to 1.3.0 is no reason to defer it now"

    triage(roles, client).run
    assert_equal 2, roles.calls.size, "judged since the change: it stands"
  end

  def test_one_triage_sees_merges_made_after_its_earlier_runs
    client = Client.new(1 => ["deferred", 0.95], 2 => ["skip", 0.95], 3 => ["followup", 0.95])
    roles = Roles.new { |numbers| assessed(numbers) }
    running = triage(roles, client)
    running.run
    @state.backdate(1, 10)
    running.run
    assert_equal [1, 2, 3], client.calls

    @github.merged_at = Time.now.to_i - 5
    running.run
    assert_equal [1, 2, 3, 1], client.calls
  end

  def test_a_merge_while_triage_was_running_is_not_missed
    client = Client.new(1 => ["deferred", 0.95], 2 => ["deferred", 0.95], 3 => ["deferred", 0.95])
    roles = Roles.new { |numbers| assessed(numbers) }
    github = @github
    # The PR merges after triage began but before its answer is saved.
    github.define_singleton_method(:open_pull_requests) do
      github.merged_at = Time.now.to_i
      [{"number" => 172, "title" => "Start at login"}]
    end
    triage(roles, client).run
    assert_operator @state.assessment(1)[:updated_at], :<=, github.merged_at
    triage(roles, client).run
    assert_equal [1, 2, 3, 1, 2, 3], client.calls
  end

  def test_triage_estimates_the_size_labels_it_and_has_a_13_split_first
    client = Client.new(1 => ["ready", 0.99], 2 => ["ready", 0.99], 3 => ["ready", 0.99])
    roles = Roles.new do |numbers|
      {"assessments" => [
        {"issue" => 1, "status" => "ready", "reason" => "clear", "size" => 3, "size_basis" => "one dialog"},
        {"issue" => 2, "status" => "ready", "reason" => "clear", "size" => 13, "size_basis" => "four areas"},
        {"issue" => 3, "status" => "ready", "reason" => "clear", "size" => 40}
      ]}
    end
    triage(roles, client).tap { |t| def t.available_worker_slots = 3 }.run

    assert_equal [3, "one dialog"], @state.assessment(1).values_at(:size, :size_basis)
    assert_equal "split", @state.assessment(2)[:status], "a 13 is split before work"
    assert_nil @state.assessment(3)[:size], "a size off the scale is not kept"
    assert_equal [[1, "size:3"], [2, "size:13"]], @github.labels
    assert_empty @github.comments, "triage does not propose the parts"
    assert_equal [1, 2, 3], @state.started
    assert_equal ["implementing", "splitting"], [@state.task_state(1), @state.task_state(2)]
    assert_equal({size: 3, basis: "one dialog"}, @state.estimate(1))
  end

  def test_a_child_needs_an_estimate_below_13_and_starts_with_the_worker_even_after_a_previous_pr
    [1, 2].each do |n|
      @github.issues[n] = issue(n, body: "Parent: #4\n<!-- ghwatch:split-part:#{n} -->")
    end
    @state.start_estimate(2, size: 8, basis: "one part")
    @state.estimate(2)[:effort] = {"pull_requests" => [30]}
    roles = Roles.new do
      {"assessments" => [
        {"issue" => 1, "status" => "ready", "size" => 13},
        {"issue" => 2, "status" => "split", "size" => 8},
        {"issue" => 3, "status" => "ready", "size" => 8}
      ]}
    end
    client = Client.new((1..3).to_h { |n| [n, ["ready", 0.5]] })
    triage(roles, client).tap { |t| def t.available_worker_slots = 3 }.run
    assert_nil @state.assessment(1)
    refute_includes @state.started, 1
    refute_includes @github.labels, [1, "size:13"]
    [2, 3].each do |n|
      assert_equal "ready", @state.assessment(n)[:status]
      assert_equal "implementing", @state.task_state(n)
    end
  end

  def test_size_13_label_invalidates_cached_ready_work_and_children_are_reestimated
    @github.issues = {1 => issue(1), 2 => issue(2, body: "Parent: #4\n<!-- ghwatch:split-part:x -->")}
    @github.issues.each do |number, item|
      item["labels"] = [{"name" => "size:13"}]
      @state.save_assessment(number, status: "ready", reason: "clear", comment: nil,
        signature: @github.issue_content_signature(item), size: 5)
    end
    roles = Roles.new do
      {"assessments" => [{"issue" => 1, "status" => "ready"}, {"issue" => 2, "status" => "ready", "size" => 5}]}
    end
    triage(roles, Client.new(1 => ["ready", 0.5], 2 => ["ready", 0.5])).tap { |t| def t.available_worker_slots = 2 }.run
    assert_equal "splitting", @state.task_state(1)
    assert_equal 13, @state.estimate(1)[:size]
    assert_equal "implementing", @state.task_state(2)
    assert_includes @github.labels, [2, "size:5"]
  end

  def test_a_previous_split_still_blocks_closure_after_the_newest_part_finishes
    plans = [5, 6].map { |n| {"body" => "- [ ] ##{n}\n<!-- ghwatch:split-plan:#{n} -->"} }
    @github.issues = {1 => issue(1).merge("comments" => plans)}
    @github.closed[6] = true
    roles = Roles.new { assessed([1], status: "close") }
    runner = triage(roles, Client.new(1 => ["close", 0.5]))
    runner.run
    assert_empty @github.closed_issues
    @github.closed[5] = true
    @github.closed_at = Time.now.to_i
    runner.run
    assert_equal [1], @github.closed_issues
  end

  def test_a_split_issue_waits_for_its_parts_and_a_part_for_what_it_depends_on
    plan = {"body" => "split\n\n- [ ] #5 (size 3)\n- [ ] #6 (size 5, after #5)\n\n<!-- ghwatch:split-plan:x -->"}
    @github.issues[1] = issue(1).merge("comments" => [plan])
    @github.issues[2] = issue(2, body: "part two\n\nParent: #1 (part 2 of 2)\nDepends on: #5\n\n<!-- ghwatch:split-part:y -->")
    @github.issues[3] = issue(3, body: "part\n\n親 Issue: #1 (1/2)\n依存: #6\n\n<!-- ghwatch:split-part:z -->")
    @github.closed[6] = true
    client = Client.new(1 => ["ready", 0.5], 2 => ["ready", 0.5], 3 => ["ready", 0.5])
    roles = Roles.new do |numbers|
      {"assessments" => numbers.map { |number| {"issue" => number, "status" => "ready", "reason" => "clear", "size" => 3} }}
    end
    triage(roles, client).tap { |t| def t.available_worker_slots = 3 }.run

    assert_equal "deferred", @state.assessment(1)[:status], "the plan's #5 is open"
    assert_includes @state.assessment(1)[:reason], "waits for #5"
    assert_equal "deferred", @state.assessment(2)[:status], "it depends on #5"
    assert_equal "ready", @state.assessment(3)[:status], "#6 is closed"
    assert_equal [3], @state.started
  end

  def test_closing_a_split_refreshes_its_cached_state_for_a_sibling_in_the_same_run
    tracker = {"body" => "- [ ] #2\n- [ ] #3\n<!-- ghwatch:split-plan:x -->"}
    nested = {"body" => "- [ ] #4\n<!-- ghwatch:split-plan:y -->"}
    child = issue(3, body: "親 Issue: [#1](url) (2/2)\n依存: [#2](url)\n<!-- ghwatch:split-part:z -->")
    @github.issues = {1 => issue(1).merge("comments" => [tracker]), 2 => issue(2).merge("comments" => [nested]), 3 => child}
    @github.closed[4] = true
    @state.save_assessment(3, status: "deferred", reason: "#2 open", comment: nil, signature: "old")
    client = Client.new(1 => ["followup", 0.99], 3 => ["deferred", 0.99])
    roles = Roles.new { assessed([3], status: "ready") }
    triage(roles, client).run

    assert_equal [2], @github.closed_issues
    assert_equal [1], client.calls
    candidate = JSON.parse(roles.contexts.first[/Candidates:\n(.*)\z/m, 1]).first
    assert_equal 3, candidate["number"]
    assert_equal "closed", candidate["referenced"].find { |item| item["number"] == 2 }["state"]
    assert_equal [3], @state.started
  end

  def test_a_review_finding_is_reassessed_when_its_pr_merges
    @github.issues = {3 => issue(3, body: "Depends on: #5\n<!-- ghwatch:found-issue:x -->").merge("updatedAt" => "same")}
    state = "open"
    @github.define_singleton_method(:reference) { |n| {"number" => n, "kind" => "pull_request", "state" => state} }
    roles = Roles.new { assessed([3], status: "ready") }
    runner = triage(roles, Client.new(3 => ["ready", 0.5]))
    runner.run
    assert_equal "deferred", @state.assessment(3)[:status]
    assert_empty @state.started
    state = "merged"
    runner.run
    assert_equal [3], @state.started
  end

  def test_completed_dependencies_break_an_old_cached_wait_only_once
    child = issue(3, body: "Parent: #1\nDepends on: #2\n<!-- ghwatch:split-part:z -->").merge("updatedAt" => "same")
    @github.issues = {3 => child}
    @github.closed[2] = true
    @state.save_assessment(3, status: "deferred", reason: "#2 open", comment: nil,
      signature: @github.issue_content_signature(child), issue_updated_at: "same")
    client = Client.new(3 => ["deferred", 0.99])
    roles = Roles.new { assessed([3]) }
    runner = triage(roles, client)
    2.times { runner.run }

    assert_empty client.calls
    assert_equal 1, roles.calls.size
    assert_equal "llm", @state.assessment(3)[:reason]
    assert_empty @state.started, "the LLM can still identify another reason to wait"
  end

  def test_screening_can_keep_a_wait_until_the_last_dependency_closes
    child = issue(3, body: "Parent: #1\nDepends on: #2, #4\n<!-- ghwatch:split-part:z -->").merge("updatedAt" => "same")
    @github.issues = {2 => issue(2), 3 => child}
    @github.closed[4] = true
    @state.save_assessment(3, status: "deferred", reason: "#2 open", comment: nil, signature: "old")
    client = Client.new(2 => ["skip", 0.99], 3 => ["deferred", 0.99])
    roles = Roles.new { assessed([3], status: "ready") }
    runner = triage(roles, client)
    2.times { runner.run }
    assert_equal [2, 3], client.calls
    assert_empty roles.calls
    assert_empty @state.started

    @github.close_issue(2)
    runner.run
    assert_equal [2, 3], client.calls
    assert_equal [3], @state.started
  end

  def test_a_dependency_closed_by_the_llm_expires_the_wait_it_judged_while_open
    child = issue(3, body: "Parent: #1\nDepends on: #2\n<!-- ghwatch:split-part:z -->").merge("updatedAt" => "same")
    @github.issues = {2 => issue(2, body: "Tracking #4"), 3 => child}
    @github.closed[4] = true
    client = Client.new(2 => ["close", 0.99], 3 => ["deferred", 0.99])
    roles = Roles.new do
      if @github.closed[2]
        assessed([3], status: "ready")
      else
        {"assessments" => [{"issue" => 2, "status" => "close", "reason" => "done", "comment" => "Done."},
          {"issue" => 3, "status" => "deferred", "reason" => "#2 open"}]}
      end
    end
    runner = triage(roles, client)
    runner.run
    assert_equal [2], @github.closed_issues
    assert_empty @state.started
    runner.run
    assert_equal [3], @state.started
  end

  def test_a_part_that_needs_the_kept_work_waits_for_the_parents_task
    @github.issues = {2 => issue(2, body: "rest\n\n親 Issue: #1 (1/1)\n依存: #1\n\n<!-- ghwatch:split-part:y -->")}
    @state.active << 1
    client = Client.new(2 => ["ready", 0.5])
    roles = Roles.new { {"assessments" => [{"issue" => 2, "status" => "ready", "reason" => "clear", "size" => 2}]} }
    triage(roles, client).run
    assert_equal "deferred", @state.assessment(2)[:status], "#1's own work is still under way"

    @state.active.clear
    triage(roles, client).run
    assert_equal "ready", @state.assessment(2)[:status], "#1 stays open for its parts; its task is what counts"
  end

  def test_completed_parent_work_breaks_a_cached_wait_even_while_the_parent_stays_open
    child = issue(2, body: "親 Issue: #1 (1/2)\n依存: #1\n<!-- ghwatch:split-part:x -->").merge("updatedAt" => "same")
    @github.issues = {2 => child}
    @state.save_assessment(2, status: "deferred", reason: "parent open", comment: nil,
      signature: @github.issue_content_signature(child), issue_updated_at: "same")
    parent = Ghwatch::Task.for_issue(1, branch: "b", worktree: nil, state: "done")
    parent.pr_number = 40
    @state.tasks = [parent]
    def @github.reference(number)
      return super unless number == 40

      {"number" => 40, "state" => merged_at ? "merged" : "closed"}
    end
    client = Client.new(2 => ["deferred", 1.0])
    roles = Roles.new { assessed([2], status: "ready") }
    runner = triage(roles, client)
    runner.run
    assert_empty @state.started, "a closed, unmerged PR does not satisfy the dependency"
    @github.merged_at = 1
    runner.run
    assert_empty client.calls
    assert_includes roles.contexts.last, '"prState": "merged"'
    assert_includes roles.contexts.last, '"pr": 40'
    assert_includes roles.contexts.last, '"state": "open"'
    assert_equal [2], @state.started
  end

  def test_parent_merge_does_not_release_a_sibling_dependency
    @github.issues = {3 => issue(3, body: "Parent: #1 (part 2 of 2)\nDepends on: #1, #2\n<!-- ghwatch:split-part:x -->")}
    parent = Ghwatch::Task.for_issue(1, branch: "b", worktree: nil, state: "done")
    parent.pr_number = 40
    @state.tasks = [parent]
    def @github.reference(number)
      (number == 40) ? {"number" => 40, "state" => "merged"} : super
    end
    roles = Roles.new { assessed([3], status: "ready") }
    triage(roles, Client.new({})).run
    assert_includes @state.assessment(3)[:reason], "waits for #2:"
    assert_empty @state.started
  end

  def test_an_issue_open_again_after_a_pr_of_its_own_goes_to_the_splitter_first
    @github.issues = {1 => issue(1)}
    @state.start_estimate(1, size: 3, basis: "small")
    @state.estimate(1)[:effort] = {"pull_requests" => [40]}
    client = Client.new(1 => ["ready", 0.5])
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "ready", "reason" => "the rest", "size" => 3}]} }
    triage(roles, client).run
    assert_equal "splitting", @state.task_state(1)
  end

  def test_a_split_issue_closes_once_its_parts_are_done
    plan = {"body" => "- [ ] #5\n- [ ] #6\n\n<!-- ghwatch:split-plan:x -->"}
    @github.issues = {1 => issue(1, body: "see #9").merge("comments" => [plan])}
    @github.closed.merge!(5 => true, 6 => true)
    client = Client.new(1 => ["close", 0.5])
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "close", "reason" => "parts done", "comment" => "done"}]} }
    triage(roles, client).run

    assert_equal [1], @github.closed_issues, "#9 is open, but it is not one of the parts"
  end

  # Whatever a model would say: one that read it as ready would redo the parts.
  def test_a_split_issue_whose_parts_are_completed_is_closed_without_asking_a_model
    plan = {"body" => "- [ ] #5\n- [ ] #6\n\n<!-- ghwatch:split-plan:x -->"}
    @github.issues = {1 => issue(1).merge("comments" => [plan])}
    @github.closed.merge!(5 => true, 6 => true)
    client = Client.new(1 => ["ready", 0.9])
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "ready", "reason" => "do it", "size" => 3}]} }
    triage(roles, client).run

    assert_equal [1], @github.closed_issues
    assert_equal "close", @state.assessment(1)[:status]
    assert_empty roles.calls
    assert_empty client.calls
    assert_empty @state.started
  end

  # A part closed as not planned: a person decides whether the issue is done.
  def test_a_split_issue_with_a_part_not_completed_is_never_worked_on_again
    plan = {"body" => "- [ ] #5\n- [ ] #6\n\n<!-- ghwatch:split-plan:x -->"}
    @github.issues = {1 => issue(1).merge("comments" => [plan])}
    @github.closed.merge!(5 => true, 6 => "not_planned")
    client = Client.new(1 => ["ready", 0.5])
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "ready", "reason" => "do the rest", "size" => 3}]} }
    triage(roles, client).run

    assert_empty @github.closed_issues
    assert_equal "deferred", @state.assessment(1)[:status]
    assert_includes @state.assessment(1)[:reason], "split into #5, #6"
    assert_empty @state.started
  end

  class Categories
    attr_reader :applied

    def initialize = @applied = []

    def list = [{"label" => "bug", "section" => "Bug Fixes", "description" => "Something isn't working"}]

    def apply(number, label) = @applied << [number, label]
  end

  # Triage labels the issues with work left for the release notes; one to be
  # closed or skipped makes no change.
  def test_triage_labels_issues_with_work_left_for_the_release_notes
    categories = Categories.new
    client = Client.new(1 => ["ready", 0.5], 2 => ["ready", 0.5], 3 => ["ready", 0.5])
    roles = Roles.new do
      {"assessments" => [{"issue" => 1, "status" => "ready", "reason" => "clear", "size" => 2, "category" => "bug"},
        {"issue" => 2, "status" => "skip", "reason" => "declined", "category" => "bug"},
        {"issue" => 3, "status" => "deferred", "reason" => "later", "size" => 3}]}
    end
    triage(roles, client, categories: categories).run
    assert_includes roles.contexts.first, "- bug (section \"Bug Fixes\"): Something isn't working"
    assert_equal [[1, "bug"]], categories.applied
  end

  def test_ready_issues_start_oldest_first_whoever_the_model_selects
    client = Client.new(5 => ["ready", 0.99], 3 => ["ready", 0.99], 4 => ["ready", 0.99])
    @github.issues = {5 => issue(5)}
    roles = Roles.new { |numbers| {"selected_issues" => numbers.reverse, "assessments" => numbers.map { |n| {"issue" => n, "status" => "ready", "reason" => "clear"} }} }
    triage(roles, client).tap { |t| def t.available_worker_slots = 0 }.run

    @github.issues[3] = issue(3)
    @github.issues[4] = issue(4)
    triage(roles, client).tap { |t| def t.available_worker_slots = 2 }.run
    assert_equal [3, 4], @state.started
  end

  def test_issues_ready_for_longer_start_before_newly_selected_ones
    client = Client.new(1 => ["ready", 0.99], 2 => ["ready", 0.99], 3 => ["ready", 0.99], 4 => ["ready", 0.99])
    @github.issues = {1 => issue(1), 2 => issue(2)}
    roles = Roles.new { |numbers| {"selected_issues" => numbers, "assessments" => numbers.map { |n| {"issue" => n, "status" => "ready", "reason" => "clear"} }} }
    triage(roles, client).tap { |t| def t.available_worker_slots = 0 }.run
    assert_empty @state.started

    @github.issues[3] = issue(3)
    @github.issues[4] = issue(4)
    triage(roles, client).tap { |t| def t.available_worker_slots = 2 }.run
    assert_equal [1, 2], @state.started
  end

  def test_ready_issues_start_at_once_even_if_the_model_does_not_select_them
    client = Client.new(1 => ["ready", 0.99])
    @github.issues = {1 => issue(1)}
    roles = Roles.new { |numbers| {"selected_issues" => [], "assessments" => numbers.map { |n| {"issue" => n, "status" => "ready", "reason" => "clear"} }} }
    triage(roles, client).tap { |t| def t.available_worker_slots = 1 }.run
    assert_equal [1], @state.started
  end

  def test_unchanged_ready_issues_start_when_a_slot_opens
    roles = Roles.new { |numbers| {"selected_issues" => [], "assessments" => numbers.map { |n| {"issue" => n, "status" => "ready", "reason" => "clear"} }} }
    client = Client.new(1 => ["ready", 0.99], 2 => ["ready", 0.99], 3 => ["ready", 0.99])
    [1, 2, 3].each do |number|
      @state.save_assessment(number, status: "ready", reason: "clear", comment: nil, signature: @github.issue_content_signature(issue(number)))
    end
    triage(roles, client).tap { |t| def t.available_worker_slots = 0 }.run
    assert_empty @state.started
    assert_empty roles.calls, "with no worker free, issues are not looked at"

    triage(roles, client).tap { |t| def t.available_worker_slots = 2 }.run
    assert_equal [1, 2], @state.started
    assert_empty roles.calls
    assert_empty client.calls
  end

  def test_a_screening_failure_or_missing_key_sends_every_issue_to_the_llm
    roles = Roles.new { |numbers| assessed(numbers) }
    triage(roles, Client.new(1 => :error)).run
    assert_equal [[1, 2, 3]], roles.calls
    assert_includes @log.string, "screening failed"

    @state = State.new
    Roles.new { |numbers| assessed(numbers) }
    screening = Ghwatch::IssueScreening.new(config: @config, log: Ghwatch::Log.new(@log), env: {})
    assert_empty screening.settle([issue(1)], open_pull_requests: [], previous: {})
    assert_includes @log.string, "TYPESAFE_API_KEY is not set"
  end

  def test_conversations_under_way_are_left_to_the_llm
    @state.save_assessment(1, status: "discussion", reason: "idea", comment: "q", signature: "old")
    client = Client.new(2 => ["skip", 0.99], 3 => ["skip", 0.99])
    roles = Roles.new { |numbers| assessed(numbers, status: "discussion") }
    triage(roles, client).run
    assert_equal [2, 3], client.calls
    assert_equal [[1]], roles.calls
  end

  def hold_answers(decision: 1.0, change: 1.0, changed: false)
    {"decision" => {"choice" => "postponed", "confidence" => decision},
     "change" => {"choice" => changed ? "changed" : "unchanged", "confidence" => change}}
  end

  def use_real_signatures
    github = Ghwatch::Github.new(project: nil, command: nil)
    @github.define_singleton_method(:issue_content_signature) { |item| github.issue_content_signature(item) }
  end

  def test_jev_can_recognize_an_old_discussion_as_a_maintainer_hold
    use_real_signatures
    item = issue(549, body: "x" * 16_000 + "Hold until further notice").merge("authorAssociation" => "OWNER", "updatedAt" => "t1")
    item["comments"] = Array.new(38) { {"author_association" => "OWNER", "body" => "<!-- ghwatch:triage-question:id -->"} }
    @github.issues = {549 => item}
    @state.save_assessment(549, status: "discussion", reason: "idea", comment: "Which approach?",
      signature: @github.issue_content_signature(item), issue_updated_at: "t1")
    @state.backdate(549, 86_401)
    client = Client.new(549 => hold_answers)
    roles = Roles.new { |numbers| assessed(numbers, status: "ready") }
    triage(roles, client).run
    assert_equal [%w[decision change]], client.questions
    assert_equal item["body"], client.states.first.dig("issue", "body")
    assert_empty client.states.first.dig("issue", "comments")
    assert_equal %w[deferred maintainer], @state.assessment(549).values_at(:status, :wait_for)

    @state.backdate(549, 86_401)
    @github.merged_at = Time.now.to_i
    @state.settings = {"active_milestones" => '["previous"]'}
    triage(roles, client).run
    item["updatedAt"] = "t2"
    item["comments"].push({"body" => "Resume", "author_association" => "NONE"},
      {"body" => "Resume", "author_association" => "OWNER", "user" => {"type" => "Bot"}})
    triage(roles, client).run
    assert_empty @github.comments
    assert_empty roles.calls
    assert_empty @state.started

    item["updatedAt"] = "t3"
    item["comments"] << {"body" => "Resume", "author_association" => "MEMBER"}
    triage(roles, client).run
    assert_equal [549], client.calls
    assert_equal [549], @state.started
    assert_nil @state.assessment(549)[:wait_for]
  end

  def test_a_new_hold_requires_both_confidences_and_maintainer_input
    @github.issues = (1..6).to_h { |n| [n, issue(n).merge("authorAssociation" => "OWNER")] }
    @github.issues[5]["authorAssociation"] = "NONE"
    @github.issues[5]["comments"] << {"body" => "<!-- ghwatch:triage-question:id -->", "author_association" => "OWNER"}
    @github.issues[6]["body"] = "x" * 61_000
    client = Client.new(1 => hold_answers(decision: 0.8, change: 0.8), 2 => hold_answers(decision: 0.77),
      3 => hold_answers(change: 0.79), 4 => hold_answers(changed: true), 5 => hold_answers)
    roles = Roles.new { |numbers| assessed(numbers) }
    triage(roles, client).run
    assert_equal [1, 2, 3, 4, 5], client.calls
    assert_equal %w[status decision change], client.questions.first
    assert_equal ["status"], client.questions.last
    assert_equal [[2, 3, 4, 5, 6]], roles.calls
    assert_equal %w[deferred maintainer], @state.assessment(1).values_at(:status, :wait_for)
    assert_nil @state.assessment(2)[:wait_for]
  end

  def test_llm_can_record_a_maintainer_hold_when_screening_fails
    @github.issues = {1 => issue(1), 2 => issue(2)}
    @github.issues[1]["comments"] << {"body" => "Not until I ask", "author_association" => "OWNER"}
    roles = Roles.new do |numbers|
      {"assessments" => numbers.map { |n| {"issue" => n, "status" => "deferred", "wait_for" => "maintainer"} }}
    end
    triage(roles, Client.new(1 => :error)).run
    assert_equal "maintainer", @state.assessment(1)[:wait_for]
    assert_nil @state.assessment(2)[:wait_for]
  end

  def test_question_waits_for_human_input_despite_time_or_automatic_comments
    use_real_signatures
    item = issue(1)
    @github.issues = {1 => item}
    client = Client.new(1 => ["blocked", 1.0])
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "blocked", "comment" => "Which OS?"}]} }
    triage(roles, client).run
    @state.backdate(1, 90_000)
    item["comments"] << {"body" => "<!-- ghwatch:triage-question:id -->"}
    triage(roles, client).run
    assert_equal [[1]], roles.calls
    assert_equal [[1, "Which OS?"]], @github.comments
    item["comments"] << {"body" => "macOS"}
    triage(roles, client).run
    assert_equal [[1], [1]], roles.calls
    assert_equal [1], client.calls
  end

  def test_old_question_with_no_new_human_input_is_migrated_silently
    use_real_signatures
    item = issue(1).merge("authorAssociation" => "OWNER")
    @github.issues = {1 => item}
    @state.save_assessment(1, status: "discussion", reason: "idea", comment: "Proceed?",
      signature: @github.issue_content_signature(item), issue_updated_at: "2026-12-22T00:00:00Z")
    @state.backdate(1, 90_000)
    item["comments"] << {"body" => "summary", "user" => {"type" => "Bot"}, "created_at" => "2026-12-23T00:00:00Z"}
    client = Client.new(1 => hold_answers(decision: 0.77))
    roles = Roles.new { {"assessments" => [{"issue" => 1, "status" => "discussion", "comment" => "What next?"}]} }
    triage(roles, client).run
    @state.backdate(1, 90_000)
    triage(roles, client).run
    assert_empty @github.comments
    assert_equal [[1]], roles.calls
    assert_equal ["reply", "Proceed?"], @state.assessment(1).values_at(:wait_for, :comment)
  end

  def test_screening_is_given_the_state_of_what_the_issue_mentions_and_which_comments_are_new
    states = []
    client = Object.new
    client.define_singleton_method(:evaluate) do |state:, questions:|
      states << state
      {"model" => "jev-1.13.0", "answers" => {"status" => {"choice" => "ready", "confidence" => 0.9}}}
    end
    looked_up = []
    references = lambda do |number|
      looked_up << number
      raise "HTTP 404" if number == 404
      {"number" => number, "kind" => "issue", "state" => "closed", "closedAs" => "completed"}
    end
    assessed_at = Time.parse("2026-10-11T01:00:00Z").to_i
    first = issue(280, body: "Start after #268 is done and #279 is merged; not #280, https://example.com/#12 or &#38;.")
    first["comments"] = [
      {"author_association" => "OWNER", "created_at" => "2026-10-10T00:00:00Z", "body" => "See #404"},
      {"author_association" => "OWNER", "created_at" => "2026-10-11T01:08:15Z", "body" => "Go ahead"}
    ]
    second = issue(281, body: "Needs #268 too")
    screening = Ghwatch::IssueScreening.new(config: @config, log: Ghwatch::Log.new(@log), client: client)
    screening.settle([first, second], open_pull_requests: [], references: references,
      previous: {280 => {status: "deferred", updated_at: assessed_at}})

    assert_equal [268, 279], states.first["referenced"].map { |item| item["number"] }
    assert_equal "completed", states.first["referenced"].first["closedAs"]
    assert_equal [false, true], states.first.dig("issue", "comments").map { |comment| comment["new"] }
    assert_equal "2026-10-11T01:08:15Z", states.first.dig("issue", "comments").last["createdAt"]
    assert_equal [268], states.last["referenced"].map { |item| item["number"] }
    assert_equal [268, 279, 404], looked_up, "each mention is looked up once per run"
    assert_includes @log.string, "could not read the state of #404"
  end

  def test_triage_looks_up_what_issues_mention_for_screening
    @github.issues[1] = issue(1, body: "After #5")
    client = Client.new(1 => ["deferred", 0.95], 2 => ["skip", 0.95], 3 => ["skip", 0.95])
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_equal [{"number" => 5, "kind" => "issue", "state" => "open"}], client.states.first["referenced"]
  end

  def test_screening_keeps_issues_waiting_but_only_the_llm_starts_a_wait
    client = Client.new(1 => ["deferred", 0.98], 2 => ["deferred", 0.98], 3 => ["skip", 0.95])
    roles = Roles.new { |numbers| assessed(numbers, status: "ready") }
    @state.save_assessment(2, status: "deferred", reason: "waits for #5", comment: nil, signature: "old")
    triage(roles, client).run
    assert_equal [[1]], roles.calls, "a new deferred answer goes to the LLM; a kept one does not"
    assert_equal "waits for #5", @state.assessment(2)[:reason], "kept waiting for the reason the LLM gave"
    assert_equal "ready", @state.assessment(1)[:status]
  end

  def test_an_issue_whose_wait_ended_since_it_was_judged_goes_to_the_llm
    @github.issues = {1 => issue(1, body: "Start after #5 is closed"), 2 => issue(2, body: "Start after #6 is closed")}
    now = Time.now.to_i
    closed = {5 => now - 600, 6 => now - 7200}
    @github.define_singleton_method(:reference) do |number|
      {"number" => number, "kind" => "issue", "state" => "closed", "closedAs" => "completed",
       "closedAt" => Time.at(closed.fetch(number)).utc.iso8601}
    end
    [1, 2].each do |number|
      @state.save_assessment(number, status: "deferred", reason: "waits for an open issue", comment: nil, signature: "old")
      @state.backdate(number, 3600)
    end
    client = Client.new(1 => ["deferred", 0.98], 2 => ["deferred", 0.98])
    roles = Roles.new { |numbers| assessed(numbers, status: "ready") }
    triage(roles, client).run

    assert_equal [2], client.calls, "#5 closed after the last assessment, #6 before it"
    candidates = JSON.parse(roles.contexts.first[/Candidates:\n(.*)\z/m, 1])
    assert_equal [1], candidates.map { |candidate| candidate["number"] }
    assert_equal "ready", @state.assessment(1)[:status]
    assert_includes @log.string, "#5 closed since the last assessment"
  end

  def test_the_llm_is_told_whether_what_an_issue_waits_for_is_done
    @github.issues = {370 => issue(370, body: "Wait for #364 to be merged")}
    @github.define_singleton_method(:reference) { |number| {"number" => number, "kind" => "pull_request", "state" => "merged"} }
    roles = Roles.new { {"selected_issues" => [], "assessments" => []} }
    triage(roles, Client.new(370 => ["ready", 0.5])).run
    candidate = JSON.parse(roles.contexts.first[/Candidates:\n(.*)\z/m, 1]).first
    assert_equal [{"number" => 364, "kind" => "pull_request", "state" => "merged"}], candidate["referenced"]
    assert_includes roles.contexts.first, "a wait for a pull request that is merged"
  end

  def test_relabeling_does_not_make_an_issue_judged_again_and_a_quiet_list_reads_nothing
    @github.issues = {1 => issue(1).merge("updatedAt" => "t1")}
    client = Client.new(1 => ["skip", 0.95])
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_equal [1], client.calls

    # ghwatch labels the issue, which changes its updatedAt and nothing else.
    @github.issues[1]["updatedAt"] = "t2"
    @github.read.clear
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_equal [1], client.calls, "not judged again"
    assert_equal [1], @github.read
    assert_equal "t2", @state.assessment(1)[:issue_updated_at]

    @github.read.clear
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_empty @github.read, "the list shows nothing changed, so the issue is not read"
  end

  def test_an_issue_still_open_after_its_task_finished_is_judged_again
    @github.issues = {1 => issue(1).merge("updatedAt" => "t1")}
    client = Client.new(1 => ["followup", 0.95])
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    @state.backdate(1, 10)
    done = Ghwatch::Task.for_issue(1, branch: "b", worktree: nil)
    done.state = "done"
    done.metadata["state_since"] = Time.now.to_i - 5
    @state.tasks = [done]
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_equal [1, 1], client.calls, "reopened, or waiting for a person: judged again"
  end

  def test_a_followup_issue_is_judged_again_after_an_issue_closes
    client = Client.new(1 => ["followup", 0.95])
    @github.issues = {1 => issue(1)}
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    @state.backdate(1, 10)
    @github.closed_at = Time.now.to_i - 5
    triage(Roles.new { |numbers| assessed(numbers) }, client).run
    assert_equal [1, 1], client.calls
  end

  def closing_triage(issue, states)
    @github.issues = {issue["number"] => issue}
    closed = []
    @github.define_singleton_method(:reference) { |number| states.fetch(number) }
    @github.define_singleton_method(:close_issue) { |number, comment:, model_signature:| closed << [number, comment] }
    roles = Roles.new do |numbers|
      {"selected_issues" => [], "assessments" => [{"issue" => issue["number"], "status" => "close", "reason" => "children done",
                                                   "comment" => "Completed by #368 and #369."}]}
    end
    triage(roles, Client.new(issue["number"] => ["close", 0.9])).run
    closed
  end

  def test_triage_closes_a_parent_issue_once_its_children_are_completed
    done = ->(number) { {"number" => number, "kind" => "issue", "state" => "closed", "closedAs" => "completed"} }
    closed = closing_triage(issue(367, body: "Children: #368, #369, and PR #400"),
      {368 => done.call(368), 369 => done.call(369), 400 => {"number" => 400, "kind" => "pull_request", "state" => "merged"}})
    assert_equal [[367, "Completed by #368 and #369."]], closed
    assert_equal "close", @state.assessment(367)[:status]
  end

  def test_triage_does_not_close_while_a_child_is_open_unless_a_maintainer_spoke_last
    states = {368 => {"number" => 368, "kind" => "issue", "state" => "closed", "closedAs" => "completed"},
              369 => {"number" => 369, "kind" => "issue", "state" => "open"}}
    assert_empty closing_triage(issue(367, body: "Children: #368, #369"), states)
    assert_equal "deferred", @state.assessment(367)[:status], "it waits for its open child"
    assert_includes @log.string, "keeping it deferred until they are"

    setup
    parent = issue(367, body: "Children: #368, #369")
    parent["comments"] = [{"author_association" => "OWNER", "body" => "#369 is dropped; this is done."}]
    assert_equal [367], closing_triage(parent, states).map(&:first)
  end
end
