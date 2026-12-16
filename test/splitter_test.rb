# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# Triage decides an issue is to be split; the reviewer, who will review the
# parts, decides how. The parts become issues and the plan a comment, both
# on GitHub where people can edit them.
class SplitterTest < Minitest::Test
  class Github
    attr_reader :created, :sub_issues, :comments, :labels
    attr_accessor :fail_on

    def initialize
      @created = []
      @sub_issues = []
      @comments = []
      @labels = []
      @next = 20
    end

    def issue(number) = {"number" => number, "title" => "Big", "body" => "do it all", "comments" => [],
                         "milestone" => {"title" => "1.2.0"}}

    def issue_comments(number) = [{"body" => "plan for ##{number}\n\n<!-- ghwatch:split-plan:x -->"}]

    def create_issue(title, body, kind:, model_signature: nil, milestone: nil)
      raise "GitHub is down" if title == fail_on

      @created << {number: @next, title: title, body: body, kind: kind, milestone: milestone}
      (@next += 1) - 1
    end

    def add_sub_issue(parent, child) = @sub_issues << [parent, child]

    def pull_request(number) = {"number" => number, "title" => "Speed up everything", "headRefOid" => "abc"}

    def post_issue_comment(number, body, kind:, model_signature: nil) = @comments << [number, body, kind]

    def sync_issue_state_label(number, label:, **) = @labels << [number, label]
  end

  class Roles
    attr_reader :roles, :contexts

    def initialize(data)
      @data = data
      @roles = []
      @contexts = []
    end

    def run(role, context:, cwd:, task: nil)
      @roles << role
      @contexts << context
      Ghwatch::RoleRunner::Outcome.new(success: true, role: role, runner: "codex", model: "m", data: @data,
        error_kind: nil, error: nil, raw_output: "", seconds: 30)
    end
  end

  class HumanChannel
    attr_reader :asked

    def wait(task:, body:, **)
      @asked = body
      task.human_marker = "marker"
      task
    end
  end

  PARTS = [
    {"title" => "Measure", "body" => "Add the timing log.", "size" => 2},
    {"title" => "Speed up", "body" => "Cache the list.", "size" => 5, "depends_on" => [1]},
    {"title" => "Docs", "body" => "Document it.", "size" => 1, "depends_on" => [3, 0]}
  ].freeze

  def setup
    @directory = Dir.mktmpdir
    @state = Ghwatch::StateStore.new(File.join(@directory, "state.sqlite3"))
    @github = Github.new
    @worktrees = Object.new
    def @worktrees.cleanup(task) = (@cleaned ||= []) << task.id
    def @worktrees.cleaned = @cleaned
  end

  def teardown = FileUtils.rm_rf(@directory)

  # Records what the splitter labels for the release notes.
  class Categories
    attr_reader :applied

    def initialize = @applied = []

    def list = [{"label" => "feature", "section" => "New Features", "description" => ""}]

    def apply(number, label) = @applied << [number, label]
  end

  def splitter(data, language: "ja", channel: HumanChannel.new, categories: nil)
    @roles = Roles.new(data)
    config = OpenStruct.new(retry_after: 60, human_language: language)
    Ghwatch::Actions::Splitter.new(worktrees: @worktrees, project: OpenStruct.new(root: @directory), config: config,
      state: @state, github: @github, roles: @roles, context_builder: Ghwatch::ContextBuilder.new(config: config),
      human_channel: channel, log: Ghwatch::Log.new(StringIO.new), categories: categories)
  end

  def task = @task ||= Ghwatch::Task.for_issue(7, branch: "b", worktree: nil, state: Ghwatch::Task::SPLITTING)

  def test_the_parts_become_issues_under_the_parent_and_the_plan_a_comment_on_it
    @state.start_estimate(7, size: 13, basis: "three areas")
    splitter({"status" => "split", "plan" => "Measure first.", "parts" => PARTS}).run(task)

    assert_equal ["splitter"], @roles.roles
    assert_includes @roles.contexts.first, "Estimated size: 13 (three areas)"
    assert_equal [[20, "Measure"], [21, "Speed up"], [22, "Docs"]], @github.created.map { |item| item.values_at(:number, :title) }
    assert_equal ["1.2.0"], @github.created.map { |item| item[:milestone] }.uniq
    assert_equal "Cache the list.\n\n親 Issue: #7 (2/3)\n依存: #20", @github.created[1][:body]
    assert_equal "Document it.\n\n親 Issue: #7 (3/3)", @github.created[2][:body], "only earlier parts can be waited for"
    assert_equal [[7, 20], [7, 21], [7, 22]], @github.sub_issues
    assert_includes @github.labels, [21, "size:5"]

    number, body, kind = @github.comments.last
    assert_equal [7, "split-plan"], [number, kind]
    assert_includes body, "- [ ] #20 (size 2)\n- [ ] #21 (size 5, #20 の後)\n- [ ] #22 (size 1)"
    assert_includes body, "Measure first."
    assert_equal [20, 21, 22], Ghwatch::Github.split_plan_parts({"body" => body})

    assert_equal "done", task.state
    assert_equal [task.id], @worktrees.cleaned
    estimate = @state.estimate(7)
    assert_equal 13, estimate[:size]
    assert_equal ["split", "split into #20 (2), #21 (5), #22 (1)"], estimate.values_at(:verdict, :actual_basis)
    assert_includes @github.labels, [7, "estimate:split"]
    assert_equal({"splitter" => 30}, estimate[:effort]["seconds"])
  end

  def test_each_part_is_labelled_for_the_release_notes_as_the_splitter_says
    categories = Categories.new
    parts = [PARTS[0].merge("category" => "internal"), PARTS[1].merge("category" => "feature"), PARTS[2]]
    splitter({"status" => "split", "parts" => parts}, categories: categories).run(task)
    assert_includes @roles.contexts.first, "Give each part a category"
    assert_equal [[20, "internal"], [21, "feature"]], categories.applied
  end

  def test_a_run_that_failed_halfway_files_only_what_is_left
    @github.fail_on = "Speed up"
    assert_raises(RuntimeError) { splitter({"status" => "split", "parts" => PARTS}).run(task) }
    assert_equal ["Measure"], @github.created.map { |item| item[:title] }

    @github.fail_on = nil
    splitter({"status" => "split", "parts" => PARTS}).run(task)
    assert_equal ["Measure", "Speed up", "Docs"], @github.created.map { |item| item[:title] }
    assert_equal 1, @github.comments.size
  end

  def test_one_part_or_no_split_starts_the_work_on_the_issue
    @state.start_estimate(7, size: 5, basis: "one area")
    splitter({"status" => "split", "parts" => PARTS.first(1)}).run(task)
    assert_equal "implementing", task.state
    assert_empty @github.created

    @task = nil
    splitter({"status" => "no_split", "reason" => "one small PR"}).run(task)
    assert_equal "implementing", task.state
    assert_equal 5, @state.estimate(7)[:size]
    assert_empty @github.labels
  end

  def test_a_13_needs_a_split_or_an_explicit_smaller_estimate
    @state.start_estimate(7, size: 13, basis: "three areas")
    [{"status" => "no_split", "reason" => "one PR"},
      {"status" => "no_split", "size" => 13, "reason" => "one PR"},
      {"status" => "no_split", "size" => 8},
      {"status" => "split", "parts" => PARTS.first(1)},
      {"status" => "split", "parts" => [PARTS.first, PARTS.first]},
      {"status" => "split", "parts" => [PARTS.first, PARTS.last.merge("size" => "13")]}].each do |invalid|
      splitter(invalid).run(task)
      assert_equal "splitting", task.state
      assert task.retry_at
    end
    assert_equal 13, @state.estimate(7)[:size]
    assert_empty @github.labels
    assert_empty @github.created
  end

  def test_correcting_a_13_updates_the_label_and_both_records_before_work
    @state.save_assessment(7, status: "split", reason: "large", comment: nil, signature: "s", size: 13)
    @state.start_estimate(7, size: 13, basis: "three areas", at: 100)
    reason = "The model and its tests make one verifiable PoC."
    splitter({"status" => "no_split", "size" => 8, "reason" => reason}).run(task)
    assert_equal "implementing", task.state
    assert_equal [[7, "size:8"]], @github.labels
    assert_equal ["ready", 8, reason], @state.assessment(7).values_at(:status, :size, :size_basis)
    estimate = @state.estimate(7)
    assert_equal [8, reason, 100], estimate.values_at(:size, :basis, :started_at)
    assert_equal 30, estimate.dig(:effort, "seconds", "splitter")
  end

  def test_failed_relabelling_does_not_start_work_with_a_13
    @state.start_estimate(7, size: 13, basis: "three areas")
    def @github.sync_issue_state_label(*) = raise("no route to host")
    assert_raises(RuntimeError) { splitter({"status" => "no_split", "size" => 5, "reason" => "one PR"}).run(task) }
    assert_equal "splitting", task.state
    assert_equal 13, @state.estimate(7)[:size]
  end

  def test_where_to_cut_can_be_asked_and_the_answer_resumes_splitting
    channel = HumanChannel.new
    splitter({"status" => "waiting_for_human_input", "question" => "Cut by screen or by layer?"}, channel: channel).run(task)
    assert_equal "Cut by screen or by layer?", channel.asked
    assert_equal ["waiting_for_human_input", "splitting"], [task.state, task.metadata["resume_state"]]

    task.state = Ghwatch::Task::SPLITTING
    splitter({"status" => "waiting_for_human_input"}, channel: channel).run(task)
    assert_equal "splitting", task.state, "a wait without a question is refused"
    assert task.retry_at
  end

  def working_task(state: "waiting_for_review", pr: 30)
    @task = Ghwatch::Task.for_issue(7, branch: "b", worktree: nil, state: Ghwatch::Task::SPLITTING)
    @task.pr_number = pr
    @task.metadata.merge!("split_resume" => state, "split_reason" => "the cache and the docs are separate")
    @task
  end

  REST = {"status" => "split_rest", "keep" => "Measure the list load.", "plan" => "Measure first.",
          "parts" => [{"title" => "Speed up", "body" => "Cache the list.", "size" => 5, "depends_on" => [0]},
            {"title" => "Docs", "body" => "Document it.", "size" => 1}]}.freeze

  def test_during_the_work_the_rest_is_split_off_and_the_worker_narrows_its_pr
    splitter(REST).run(working_task)

    context = @roles.contexts.first
    assert_includes context, "the reviewer found the issue too large for one pull request: the cache and the docs are separate"
    assert_includes context, "Speed up everything"
    assert_equal "Cache the list.\n\n親 Issue: #7 (1/2)\n依存: #7", @github.created[0][:body], "it waits for the kept work"
    body = @github.comments.last[1]
    assert_includes body, "作業の途中で、この Issue を分けました。この Issue (PR #30) で行うのは次の範囲です:\n\nMeasure the list load."
    assert_includes body, "- [ ] #20 (size 5, #7 の後)\n- [ ] #21 (size 1)"

    assert_equal "changes_requested", task.state
    assert_includes task.metadata["rework_reason"], "Measure the list load."
    assert_includes task.metadata["rework_reason"], "#20, #21"
    assert_equal [], %w[split_resume split_parts split_plan_posted split_reason].select { |key| task.metadata.key?(key) }
    assert_equal "split during the work; kept: Measure the list load.; the rest: #20 (5), #21 (1)", @state.estimate(7)[:actual_basis]
  end

  def test_a_pr_that_already_does_just_the_kept_part_is_reviewed_again_as_it_is
    splitter(REST.merge("pr_matches_keep" => true)).run(working_task)
    assert_equal "waiting_for_review", task.state
    assert_nil task.metadata["rework_reason"]
  end

  def test_kept_whole_during_the_work_it_goes_on_and_is_not_asked_again
    splitter({"status" => "no_split", "reason" => "The cache is small."}).run(working_task(state: "continuing", pr: nil))
    assert_equal ["continuing", "The cache is small."], [task.state, task.metadata["split_declined"]]
    assert_empty @github.created
    context = Ghwatch::ContextBuilder.new(config: OpenStruct.new).reviewer(task: task, issue: {}, pull_request: {})
    assert_includes context, "one PR's work after all: The cache is small. Do not return split again"
  end

  def test_a_split_during_the_work_must_say_what_it_keeps
    splitter(REST.merge("keep" => "")).run(working_task)
    assert_equal "splitting", task.state
    assert_empty @github.created
  end

  def test_an_existing_child_starts_as_one_pr_even_if_sent_to_the_splitter
    def @github.issue(number)
      super.merge("body" => "Parent: #1\n<!-- ghwatch:split-part:child -->")
    end
    splitter({"status" => "split", "parts" => PARTS}).run(task)
    assert_empty @roles.roles
    assert_empty @github.created
    assert_equal "implementing", task.state
  end

  def test_a_split_request_without_a_reason_resumes_the_worker
    working_task(state: "continuing", pr: nil)
    task.metadata["split_reason"] = " "
    splitter(REST).run(task)
    assert_empty @roles.roles
    assert_empty @github.created
    assert_equal "continuing", task.state
    assert_match(/reason/, task.metadata["split_declined"])
  end

  def nested_split(child: nil)
    def @github.issue(number)
      super.merge("body" => "親 Issue: #1 (1/2)\n<!-- ghwatch:split-part:child -->",
        "comments" => [{"body" => "- [x] #9 (size 5, #7 の後)\n<!-- ghwatch:split-plan:previous -->"}])
    end

    def @github.issue_comments(number)
      [{"body" => "- [ ] #7\n- [ ] #8\n<!-- ghwatch:split-plan:parent -->"}]
    end

    @github.define_singleton_method(:issue_scope) do |number|
      next child if number == 9 && child

      {"number" => number, "title" => {1 => "Performance", 8 => "Report", 9 => "Settings"}.fetch(number),
       "body" => "Existing scope of ##{number}"}
    end
    REST.merge("discovery" => "Measurements revealed a separate cache invalidation problem.",
      "scope_check" => "#1 integrates the changes, #8 reports latency, #9 needs only measurements.")
  end

  def test_a_further_split_checks_related_scopes_and_rejects_duplicate_titles_before_filing
    proposal = nested_split
    [proposal.except("discovery"), proposal.merge("scope_check" => "Checked #1 and #8"),
      proposal.merge("parts" => [PARTS.first, PARTS.last.merge("title" => "  REPORT ")])].each do |data|
      splitter(data).run(working_task)
      assert_empty @github.created
      assert_equal "waiting_for_review", task.state
      assert task.metadata["split_declined"]
    end
    [1, 8, 9].each { |number| assert_includes @roles.contexts.first, "Existing scope of ##{number}" }
  end

  def dependent_child(state)
    {"number" => 9, "state" => state, "title" => "Settings",
     "body" => "親 Issue: #7\n依存: [#7](url)\n<!-- ghwatch:split-part:x -->"}
  end

  def test_an_open_child_depending_on_the_kept_work_prevents_narrowing_it_again
    proposal = nested_split(child: dependent_child("open"))
    splitter(proposal).run(working_task(state: "continuing", pr: nil))
    assert_equal "continuing", task.state
    assert_includes task.metadata["split_declined"], "#9"
    assert_empty @github.created
    assert_empty @github.comments
    assert_empty @roles.roles
  end

  def test_a_closed_child_no_longer_needs_the_kept_work
    proposal = nested_split(child: dependent_child("closed"))
    splitter(proposal).run(working_task)
    assert_equal 2, @github.created.size
  end

  def test_a_further_split_carries_the_old_parts_and_dependencies_into_the_new_plan
    proposal = nested_split
    proposal["parts"] = [REST["parts"].first, REST["parts"].last.merge("depends_on" => [1])]
    splitter(proposal).run(working_task)
    assert_equal 2, @github.created.size
    assert_includes @github.created.last[:body], "親 Issue: #7 (3/3)\n依存: #20"
    body = @github.comments.last[1]
    assert_includes body, "- [x] #9 (size 5, #7 の後)"
    assert_includes body, Ghwatch::Github::FULL_PLAN
    assert_equal [9, 20, 21], Ghwatch::Github.split_plan_parts({"body" => body})
    assert_includes task.metadata["rework_reason"], "#9, #20, #21"
    assert_includes @state.estimate(7)[:actual_basis], "#9, #20"
  end

  def test_legacy_plan_fragments_are_recovered_until_an_editable_full_plan
    plans = [
      {"body" => "- [ ] #1609 (after #1594)\n<!-- ghwatch:split-plan:a -->"},
      {"body" => "- [ ] #1613 (after #1594)\n<!-- ghwatch:split-plan:b -->"}
    ]
    plan = Ghwatch::Github.split_plan(plans)
    assert_equal [1609, 1613], Ghwatch::Github.split_plan_parts(plan).sort
    assert_includes plan["body"], "#1609 (after #1594)"
    plans << {"body" => "- [x] #1613\n#{Ghwatch::Github::FULL_PLAN}\n<!-- ghwatch:split-plan:c -->"}
    assert_equal [1613], Ghwatch::Github.split_plan_parts(Ghwatch::Github.split_plan(plans))
  end

  def test_a_part_carries_its_parents_plan_into_work_and_review
    base = Ghwatch::Actions::Base.new(project: nil, config: nil, state: nil, github: @github, roles: nil, context_builder: nil,
      human_channel: nil, log: Ghwatch::Log.new(StringIO.new))
    part = {"number" => 21, "body" => "Cache.\n\nParent: #7 (part 2 of 3)\nDepends on: #20\n\n<!-- ghwatch:split-part:y -->"}
    issue = base.send(:with_split_plan, part)
    assert_equal({"parent" => 7, "plan" => "plan for #7\n\n<!-- ghwatch:split-plan:x -->"}, issue["splitPlan"])
    assert_equal [20], Ghwatch::Github.split_dependencies(part)
    linked = part.merge("body" => part["body"].sub("#7", "[#7](https://example.com/issues/7)"))
    assert_equal 7, Ghwatch::Github.split_parent(linked)
    assert_equal({"number" => 1}, base.send(:with_split_plan, {"number" => 1}))

    context = Ghwatch::ContextBuilder.new(config: OpenStruct.new).worker(task: task, issue: issue, pull_request: nil)
    assert_includes context, "splitPlan"
    assert_includes context, "plan for #7"
  end

  def test_the_splitter_uses_the_reviewers_models_and_its_own_contract
    config = Ghwatch::Config.new(TomlRB.load_file(File.expand_path("../lib/ghwatch/default_config.toml", __dir__)))
    assert_equal config.role("reviewer").models.map(&:model), config.role("splitter").models.map(&:model)
    assert_equal "splitter.md", config.role("splitter").prompt
    assert File.exist?(File.join(Ghwatch::PromptStore::BUILTIN_DIR, "splitter.md"))
    assert_includes Ghwatch::Result.contract_for("splitter"), "\"depends_on\""
    assert_includes Ghwatch::Result.contract_for("triage"), "ready|split|"
  end
end
