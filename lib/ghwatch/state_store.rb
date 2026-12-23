# frozen_string_literal: true

require "json"
require "fileutils"
require "sequel"

module Ghwatch
  class StateStore
    attr_writer :status_labels

    def initialize(path)
      FileUtils.mkdir_p(File.dirname(path))
      @db = Sequel.sqlite(path.to_s)
      migrate!
    end

    def tasks
      @db[:tasks].order(:created_at).all.map { |row| Task.from_row(row) }
    end

    def task(id)
      row = @db[:tasks].where(id: id).first
      row && Task.from_row(row)
    end

    def task_for_issue(number)
      row = @db[:tasks].where(issue_number: number).exclude(state: "done").first
      row && Task.from_row(row)
    end

    def task_for_pr(number)
      row = @db[:tasks].where(pr_number: number).exclude(state: "done").first
      row && Task.from_row(row)
    end

    def save_task(task)
      row = task.to_row.merge(updated_at: Time.now.to_i)
      existing = @db[:tasks].where(id: task.id).first

      if existing
        @db[:tasks].where(id: task.id).update(row)
      else
        @db[:tasks].insert(row.merge(created_at: Time.now.to_i))
      end

      @status_labels&.sync(task)
      task
    end

    def assessments
      @db[:issue_assessments].all.each_with_object({}) do |row, result|
        result[row[:issue_number]] = deserialize_assessment(row)
      end
    end

    def assessment(number)
      row = @db[:issue_assessments].where(issue_number: number).first
      row && deserialize_assessment(row)
    end

    # issue_updated_at: the issue's updatedAt when it was read, so triage can
    # tell from the issue list alone that nothing happened since.
    # size: triage's estimate of the work (see Estimates); nil keeps the one
    # saved before, as when screening settles an issue.
    def save_assessment(number, status:, reason:, comment:, signature:, at: Time.now.to_i, issue_updated_at: nil,
      size: nil, size_basis: nil, wait_for: nil)
      row = {
        issue_number: number,
        status: status,
        wait_for: wait_for,
        reason: reason,
        comment: comment,
        issue_signature: signature,
        issue_updated_at: issue_updated_at,
        updated_at: at
      }
      if size
        row[:size] = size
        row[:size_basis] = size_basis
      end

      if @db[:issue_assessments].where(issue_number: number).first
        @db[:issue_assessments].where(issue_number: number).update(row)
      else
        @db[:issue_assessments].insert(row)
      end

      @status_labels&.sync_assessment(number)
    end

    # The issue was read again and nothing triage judges by had changed.
    def touch_assessment(number, signature:, issue_updated_at:)
      @db[:issue_assessments].where(issue_number: number).update(issue_signature: signature, issue_updated_at: issue_updated_at)
    end

    # The estimate an issue was started with, what its work took, and how
    # big that turned out to be: one row per issue, however many PRs it took.
    def estimate(number)
      row = @db[:estimates].where(issue_number: number).first
      row&.merge(effort: JSON.parse(row[:effort_json] || "{}"))
    end

    def estimates
      @db[:estimates].order(:issue_number).all.map { |row| row.merge(effort: JSON.parse(row[:effort_json] || "{}")) }
    end

    # The first start counts: an issue that needs another PR keeps the
    # estimate it was started with.
    def start_estimate(number, size:, basis:, at: Time.now.to_i)
      return if @db[:estimates].where(issue_number: number).first

      @db[:estimates].insert(issue_number: number, size: size, basis: basis, started_at: at, effort_json: "{}")
    end

    # The splitter corrected a provisional 13 before handing off a single PR.
    # Keep the effort already spent, including the split assessment itself.
    def revise_split_estimate(number, size:, basis:)
      transaction do
        @db[:issue_assessments].where(issue_number: number, status: %w[split ready])
          .update(status: "ready", reason: basis, size: size, size_basis: basis)
        @db[:estimates].where(issue_number: number, size: Estimates::SPLIT, verdict: nil)
          .update(size: size, basis: basis)
      end
    end

    # Adds an agent run to the issue's effort: seconds and runs per role, and
    # the PRs worked on.
    def add_effort(number, role:, seconds:, pr_number: nil)
      transaction do
        row = @db[:estimates].where(issue_number: number).first
        unless row
          @db[:estimates].insert(issue_number: number, started_at: Time.now.to_i, effort_json: "{}")
          row = @db[:estimates].where(issue_number: number).first
        end
        effort = JSON.parse(row[:effort_json] || "{}")
        (effort["seconds"] ||= {})[role] = effort["seconds"].fetch(role, 0) + seconds.to_i
        (effort["runs"] ||= {})[role] = effort["runs"].fetch(role, 0) + 1
        effort["pull_requests"] = (Array(effort["pull_requests"]) | [pr_number]).sort if pr_number
        @db[:estimates].where(issue_number: number).update(effort_json: JSON.generate(effort))
      end
    end

    def complete_estimate(number, actual_size:, actual_basis:, verdict:, at: Time.now.to_i)
      unless @db[:estimates].where(issue_number: number).first
        @db[:estimates].insert(issue_number: number, effort_json: "{}")
      end
      @db[:estimates].where(issue_number: number)
        .update(actual_size: actual_size, actual_basis: actual_basis, verdict: verdict, completed_at: at)
    end

    def setting(key)
      @db[:settings].where(key: key.to_s).get(:value)
    end

    def set_setting(key, value)
      dataset = @db[:settings].where(key: key.to_s)
      if dataset.first
        dataset.update(value: value.to_s)
      else
        @db[:settings].insert(key: key.to_s, value: value.to_s)
      end
    end

    def record_agent_run(**attributes)
      @db[:agent_runs].insert(attributes)
    end

    def agent_runs(task_id: nil)
      rows = @db[:agent_runs].order(:id)
      rows = rows.where(task_id: task_id) if task_id
      # Release the SQLite read lock before the caller starts any Git diffs.
      rows.all
    end

    def recent_agent_writes
      since = Time.now.to_i - 86_400
      totals = @db[:agent_runs].where { started_at + seconds >= since }.select {
        [count(id).as(:runs), count(write_bytes).as(:measured),
          sum(write_bytes).as(:written), sum(cancelled_write_bytes).as(:cancelled)]
      }
      totals.first
    end

    def transaction(&block)
      @db.transaction(&block)
    end

    private

    def migrate!
      @db.create_table?(:tasks) do
        String :id, primary_key: true
        Integer :issue_number
        Integer :pr_number
        String :state, null: false
        String :branch
        String :worktree
        String :last_issue_signature
        String :last_pr_signature
        String :last_review_signature
        String :human_marker
        Integer :retry_at
        Integer :attempts, null: false, default: 0
        String :last_model
        String :last_error, text: true
        String :metadata_json, text: true, null: false, default: "{}"
        Integer :created_at, null: false
        Integer :updated_at, null: false
        index :issue_number
        index :pr_number
        index :state
      end

      @db.create_table?(:issue_assessments) do
        Integer :issue_number, primary_key: true
        String :status, null: false
        String :reason, text: true
        String :comment, text: true
        String :issue_signature
        Integer :updated_at, null: false
      end

      unless @db[:issue_assessments].columns.include?(:issue_updated_at)
        @db.alter_table(:issue_assessments) { add_column :issue_updated_at, String }
      end

      unless @db[:issue_assessments].columns.include?(:wait_for)
        @db.alter_table(:issue_assessments) { add_column :wait_for, String }
      end

      unless @db[:issue_assessments].columns.include?(:size)
        @db.alter_table(:issue_assessments) do
          add_column :size, Integer
          add_column :size_basis, String, text: true
        end
      end

      @db.create_table?(:estimates) do
        Integer :issue_number, primary_key: true
        Integer :size
        String :basis, text: true
        Integer :started_at
        String :effort_json, text: true, null: false, default: "{}"
        Integer :actual_size
        String :actual_basis, text: true
        String :verdict
        Integer :completed_at
      end

      @db.create_table?(:agent_runs) do
        primary_key :id
        String :task_id
        String :role
        String :runner
        String :model
        Integer :started_at
        Integer :seconds
        String :cache
        Integer :write_bytes
        Integer :cancelled_write_bytes
      end

      # Nullable so attempts recorded by older versions remain distinguishable.
      columns = @db[:agent_runs].columns
      strings = %i[prompt_version prompt_sha256 head_before head_after result_status error_kind task_state] - columns
      integers = %i[prompt_bytes input_tokens cached_input_tokens cache_creation_tokens output_tokens
        exit_code cpu_ms peak_rss_kib issue_number pr_number] - columns
      unless strings.empty? && integers.empty?
        @db.alter_table(:agent_runs) do
          strings.each { |name| add_column name, String }
          integers.each { |name| add_column name, Integer }
        end
      end

      @db.create_table?(:settings) do
        String :key, primary_key: true
        String :value, text: true
      end
    end

    def deserialize_assessment(row)
      {
        status: row[:status],
        wait_for: row[:wait_for],
        reason: row[:reason],
        comment: row[:comment],
        issue_signature: row[:issue_signature],
        issue_updated_at: row[:issue_updated_at],
        updated_at: row[:updated_at],
        size: row[:size],
        size_basis: row[:size_basis]
      }
    end
  end
end
