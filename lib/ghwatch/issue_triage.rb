# frozen_string_literal: true

module Ghwatch
  class IssueTriage
    QUESTION_STATUSES = %w[blocked discussion].freeze
    # Statuses that start a task: split starts with the splitter.
    START_STATUSES = %w[ready split].freeze
    def initialize(project:, config:, state:, github:, roles:, worktrees:, context_builder:, log: Log.new, screening: nil,
      categories: nil)
      @project = project
      @config = config
      @state = state
      @github = github
      @roles = roles
      @worktrees = worktrees
      @context_builder = context_builder
      @log = log
      @screening = screening || IssueScreening.new(config: config, log: log)
      @categories = categories
    end

    # Runs whenever ghwatch has nothing else to do: issues are looked for
    # when a worker can take one, and only those that changed since they
    # were last judged reach a model.
    def run
      available_slots = available_worker_slots
      return if available_slots.zero?
      # Every triage model is out of quota until then.
      return if @not_before && Time.now.to_i < @not_before

      # Assessments are stamped with when the run started: a PR merged while
      # the model was thinking may not be in what it saw.
      @started_at = Time.now.to_i
      # The latest merge is read once per run; the triage object lives as
      # long as ghwatch does.
      remove_instance_variable(:@last_resolved_at) if defined?(@last_resolved_at)
      @done_at = nil
      @parent_work = {}
      note_milestones
      candidates = candidate_issues
      return if candidates.empty?

      @split_children = candidates.select { |issue| Github.split_part?(issue) }.map { |issue| issue["number"] }
      @labelled_13 = candidates.select { |issue| Estimates.labelled_size(issue) == Estimates::SPLIT }.map { |issue| issue["number"] }
      previous = candidates.to_h { |summary| [summary["number"], @state.assessment(summary["number"])] }
      # The issue list says when each issue last changed; one unchanged since
      # it was judged need not be read again.
      quiet, maybe = candidates.partition do |summary|
        assessment = previous[summary["number"]]
        assessment && summary["updatedAt"] && assessment[:issue_updated_at] == summary["updatedAt"] &&
          assessment[:issue_signature].to_s.end_with?(dependency_suffix(summary)) &&
          current?(summary["number"], assessment)
      end
      details = maybe.map { |summary| @github.issue(summary["number"]) }
      relabeled, changed = details.partition { |issue| unchanged?(issue, previous[issue["number"]]) }
      relabeled.each do |issue|
        @state.touch_assessment(issue["number"], signature: assessment_signature(issue), issue_updated_at: issue["updatedAt"])
      end
      unchanged = quiet.map { |summary| summary["number"] } + relabeled.map { |issue| issue["number"] }
      return start_issues(ready_numbers(unchanged, previous).first(available_slots)) if changed.empty?

      @log.info("triage: #{changed.size} changed issue(s); #{unchanged.size} kept as assessed")
      references = IssueReferences.new(lookup: ->(number) { @github.reference(number) }, log: @log)
      changed = close_finished_splits(changed, references)
      changed = screen(changed, previous, references)

      unless changed.empty?
        context = @context_builder.triage(
          candidates: changed.map { |issue| issue.merge("referenced" => references.for(issue), "parentWork" => parent_work(issue)) },
          previous_assessments: changed.to_h { |issue| [issue["number"], previous[issue["number"]]] },
          categories: @categories&.list
        )
        outcome = @roles.run("triage", context: context, cwd: @project.root)
        unless outcome.success?
          @not_before = outcome.respond_to?(:retry_at) ? outcome.retry_at : nil
          @log.warn("triage failed; will retry #{@not_before ? "at #{Time.at(@not_before)}, when a model is back" : "later"}")
          return
        end

        save_assessments(outcome, changed, references)
      end

      # Every ready issue starts while a worker is free, oldest first: the
      # model only decides which are ready, not which or how many to take.
      judged = (unchanged + changed.map { |issue| issue["number"] }).to_h { |number| [number, @state.assessment(number)] }
      start_issues(ready_numbers(judged.keys, judged).first(available_slots))
    end

    private

    def unchanged?(issue, previous)
      return false unless previous && previous[:issue_signature] == assessment_signature(issue)

      current?(issue["number"], previous)
    end

    # A mid-work split leaves the parent open to track its children. Its
    # retained work can finish without changing the child's updatedAt.
    def parent_work(issue)
      parent = Github.split_parent(issue)
      return unless parent && Github.split_dependencies(issue).include?(parent)

      @parent_work ||= {}
      @parent_work[parent] ||= begin
        task = @state.task_for_issue(parent) || @state.tasks.select { |t| t.issue_number == parent && t.done? }
          .max_by { |t| t.metadata["state_since"].to_i }
        work = {"parent" => parent, "taskState" => task&.state || "unknown", "pr" => task&.pr_number}.compact
        if task&.done? && task.pr_number
          work["prState"] = parent_pr_state(task.pr_number)
        end
        work
      end
    end

    def parent_pr_state(number)
      @github.reference(number).fetch("state")
    rescue => e
      @log.warn("could not verify parent PR ##{number}: #{e.message}")
      "unknown"
    end

    # A dependency can close or reopen without changing the child's updatedAt.
    # The open list is capped, so use it only to expire cached assessments.
    def dependency_suffix(issue)
      dependencies = Github.split_dependencies(issue)
      return "" if dependencies.empty?

      ":#{JSON.generate([parent_work(issue), dependencies & @open_issue_numbers])}"
    end

    def assessment_signature(issue)
      @github.issue_content_signature(issue) + dependency_suffix(issue)
    end

    # Whether an assessment still holds for an issue that did not change.
    def current?(number, previous)
      return false if START_STATUSES.include?(previous[:status]) && invalid_size?(number, previous)

      assessed = previous[:updated_at].to_i
      return false if Time.now.to_i - assessed >= @config.reassess_after
      # The milestones worked on changed since: what was put off may be due.
      return false if before_milestones?(previous)
      # Its task finished since, yet the issue is open: reopened, or waiting
      # for a person to verify.
      return false if done_at[number].to_i > assessed
      # A blocked or discussion assessment without a question, saved before
      # such answers were refused, is judged again.
      return false if QUESTION_STATUSES.include?(previous[:status]) && previous[:comment].to_s.strip.empty?
      return true unless %w[deferred followup].include?(previous[:status])

      # What a deferred issue waits for is usually a merge or another issue
      # elsewhere, and a followup issue may be done once its children are.
      resolved_at = last_resolved_at
      resolved_at.nil? || resolved_at < assessed
    end

    def done_at
      @done_at ||= @state.tasks.select { |task| task.done? && task.issue_number }.each_with_object({}) do |task, times|
        times[task.issue_number] = [times[task.issue_number].to_i, task.metadata["state_since"].to_i].max
      end
    end

    def ready_numbers(numbers, previous)
      numbers.select do |number|
        START_STATUSES.include?(previous[number]&.fetch(:status)) && !invalid_size?(number, previous[number])
      end.sort
    end

    # Issue content signatures ignore label edits. A newly applied size:13
    # invalidates a smaller assessment even if nothing in the body changed.
    def invalid_size?(number, assessment)
      if assessment[:size] == Estimates::SPLIT
        @split_children.include?(number)
      else
        @labelled_13.include?(number)
      end
    end

    # The latest merge or issue close, read once per run.
    def last_resolved_at
      return @last_resolved_at if defined?(@last_resolved_at)

      @last_resolved_at = begin
        [@github.last_merged_at, @github.last_closed_issue_at].compact.max
      rescue => e
        @log.warn("could not read the latest merge or close: #{e.message}")
        Time.now.to_i
      end
    end

    MILESTONES_KEY = "active_milestones"
    MILESTONES_CHANGED_KEY = "active_milestones_changed_at"

    # When the milestones ghwatch works on change, every assessment made
    # before is judged again: an issue put off to a milestone now worked on
    # waits no longer.
    def note_milestones
      active = JSON.generate(Array(@config.active_milestones).sort)
      return if @state.setting(MILESTONES_KEY) == active

      @log.info("triage: the active milestones are now #{active}; judging every issue again") if @state.setting(MILESTONES_KEY)
      @state.set_setting(MILESTONES_KEY, active)
      @state.set_setting(MILESTONES_CHANGED_KEY, assessed_at)
    end

    def before_milestones?(previous)
      previous && previous[:updated_at].to_i < @state.setting(MILESTONES_CHANGED_KEY).to_i
    end

    # Saves what the decision model settles and returns the rest. An issue
    # judged before the milestones changed goes to the LLM: screening would
    # keep it waiting for what has come.
    def screen(issues, previous, references)
      return issues unless @screening.enabled? && !issues.empty?

      # An open tracker can mislead screening even after every dependency
      # finished, including before the last assessment.
      fresh = issues.reject do |issue|
        next true if parent_work(issue) || before_milestones?(previous[issue["number"]])

        dependencies = Github.split_dependencies(issue)
        dependencies.any? && (dependencies - completed_numbers(references.for(issue))).empty?
      end
      return issues if fresh.empty?

      settled = @screening.settle(fresh, open_pull_requests: @github.open_pull_requests, previous: previous,
        references: references)
      issues.reject do |issue|
        number = issue["number"]
        decision = settled[number] or next false

        prior = previous[number]
        reason = (prior && prior[:status] == decision[:status]) ? prior[:reason] : "settled by #{decision[:model]} screening"
        @state.save_assessment(number, status: decision[:status], reason: reason, comment: nil,
          signature: assessment_signature(issue), at: assessed_at, issue_updated_at: issue["updatedAt"])
        true
      end
    end

    def assessed_at = @started_at || Time.now.to_i

    def candidate_issues
      active_issue_numbers = @state.tasks.reject(&:done?).filter_map(&:issue_number)
      open_issues = @github.open_issues
      @open_issue_numbers = open_issues.map { |issue| issue["number"] }
      candidates = open_issues.reject do |issue|
        active_issue_numbers.include?(issue["number"]) || Github.hands_off?(issue, viewer: -> { @github.viewer_login }) ||
          Github.later_milestone?(issue, active: @config.active_milestones)
      end

      candidates.first(@config.candidate_limit)
    end

    def available_worker_slots
      used = @state.tasks.count { |task| !task.done? && task.uses_worker_slot? }
      [@config.max_workers - used, 0].max
    end

    def save_assessments(outcome, details, references = nil)
      details_by_number = details.to_h { |issue| [issue["number"], issue] }

      Array(outcome.data["assessments"]).each do |assessment|
        number = assessment["issue"].to_i
        issue = details_by_number[number]
        next unless issue

        previous = @state.assessment(number)
        status = assessment["status"].to_s
        reason = assessment["reason"].to_s
        comment = assessment["comment"]&.to_s
        if status == "discussion" && assessment["concern"] == "harmful" && @config.harmful_issues == "skip"
          status = "skip"
          reason = "harmful request skipped by configuration: #{reason}"
          comment = nil
        end

        labelled = Estimates.labelled_size(issue)
        size = Estimates.size(assessment["size"])
        size ||= labelled || previous&.dig(:size) if START_STATUSES.include?(status)
        size_basis = assessment["size_basis"]&.to_s
        size_basis ||= previous&.dig(:size_basis) if size == previous&.dig(:size)
        # A part already has a reviewable scope. Only discoveries during
        # implementation or review can justify splitting it again.
        if Github.split_part?(issue)
          if size == Estimates::SPLIT && START_STATUSES.include?(status)
            @log.warn("[issue-#{number}] a split child needs its own estimate below 13; judging it again next time")
            next
          end
          size = nil if size == Estimates::SPLIT
          status = "ready" if status == "split"
        elsif status == "ready" && size == Estimates::SPLIT
          @log.info("[issue-#{number}] triage estimated size #{size}; it is split before work starts")
          status = "split"
        end
        if START_STATUSES.include?(status) && (waiting = split_wait(issue, references))
          @log.info("[issue-#{number}] triage said #{status}, but it waits for #{waiting}; deferred")
          status = "deferred"
          reason = "waits for #{waiting}: #{reason}"
          comment = nil
        end

        # A split issue is done by its parts; working on it again would redo
        # them. Parts closed without being completed leave it to a person.
        if START_STATUSES.include?(status) && split_parts(issue).any?
          @log.info("[issue-#{number}] triage said #{status}, but it is split and not all its parts are completed; deferred")
          status = "deferred"
          reason = "split into #{split_parts(issue).map { |part| "##{part}" }.join(", ")}; closed once they are all " \
            "completed, or as a maintainer decides: #{reason}"
          comment = nil
        end

        # Waiting for an answer to nothing never ends; the issue is judged
        # again next time instead.
        if QUESTION_STATUSES.include?(status) && comment.to_s.strip.empty?
          @log.warn("[issue-#{number}] triage marked it #{status} without a question; judging it again next time")
          next
        end

        if status == "close"
          if closable?(issue, references)
            close_issue(number, references, comment: comment, model_signature: outcome.signature)
            @log.info("[issue-#{number}] closed by triage: #{reason}")
          else
            @log.info("[issue-#{number}] triage would close it, but neither are all its mentioned issues closed " \
              "nor did a maintainer have the last word; keeping it deferred until they are")
            status = "deferred"
            reason = "close declined by ghwatch: #{reason}"
            comment = nil
          end
        end

        if should_post_blocker?(status, comment, previous, reason)
          @github.post_issue_comment(
            number,
            comment,
            kind: "triage-question",
            model_signature: outcome.signature
          )
          issue = @github.issue(number)
        end

        # A failed correction must not leave a single PR running under size:13.
        correcting = labelled == Estimates::SPLIT && size && size < Estimates::SPLIT
        if correcting
          Estimates.label_size(@github, number, size)
          @labelled_13&.delete(number)
        end
        @state.save_assessment(
          number,
          status: status,
          reason: reason,
          comment: comment,
          signature: assessment_signature(issue),
          at: assessed_at,
          issue_updated_at: issue["updatedAt"],
          size: size,
          size_basis: size_basis
        )
        label_size(number, size) if !correcting && size && size != previous&.fetch(:size, nil)
        # Release note sections sort the changes still to be made.
        @categories&.apply(number, assessment["category"]) unless %w[close skip].include?(status) || assessment["category"].nil?
      end
    end

    def label_size(number, size)
      Estimates.label_size(@github, number, size)
    rescue => e
      @log.warn("[issue-#{number}] could not label size #{size}: #{e.message}")
    end

    def split_parts(issue) = Github.split_plan_parts(Github.split_plan(issue["comments"]))

    def completed_numbers(referenced)
      referenced.filter_map { |item| item["number"] if item["state"] == "closed" && item["closedAs"] == "completed" }
    end

    def close_issue(number, references, comment:, model_signature:)
      @github.close_issue(number, comment: comment, model_signature: model_signature)
      references&.invalidate(number)
    end

    # A split issue whose parts are all completed is closed here, whatever a
    # model would say: one that reads it as ready would redo the parts.
    # Returns the issues left to judge.
    def close_finished_splits(issues, references)
      issues.reject do |issue|
        parts = split_parts(issue)
        next false if parts.empty?

        next false unless (parts - completed_numbers(references.for(issue))).empty?

        number = issue["number"]
        list = parts.map { |part| "##{part}" }.join(", ")
        comment = japanese? ? "分けた Issue (#{list}) がすべて完了したので、この Issue を閉じます。" :
          "The issues this one was split into (#{list}) are all completed, so this issue is closed."
        close_issue(number, references, comment: comment, model_signature: "ghwatch")
        # Only closes before judging belong in the snapshot the models see.
        @open_issue_numbers.delete(number)
        @log.info("[issue-#{number}] closed: its parts #{list} are all completed")
        @state.save_assessment(number, status: "close", reason: "its parts #{list} are all completed", comment: nil,
          signature: @github.issue_content_signature(issue), at: assessed_at, issue_updated_at: issue["updatedAt"])
        true
      rescue => e
        @log.warn("[issue-#{issue["number"]}] could not close it after its parts: #{e.message}")
        false
      end
    end

    def japanese? = @config.respond_to?(:human_language) && @config.human_language.to_s.start_with?("ja")

    # A split issue waits for its parts, and a part for the parts it depends
    # on, as their issues say now. A part that depends on its parent waits
    # for the work the parent kept, which is its task, not the issue (that
    # stays open for the parts). Returns them, or nil.
    def split_wait(issue, references)
      return nil unless references

      waits = (split_parts(issue) + Github.split_dependencies(issue)).uniq
      return nil if waits.empty?

      work = parent_work(issue)
      states = references.for(issue).to_h { |item| [item["number"], item["state"]] }
      open = waits.select do |number|
        if work && number == work["parent"]
          @state.task_for_issue(number) ||
            (work["prState"] && work["prState"] != "merged" && states.fetch(number, "open") == "open")
        else
          states.fetch(number, "open") == "open"
        end
      end
      open.empty? ? nil : open.map { |number| "##{number}" }.join(", ")
    end

    # A model's word alone does not close an issue: everything it mentions
    # must be finished, its split plan's parts must be, or a maintainer must
    # have spoken last.
    def closable?(issue, references)
      referenced = references ? references.for(issue).select { |item| item["kind"] == "issue" } : []
      parts = split_parts(issue)
      completed = completed_numbers(referenced)
      if parts.any?
        return false if referenced.any? { |item| parts.include?(item["number"]) && item["state"] == "open" }
        return false unless (parts - referenced.map { |item| item["number"] }).empty?
        return true if (parts - completed).empty?
      elsif !referenced.empty? && referenced.size == completed.size
        return true
      end

      last = Array(issue["comments"]).reject { |comment| comment.fetch("body", "").include?(Github::MARKER_PREFIX) }.last
      association = last && (last["author_association"] || last["authorAssociation"])
      Github::MAINTAINER_ASSOCIATIONS.include?(association)
    end

    def should_post_blocker?(status, comment, previous, reason)
      return false unless QUESTION_STATUSES.include?(status)
      return false if comment.to_s.strip.empty?

      previous.nil? || previous[:reason] != reason || previous[:comment] != comment
    end

    def start_issues(numbers)
      numbers.each do |number|
        next if @state.task_for_issue(number)

        start_issue(number)
      end
    end

    # An issue open again after a PR of its own (one that did not resolve it)
    # goes to the splitter first: what is left may be better as issues of
    # its own than as another PR on this one.
    def worked_on_before?(number)
      !Array(@state.estimate(number)&.dig(:effort, "pull_requests")).empty?
    rescue => e
      @log.warn("[issue-#{number}] could not read the earlier work: #{e.message}")
      false
    end

    def start_issue(number)
      assessment = @state.assessment(number)
      branch, worktree = @worktrees.prepare(number)
      split = !@split_children.include?(number) && (assessment[:size] == Estimates::SPLIT || assessment[:status] == "split" || worked_on_before?(number))
      task = Task.for_issue(number, branch: branch, worktree: worktree, state: split ? Task::SPLITTING : "implementing")
      task.retry_at = Time.now.to_i
      task.metadata["started_at"] = Time.now.to_i
      @state.save_task(task)
      @state.start_estimate(number, size: assessment&.fetch(:size, nil), basis: assessment&.fetch(:size_basis, nil))
      @log.info("[#{task.id}] selected for #{split ? "splitting" : "implementation"}")
    rescue => e
      @log.error("could not start issue ##{number}: #{e.message}")
    end
  end
end
