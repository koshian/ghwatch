# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

class RunnerResultTest < Minitest::Test
  def invoke(output, exit_code: 0, timed_out: false)
    command = Minitest::Mock.new
    result = Ghwatch::Command::Result.new(argv: [], stdout: output, stderr: "", exit_code: exit_code, timed_out: timed_out)
    command.expect(:run, result) { |*args, **options| true }
    runner = Ghwatch::Runners::OpenCode.new(
      settings: {"command" => "opencode", "capacity_patterns" => ["capacity"]}, command: command
    )
    invocation = runner.run(model: "test", prompt: "test", cwd: ".")
    command.verify
    invocation
  end

  def test_successful_review_is_not_discarded_due_to_words_in_inspected_code
    output = <<~TEXT
      const COMMAND_CAPACITY: usize = 128;
      quota handling and rate limits were reviewed
      GHWATCH_RESULT_BEGIN
      {"status":"changes_requested","body":"Fix the lifecycle"}
      GHWATCH_RESULT_END
    TEXT
    result = invoke(output)
    assert result.success?
    assert_nil result.error_kind
    assert_equal "changes_requested", Ghwatch::Result.parse(result.output).fetch("status")
    refute invoke(output, exit_code: 1).success?
    assert_equal "timeout", invoke(output, timed_out: true).error_kind
  end

  def test_capacity_and_quota_failures_without_a_result_still_allow_fallback
    assert_equal "capacity", invoke("capacity unavailable", exit_code: 1).error_kind
    assert_equal "quota", invoke("quota exceeded").error_kind
    assert_equal "quota", invoke("quota exceeded\nGHWATCH_RESULT_BEGIN\ninvalid JSON\nGHWATCH_RESULT_END").error_kind
  end

  def test_claude_weekly_session_and_5_hour_limits_fall_back_to_luna
    ["You've hit your weekly limit · resets 6am (Asia/Tokyo)",
      "You've hit your session limit · resets 7:50pm (Asia/Tokyo)",
      "You've hit your 5-hour limit · resets 4:10pm (Asia/Tokyo)",
      "You've hit your daily limit · resets 9am (Asia/Tokyo)"].each do |message|
      [0, 1].each do |exit_code|
        [false, true].each do |stderr|
          command = Minitest::Mock.new
          limited = Ghwatch::Command::Result.new(argv: [], stdout: stderr ? "" : message,
            stderr: stderr ? message : "", exit_code: exit_code, timed_out: false)
          output = "GHWATCH_RESULT_BEGIN\n{\"status\":\"continue\"}\nGHWATCH_RESULT_END\n"
          success = Ghwatch::Command::Result.new(argv: [], stdout: output, stderr: "", exit_code: 0, timed_out: false)
          command.expect(:run, limited) { |*args, **options| args.first == "claude" && args.include?("sonnet") }
          command.expect(:run, success) { |*args, **options| args.first == "codex" && args.include?("gpt-6-luna") }
          config = Ghwatch::Config.new({"roles" => {"worker" => {"models" => [
            {"runner" => "claude", "model" => "sonnet", "fallback_on" => ["quota"]},
            {"runner" => "codex", "model" => "gpt-6-luna"}
          ]}}})
          prompts = Object.new
          def prompts.compose(role, context:) = "prompt"
          runner = Ghwatch::RoleRunner.new(config: config, command: command, prompt_store: prompts,
            log: Ghwatch::Log.new(StringIO.new))

          outcome = runner.run("worker", context: "context", cwd: ".")

          assert outcome.success?, message
          assert_equal "gpt-6-luna", outcome.model
          refute_nil outcome.seconds, "the time both runs took"
          command.verify
        end
      end
    end
  end

  def test_codex_runs_without_its_sandbox_unless_one_is_configured
    argv = lambda do |settings|
      seen = nil
      command = Object.new
      command.define_singleton_method(:run) do |*args, **options|
        seen = args
        Ghwatch::Command::Result.new(argv: args, stdout: "", stderr: "", exit_code: 0, timed_out: false)
      end
      Ghwatch::Runners::Codex.new(settings: {"command" => "codex"}.merge(settings), command: command)
        .run(model: "gpt-6-luna", prompt: "p", cwd: ".", extra_args: ["--extra"])
      seen
    end
    assert_equal %w[codex exec --model gpt-6-luna --dangerously-bypass-approvals-and-sandbox --color never --json --extra -], argv.call({})
    assert_equal %w[codex exec --model gpt-6-luna --sandbox workspace-write --color never --json --extra -],
      argv.call("sandbox" => "workspace-write")
  end
end
