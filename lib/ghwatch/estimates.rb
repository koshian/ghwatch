# frozen_string_literal: true

module Ghwatch
  # How big an issue's work is, on one scale for triage's estimate and for
  # what it turned out to be once done, so the two can be compared. Both and
  # the verdict are labels on the issue, so closed issues can be searched by
  # them (`label:size:3 label:estimate:under is:closed`).
  module Estimates
    STEPS = [1, 2, 3, 5, 8, 13].freeze
    # The numbers between the steps, kept for when it is hard to choose.
    RANGE = (1..13)
    SPLIT = 13

    SCALE = <<~TEXT
      Size is the work the issue takes to finish, all its PRs together, review rounds and
      checks included, as a developer would spend it. Use 1, 2, 3, 5, 8 or 13: 1 is done
      right away (a wording or one-line fix); 5 takes about half a day (5 to 6 hours); 13 is
      reserved for work that must be split into separate issues. Use an intermediate size (4, 6, 7, 9
      to 12) only when you cannot choose between them.
    TEXT

    # A developer's hours for each step, as the scale describes them. Agents
    # are faster than that, so agent time beyond it says the issue is larger
    # than estimated.
    HOURS = {1 => 1, 2 => 2, 3 => 3, 5 => 6, 8 => 12, 13 => 24}.freeze

    SIZE_LABELS = RANGE.map { |size| "size:#{size}" }.freeze
    ACTUAL_LABELS = RANGE.map { |size| "actual:#{size}" }.freeze
    VERDICTS = {
      "hit" => ["estimate:hit", "0e8a16", "ghwatch: the work took the estimated size"],
      "under" => ["estimate:under", "d93f0b", "ghwatch: the work took more than estimated"],
      "over" => ["estimate:over", "fbca04", "ghwatch: the work took less than estimated"],
      "split" => ["estimate:split", "5319e7", "ghwatch: split into smaller issues, which carry their own estimates"]
    }.freeze
    VERDICT_LABELS = VERDICTS.values.map(&:first).freeze

    module_function

    # An integer in range, or nil for anything else.
    def size(value)
      number = Integer(value, exception: false) if value.is_a?(Integer) || value.is_a?(String)
      number if number && RANGE.cover?(number)
    end

    def labelled_size(issue)
      Array(issue["labels"]).filter_map do |label|
        name = label.is_a?(Hash) ? label["name"] : label
        size(name.to_s[/\Asize:(\d+)\z/, 1])
      end.max
    end

    def verdict(estimated, actual)
      return nil unless estimated && actual
      return "hit" if estimated == actual

      (actual > estimated) ? "under" : "over"
    end

    def label_size(github, number, size)
      github.sync_issue_state_label(number, label: "size:#{size}", managed_labels: SIZE_LABELS, color: "bfd4f2",
        description: "ghwatch estimate of the work (1, 2, 3, 5, 8, 13)")
    end

    def label_outcome(github, number, actual, verdict)
      github.sync_issue_state_label(number, label: "actual:#{actual}", managed_labels: ACTUAL_LABELS, color: "d4c5f9",
        description: "ghwatch: the size the work turned out to be")
      label_verdict(github, number, verdict) if verdict
    end

    def label_verdict(github, number, verdict)
      label, color, description = VERDICTS.fetch(verdict)
      github.sync_issue_state_label(number, label: label, managed_labels: VERDICT_LABELS, color: color, description: description)
    end

    # Agent time spent beyond what the estimated size takes a developer, as a
    # line for the worker; nil while within it.
    def overrun(estimate)
      size = estimate && estimate[:size]
      return nil unless size

      hours = HOURS.fetch(STEPS.find { |step| step >= size } || SPLIT)
      seconds = estimate[:effort].fetch("seconds", {}).values.sum
      return nil if seconds <= hours * 3600

      "Agents have spent #{(seconds / 3600.0).round(1)} hours on this issue, more than a developer would " \
        "for its estimated size #{size} (about #{hours} hours)."
    end

    # What the finalizer is told about the work, to judge its actual size.
    def summary(estimate)
      return "No estimate or effort was recorded for this issue." unless estimate

      effort = estimate[:effort]
      lines = []
      lines << "Estimated size: #{estimate[:size]} (#{estimate[:basis]})" if estimate[:size]
      seconds = effort.fetch("seconds", {})
      runs = effort.fetch("runs", {})
      unless seconds.empty?
        lines << "Agent time by role: " + seconds.map { |role, total| "#{role} #{(total / 60.0).round} min in #{runs[role]} run(s)" }.join(", ")
      end
      pull_requests = Array(effort["pull_requests"])
      lines << "Pull requests: #{pull_requests.map { |number| "##{number}" }.join(", ")}" unless pull_requests.empty?
      lines.join("\n")
    end
  end
end
