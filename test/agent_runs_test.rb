# frozen_string_literal: true

require_relative "test_helper"

class AgentRunsTest < Minitest::Test
  RESPONSE = "GHWATCH_RESULT_BEGIN\n{\"status\":\"continue\"}\nGHWATCH_RESULT_END"

  def setup
    @root = Pathname(Dir.mktmpdir)
    git("init", "-q")
    git("commit", "-qm", "start", "--allow-empty")
    @project = Ghwatch::Project.discover(from: @root)
    @project.ensure_runtime_dirs
    @task = Ghwatch::Task.for_issue(7, branch: "test", worktree: @root)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def git(*args)
    stdout, stderr, status = Open3.capture3("git", "-C", @root.to_s, "-c", "user.name=Test",
      "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false", *args)
    raise stderr unless status.success?
    stdout.strip
  end

  def run_worker(context, &agent)
    config = Ghwatch::Config.new({"roles" => {"worker" => {"models" => [
      {"runner" => "claude", "model" => "sonnet", "fallback_on" => ["quota"]},
      {"runner" => "codex", "model" => "luna"}
    ]}}})
    command = Ghwatch::Command.new
    command.define_singleton_method(:run) do |*args, **options|
      next super(*args, **options) if args.first == "git"

      output, code = agent.call(args, options.fetch(:stdin))
      Ghwatch::Command::Result.new(argv: args, stdout: output, stderr: "", timed_out: false, exit_code: code || 0)
    end
    prompts = Ghwatch::PromptStore.new(project: @project, config: config)
    @state ||= Ghwatch::StateStore.new(@project.state_path)
    Ghwatch::RoleRunner.new(config: config, command: command, prompt_store: prompts,
      log: Ghwatch::Log.new(StringIO.new), state: @state).run("worker", context: context, cwd: @root, task: @task)
  end

  def test_each_attempt_has_its_own_usage_result_and_committed_diff
    before = git("rev-parse", "HEAD")
    outcome = run_worker("非公開の指示") do |argv, prompt|
      if argv.first == "claude"
        assert_includes argv.join(" "), "--output-format json"
        next [JSON.generate(type: "result", is_error: true, result: "You've hit your session limit"), 1]
      end
      assert_includes argv, "--json"
      @prompt = prompt
      @root.join("file").write("new\n")
      @root.join("binary").binwrite("\0data")
      git("add", "file", "binary")
      git("commit", "-qm", "change")
      [
        {type: "item.completed", item: {type: "agent_message", text: RESPONSE}},
        {type: "item.completed", item: {type: "command_execution", aggregated_output: RESPONSE.sub("continue", "merge")}},
        {type: "turn.completed", usage: {input_tokens: 123, cached_input_tokens: 70, output_tokens: 11}}
      ].map(&:to_json).join("\n")
    end
    assert outcome.success?
    assert_equal "continue", outcome.data.fetch("status")
    @state.record_agent_run(task_id: "other")
    json, = capture_io { Dir.chdir(@root) { Ghwatch::CLI.start(%w[runs issue-7 --diff]) } }
    refute_includes json, "非公開の指示"
    rows = json.lines.map { |line| JSON.parse(line, symbolize_names: true) }
    assert_equal 2, rows.size
    first, second = rows
    assert_equal ["quota", 1, nil, before], first.values_at(:error_kind, :exit_code, :input_tokens, :head_after)
    assert_equal 0, first.dig(:diff, :files)
    assert_equal [nil, 0, "continue", 123, 70, 11], second.values_at(:error_kind, :exit_code, :result_status,
      :input_tokens, :cached_input_tokens, :output_tokens)
    assert_equal [before, git("rev-parse", "HEAD")], second.values_at(:head_before, :head_after)
    assert_equal({files: 2, additions: 1, deletions: 0, binary_files: 1}, second[:diff])
    assert_equal @prompt.bytesize, second[:prompt_bytes]
    assert_equal Digest::SHA256.hexdigest(@prompt), second[:prompt_sha256]
    assert_equal first[:prompt_version], second[:prompt_version]
  end

  def test_template_identity_and_protocol_errors
    usage = {input_tokens: 10, cache_read_input_tokens: 20, cache_creation_input_tokens: 5, output_tokens: 6}
    run_worker("first") { JSON.generate(type: "result", result: RESPONSE, usage: usage) }
    run_worker("second") { RESPONSE }
    @project.prompt_dir.mkpath
    @project.prompt_dir.join("worker.md").write("short")
    outcome = run_worker("second") { JSON.generate(type: "result", result: "missing markers", usage: usage) }
    refute outcome.success?
    first, second, third = @state.agent_runs
    assert_equal [35, 20, 5, 6], first.values_at(:input_tokens, :cached_input_tokens, :cache_creation_tokens, :output_tokens)
    refute_nil first[:prompt_version]
    assert_equal first[:prompt_version], second[:prompt_version]
    refute_equal first[:prompt_sha256], second[:prompt_sha256]
    assert_nil second[:input_tokens]
    refute_equal second[:prompt_version], third[:prompt_version]
    assert_equal ["protocol", 0, nil, 35], third.values_at(:error_kind, :exit_code, :result_status, :input_tokens)
  end

  def test_previous_attempts_survive_migration_and_missing_objects
    Sequel.sqlite(@project.state_path.to_s) do |db|
      db.create_table(:agent_runs) do
        primary_key :id
        Integer :write_bytes
      end
      db[:agent_runs].insert(write_bytes: 1024)
    end
    2.times { Ghwatch::StateStore.new(@project.state_path) }
    state = Ghwatch::StateStore.new(@project.state_path)
    old = state.agent_runs.first
    assert_equal 1024, old[:write_bytes]
    assert_nil old.fetch(:prompt_version)
    assert_nil Ghwatch::RepositoryState.diff_stats(command: Ghwatch::Command.new, cwd: @root,
      before: "a" * 40, after: git("rev-parse", "HEAD"))
  end

  def test_launch_errors_are_recorded_and_propagated
    assert_raises(Errno::ENOENT) { run_worker("test") { raise Errno::ENOENT } }
    assert_equal "exception", @state.agent_runs.first[:error_kind]
  end

  def test_metrics_failure_does_not_retry_successful_work
    @state = Ghwatch::StateStore.new(@project.state_path)
    def @state.record_agent_run(**) = raise("database unavailable")

    assert run_worker("test") { RESPONSE }.success?
  end

  def test_failed_codex_turn_retains_limit_diagnostic_and_ignores_intermediate_messages
    outcome = run_worker("test") do |argv, _prompt|
      next ["quota exceeded", 1] if argv.first == "claude"

      events = [
        {type: "item.completed", item: {type: "agent_message", text: RESPONSE}},
        {type: "turn.failed", error: {message: "You've hit your usage limit. Try again in 20 minutes."}}
      ]
      [events.map(&:to_json).join("\n"), 1]
    end
    assert_equal "quota", outcome.error_kind
    assert_includes outcome.error, "20 minutes"
    assert_equal %w[quota quota], @state.agent_runs.map { |row| row[:error_kind] }
  end
end
