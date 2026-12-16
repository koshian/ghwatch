# frozen_string_literal: true

module Ghwatch
  # The current state of the issues and pull requests an issue mentions as
  # #N. What an issue waits for is usually named that way; without its state
  # a model cannot tell whether the wait is over. One instance serves one
  # triage run, reusing each lookup until ghwatch closes the issue.
  class IssueReferences
    MAX = 30
    MENTION = /(?<![\w\/&])#(\d+)\b/
    # A task list item, `- [ ] #N` or `- [x] #N`: in a parent issue these
    # name the child issues it waits for, so they are looked up first.
    TASK_ITEM = /^\s*[-*+]\s+\[[ xX]\]/

    # lookup: number -> state of the issue or PR #number.
    def initialize(lookup:, log: Log.new)
      @lookup = lookup
      @log = log
      @cache = {}
    end

    def invalidate(number)
      @cache.delete(number)
    end

    def for(issue, comments: Array(issue["comments"]))
      text = ([issue["body"]] + comments.map { |comment| comment["body"] }).join("\n")
      tasks = text.each_line.grep(TASK_ITEM).join
      numbers = (tasks.scan(MENTION).flatten.map(&:to_i) | Github.split_dependencies(issue) |
        text.scan(MENTION).flatten.map(&:to_i)) - [issue["number"]]
      for_numbers(numbers)
    end

    def for_numbers(numbers)
      numbers.first(MAX).filter_map do |number|
        @cache.fetch(number) { @cache[number] = lookup(number) }
      end
    end

    private

    def lookup(number)
      @lookup.call(number)
    rescue => e
      @log.warn("could not read the state of ##{number}: #{e.message}")
      nil
    end
  end
end
