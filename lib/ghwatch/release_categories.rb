# frozen_string_literal: true

require "yaml"

module Ghwatch
  # The labels that sort merged PRs into the sections of GitHub's generated
  # release notes, as the repository's .github/release.yml defines them.
  # ghwatch puts one on an issue when triage judges it, carries it to the PR,
  # and corrects it after review; a label a person put is kept. A repository
  # without such a file gets no labels.
  class ReleaseCategories
    PATHS = %w[.github/release.yml .github/release.yaml].freeze
    # ghwatch's own labels sort tasks, not changes.
    TASK_LABELS = /\A(?:ghwatch:|size:|estimate:)/
    REFRESH = 3600

    def initialize(github:, state:, log: Log.new, clock: -> { Time.now.to_i })
      @github = github
      @state = state
      @log = log
      @clock = clock
      @list = nil
      @read_at = nil
    end

    # [{"label", "section", "description"}], read again once in a while so
    # an edited release.yml or label description is picked up.
    def list
      return @list if @list && @clock.call - @read_at < REFRESH

      @read_at = @clock.call
      @list = read
    rescue => e
      @log.warn("could not read the release note categories: #{e.message}")
      @list ||= []
    end

    def enabled? = !list.empty?

    def labels = list.map { |category| category["label"] }

    def label?(label) = labels.include?(label.to_s)

    # The category labels among an item's labels.
    def of(item_labels) = Array(item_labels).map { |label| label.is_a?(Hash) ? label["name"] : label.to_s } & labels

    # Puts the label on an issue or PR. A category label ghwatch did not put
    # is a person's, and stays; one ghwatch put gives way to the new one.
    # mine: false records the label as a person's (one carried over from an
    # issue a person labelled). Returns the label the item ends up with.
    def apply(number, label, mine: true)
      return nil unless label?(label)

      present = of(@github.labels_of(number))
      owned = @state.setting(key(number))
      theirs = present - [owned]
      return keep_theirs(number, owned, present, theirs) unless theirs.empty?
      return label if present == [label]

      @github.remove_issue_label(number, owned) if owned && present.include?(owned) && owned != label
      category = list.find { |item| item["label"] == label }
      description = category["description"].empty? ? category["section"] : category["description"]
      @github.add_issue_label(number, label, color: "ededed", description: description[0, 100])
      @state.set_setting(key(number), mine ? label : "")
      @log.info("[##{number}] labelled #{label} for the release notes")
      label
    rescue => e
      @log.warn("[##{number}] could not label it #{label} for the release notes: #{e.message}")
      nil
    end

    # Whether ghwatch put the item's category label, rather than a person.
    def mine?(number, label) = @state.setting(key(number)) == label

    private

    # A person's label wins, and ghwatch's beside it goes.
    def keep_theirs(number, owned, present, theirs)
      if owned && present.include?(owned)
        @github.remove_issue_label(number, owned)
        @state.set_setting(key(number), "")
      end
      theirs.first
    end

    def key(number) = "release_category:#{number}"

    def read
      text = PATHS.lazy.filter_map { |path| @github.default_branch_file(path) }.first
      return [] unless text

      config = YAML.safe_load(text) || {}
      categories = Array(config.dig("changelog", "categories")).select { |category| category.is_a?(Hash) }
      described = @github.repository_labels.to_h { |item| [item["name"], item["description"]] }
      categories.flat_map do |category|
        Array(category["labels"]).map(&:to_s).reject { |label| label == "*" || label.match?(TASK_LABELS) }.map do |label|
          {"label" => label, "section" => category["title"].to_s, "description" => described[label].to_s.strip}
        end
      end.uniq { |category| category["label"] }
    end
  end
end
