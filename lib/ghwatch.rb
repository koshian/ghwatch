# frozen_string_literal: true

require_relative "ghwatch/version"
require_relative "ghwatch/self_update"
require_relative "ghwatch/duration"
require_relative "ghwatch/log"
require_relative "ghwatch/agent_progress"
require_relative "ghwatch/command"
require_relative "ghwatch/process_reaper"
require_relative "ghwatch/project"
require_relative "ghwatch/config"
require_relative "ghwatch/prompt_store"
require_relative "ghwatch/result"
require_relative "ghwatch/github"
require_relative "ghwatch/task"
require_relative "ghwatch/task_locks"
require_relative "ghwatch/task_snapshot"
require_relative "ghwatch/repository_state"
require_relative "ghwatch/estimates"
require_relative "ghwatch/release_categories"
require_relative "ghwatch/state_store"
require_relative "ghwatch/status_labels"
require_relative "ghwatch/test_builds"
require_relative "ghwatch/context_builder"
require_relative "ghwatch/human_channel"
require_relative "ghwatch/worktree_manager"
require_relative "ghwatch/runners/base"
require_relative "ghwatch/runners/claude"
require_relative "ghwatch/runners/codex"
require_relative "ghwatch/runners/opencode"
require_relative "ghwatch/role_runner"
require_relative "ghwatch/jev"
require_relative "ghwatch/issue_references"
require_relative "ghwatch/issue_screening"
require_relative "ghwatch/issue_triage"
require_relative "ghwatch/review_intake"
require_relative "ghwatch/actions/base"
require_relative "ghwatch/actions/worker"
require_relative "ghwatch/actions/reviewer"
require_relative "ghwatch/actions/finalizer"
require_relative "ghwatch/actions/splitter"
require_relative "ghwatch/state_machine"
require_relative "ghwatch/observer"
require_relative "ghwatch/task_engine"
require_relative "ghwatch/test_build_watcher"
require_relative "ghwatch/lane"
require_relative "ghwatch/scheduler"
require_relative "ghwatch/doctor"
require_relative "ghwatch/status"
require_relative "ghwatch/cli"

module Ghwatch
  # The command line ghwatch was started with, for restarting itself.
  def self.argv = @argv ||= []

  def self.argv=(argv)
    @argv = argv
  end
end
