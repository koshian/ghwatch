# frozen_string_literal: true

module Ghwatch
  class StatusLabels
    STATES = ([Task::SPLITTING, Task::SPLIT_WAIT] + Task::WORKER_STATES + Task::REVIEW_STATES + Task::HUMAN_STATES + ["finalizing", "done"]).freeze
    LABELS = (STATES + ["waiting_for_author"]).to_h { |state| [state, "ghwatch:#{state.tr("_", "-")}"] }.freeze
    # The label a PR carries for each task state, from the same set as issues.
    # Merged or closed PRs (finalizing, done) carry none.
    PR_STATES = {
      "implementing" => "implementing",
      "continuing" => "changes_requested",
      "changes_requested" => "changes_requested",
      "waiting_for_review" => "waiting_for_review",
      "waiting_for_author" => "waiting_for_author",
      "waiting_for_dependency" => "waiting_for_dependency",
      Task::SPLIT_WAIT => Task::SPLIT_WAIT,
      "waiting_for_test_build" => "waiting_for_test_build",
      "checking_test_result" => "checking_test_result",
      "ready_to_merge" => "ready_to_merge",
      "waiting_for_human_input" => "waiting_for_human_input",
      "waiting_for_human_test" => "waiting_for_human_test"
    }.freeze
    # An open issue without an active task carries what triage decided, or
    # that it was not judged yet, so no issue is left without a reason.
    TRIAGE_LABELS = {
      "ready" => ["ghwatch:ready", "0e8a16", "ghwatch triage: ready; starts when a worker is free"],
      "blocked" => ["ghwatch:blocked", "d876e3", "ghwatch triage: needs information or a decision from a person"],
      "split" => ["ghwatch:needs-split", "5319e7", "ghwatch triage: to be split by the reviewer before work starts"],
      "discussion" => ["ghwatch:needs-discussion", "fbca04", "ghwatch: waiting for a maintainer's decision"],
      "deferred" => ["ghwatch:deferred", "c5def5", "ghwatch triage: waits for another PR, issue or release"],
      "followup" => ["ghwatch:followup", "c5def5", "ghwatch triage: waits for a person to verify, release or reply"],
      "skip" => ["ghwatch:skip", "c5def5", "ghwatch triage: declined or needs no work"],
      # Closed by triage: it carries no status label.
      "close" => [nil],
      nil => ["ghwatch:untriaged", "ededed", "ghwatch has not judged this issue yet"]
    }.freeze
    MANAGED = (LABELS.values + TRIAGE_LABELS.values.map(&:first)).compact.uniq.freeze

    def initialize(state:, github:, config:, log: Log.new)
      @state = state
      @github = github
      @config = config
      @log = log
      @synced = {}
      @labelled_prs = {}
      # Issues marked for someone else, as the last issue listing showed.
      @handed_off = {}
      # Issues in a milestone that is not active, from the same listing.
      @later = {}
    end

    # How far back the next look for updated issues reaches before the last
    # one, so a clock off by a little misses nothing.
    SINCE_MARGIN = 5 * 60

    # Open issues come with their labels, and of the PRs only those updated on
    # GitHub since the last sync are looked at: ghwatch labels its own changes
    # as they happen, and a person's label edit updates the PR. Closed issues
    # are never looked at; reading each task's issue on its own every poll
    # made hundreds of calls.
    def sync_all
      return unless @config.status_labels?

      started = Time.now
      @handed_off.clear
      @later.clear
      tasks = @state.tasks
      open = open_issues
      open.each do |issue|
        @handed_off[issue["number"]] = Github.hands_off?(issue, viewer: -> { @github.viewer_login })
        @later[issue["number"]] = Github.later_milestone?(issue, active: @config.active_milestones)
        sync_issue_number(issue["number"], current: issue["labels"])
      end
      updated = updated_issues
      return unless updated

      tasks.select(&:pr_number).reject(&:done?).group_by(&:pr_number).each_value do |group|
        sync_pull_request(group.last, current: updated[group.last.pr_number]&.fetch("labels", nil))
      end
      @state.set_setting(SYNCED_AT, started.to_i - SINCE_MARGIN)
      seconds = Time.now - started
      @log.info("status labels took #{seconds.round}s (#{open.size} open issues, #{updated.size} updated)") if seconds >= 30
    end

    def sync_assessment(number)
      return unless @config.status_labels?

      sync_issue_number(number)
    end

    def sync(task)
      return unless @config.status_labels?

      sync_issue_number(task.issue_number) if task.issue_number
      sync_pull_request(task)
    end

    private

    SYNCED_AT = "status_labels_synced_at"

    def open_issues
      @github.open_issues
    rescue => e
      @log.warn("could not list open issues for status labels: #{e.message}")
      []
    end

    # Open issues and PRs updated since the last sync, by number; nil when
    # GitHub could not be read, so the next sync looks as far back again.
    def updated_issues
      since = @state.setting(SYNCED_AT)&.to_i
      @github.open_items_updated_since(since).to_h { |item| [item["number"], item] }
    rescue => e
      @log.warn("could not list updated issues for status labels: #{e.message}")
      nil
    end

    # current: the issue's labels when already known, to skip a write that
    # would change nothing. Without them, an issue this process labelled the
    # same way is left alone.
    def sync_issue_number(number, current: nil)
      label, color, description = issue_label(number)
      return if current.nil? && @synced.key?(number) && @synced[number] == label

      names = current&.map { |item| item.is_a?(Hash) ? item["name"] : item }
      unless names && (names & MANAGED) == [label].compact
        @github.sync_issue_state_label(number, label: label, managed_labels: MANAGED, color: color, description: description)
      end
      @synced[number] = label
    rescue => e
      @log.warn("[issue-#{number}] could not sync status label: #{e.message}")
    end

    # An active task shows its state. Otherwise the newer of the last task's
    # end and the triage assessment wins: triage judges an issue again after
    # its task, and a task started from an assessment ends after it.
    # An issue someone else took carries none of ghwatch's labels; their
    # assignment or the hands-off label says who has it.
    def issue_label(number)
      tasks = @state.tasks.select { |task| task.issue_number == number }
      active = tasks.reverse.find { |task| !task.done? }
      return task_label(active.display_state) if active
      return [nil] if @handed_off[number]
      return TRIAGE_LABELS["deferred"] if @later[number]

      last = tasks.last
      assessment = @state.assessment(number)
      return [nil] if last&.metadata&.dig("handed_off") && !(assessment && assessment[:updated_at].to_i >= last.metadata["state_since"].to_i)
      if assessment && (last.nil? || assessment[:updated_at].to_i >= last.metadata["state_since"].to_i)
        TRIAGE_LABELS.fetch(assessment[:status], TRIAGE_LABELS[nil])
      elsif last
        task_label(last.state)
      else
        TRIAGE_LABELS[nil]
      end
    end

    def task_label(state) = [LABELS.fetch(state), color_for(state), "ghwatch task state: #{state}"]

    def sync_pull_request(task, current: nil)
      previous = @labelled_prs[task.id]
      # A task that moved to another PR (or lost its PR) leaves the old one.
      label_pull_request(previous, nil) if previous && previous != task.pr_number
      @labelled_prs[task.id] = task.pr_number
      return unless task.pr_number

      active = @state.tasks.reverse.find { |candidate| candidate.pr_number == task.pr_number && !candidate.done? }
      label_pull_request(task.pr_number, PR_STATES[(active || task).display_state], current: current)
    end

    def label_pull_request(number, status, current: nil)
      key = "pr-#{number}"
      label = status && LABELS.fetch(status)
      if current
        names = current.map { |item| item.is_a?(Hash) ? item["name"] : item }
        return @synced[key] = status if (names & MANAGED) == [label].compact
      elsif @synced.key?(key) && @synced[key] == status
        return
      end

      @github.sync_issue_state_label(number, label: label, managed_labels: MANAGED,
        color: color_for(status.to_s), description: "ghwatch task state: #{status}")
      @synced[key] = status
    rescue => e
      @log.warn("[pr-#{number}] could not sync status label: #{e.message}")
    end

    def color_for(state)
      return "d876e3" if Task::HUMAN_STATES.include?(state) || state == "waiting_for_author"
      return "0e8a16" if state == "done"

      "1d76db"
    end
  end
end
