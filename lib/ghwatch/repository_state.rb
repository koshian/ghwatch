# frozen_string_literal: true

module Ghwatch
  class RepositoryState
    attr_reader :head, :status

    def self.head(command:, cwd:)
      result = command.run("git", "rev-parse", "HEAD", chdir: cwd, timeout: 30)
      result.stdout.strip if result.success?
    end

    # Historical commits may have been pruned. Keep missing data distinct
    # from attempts with no committed change.
    def self.diff_stats(command:, cwd:, before:, after:)
      return unless [before, after].all? { |oid| /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/.match?(oid) }

      stats = {files: 0, additions: 0, deletions: 0, binary_files: 0}
      return stats if before == after

      result = command.run("git", "diff", "--numstat", "--no-ext-diff", "--no-textconv", before, after, "--",
        chdir: cwd, timeout: 30)
      return unless result.success?

      result.stdout.each_line do |line|
        added, deleted = line.split("\t", 3)
        stats[:files] += 1
        stats[:binary_files] += 1 if added == "-"
        stats[:additions] += added.to_i
        stats[:deletions] += deleted.to_i
      end
      stats
    end

    def self.capture(command:, cwd:)
      head = self.head(command: command, cwd: cwd)
      status = command.run("git", "status", "--porcelain=v1", chdir: cwd, timeout: 30)

      new(
        head: head,
        status: status.success? ? status.stdout : nil
      )
    end

    def initialize(head:, status:)
      @head = head
      @status = status
    end

    def ==(other)
      other.is_a?(RepositoryState) && head == other.head && status == other.status
    end
  end
end
