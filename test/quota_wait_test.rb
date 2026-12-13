# frozen_string_literal: true

require_relative "test_helper"
require "ostruct"
require "stringio"

# An agent CLI out of its quota says when it comes back. That model is not
# run again before then, and when every model a role may use is out, the
# work waits until the first is back instead of trying every retry_after.
class QuotaWaitTest < Minitest::Test
  NOW = Time.new(2026, 12, 11, 10, 0, 0, "+09:00")

  def test_the_time_a_cli_says_it_comes_back_is_read
    {
      "You've hit your 5-hour limit · resets 11am (Asia/Tokyo)" => Time.new(2026, 12, 11, 11, 0, 0, "+09:00"),
      "You've hit your session limit · resets 7:50pm (Asia/Tokyo)" => Time.new(2026, 12, 11, 19, 50, 0, "+09:00"),
      "You've hit your weekly limit · resets 6am (Asia/Tokyo)" => Time.new(2026, 12, 12, 6, 0, 0, "+09:00"),
      "You've hit your weekly limit · resets Dec 13, 6am (Asia/Tokyo)" => Time.new(2026, 12, 13, 6, 0, 0, "+09:00"),
      "ERROR: You've hit your usage limit. Upgrade to Pro or try again at 11:49 AM." => Time.new(2026, 12, 11, 11, 49, 0, "+09:00"),
      "ERROR: You've hit your usage limit. Try again in 2 days 3 hours 4 minutes." => NOW + 2 * 86_400 + 3 * 3600 + 4 * 60,
      "Claude AI usage limit reached|1796983200" => Time.at(1_796_983_200)
    }.each do |message, expected|
      assert_equal expected.to_i, Ghwatch::QuotaReset.parse("progress...\n#{message}\n", now: NOW), message
    end
    assert_nil Ghwatch::QuotaReset.parse("quota exceeded", now: NOW)
    assert_nil Ghwatch::QuotaReset.parse("the cache resets 5pm every day\nquota exceeded", now: NOW),
      "only lines about the limit are read"
    assert_nil Ghwatch::QuotaReset.parse("You've used 90% of your weekly limit · resets 11:20pm (Asia/Tokyo)", now: NOW),
      "a warning that the limit is near is not read"
    assert_equal (NOW + 300).to_i, Ghwatch::QuotaReset.parse("You've hit your 5-hour limit · resets 9:59am (Asia/Tokyo)", now: NOW),
      "a time that just passed is that one, a little late, not tomorrow's"
    assert_equal (NOW + 300).to_i, Ghwatch::QuotaReset.parse("ERROR: You've hit your usage limit. Try again at 10:00 AM.", now: NOW)
  end

  def test_a_warning_that_the_limit_is_near_is_not_being_out_of_quota
    runner = Ghwatch::Runners::Claude.new(settings: {"command" => "claude"}, command: nil)
    result = ->(text) { Ghwatch::Command::Result.new(argv: [], stdout: "not json", stderr: text, exit_code: 1, timed_out: false) }
    assert_equal "command", runner.send(:classify, result.("You've used 90% of your weekly limit · resets 11:20pm"))
    assert_equal "command", runner.send(:classify, result.("Approaching usage limit · resets 11:20pm"))
    assert_equal "quota", runner.send(:classify, result.("You've hit your weekly limit · resets 6am (Asia/Tokyo)"))
  end

  class Command
    attr_reader :runs

    def initialize(outputs)
      @outputs = outputs
      @runs = []
    end

    def run(*args, **)
      model = args[args.index("--model") + 1]
      @runs << model
      Ghwatch::Command::Result.new(argv: args, stdout: "", stderr: @outputs.fetch(model), exit_code: 1, timed_out: false)
    end
  end

  def roles(command, limits)
    config = Ghwatch::Config.new({"roles" => {"worker" => {"models" => [
      {"runner" => "claude", "model" => "opus", "fallback_on" => ["quota"]},
      {"runner" => "claude", "model" => "sonnet"}
    ]}}})
    prompts = Object.new
    def prompts.compose(role, context:) = "prompt"
    Ghwatch::RoleRunner.new(config: config, command: command, prompt_store: prompts, log: Ghwatch::Log.new(StringIO.new),
      limits: limits, clock: -> { NOW.to_i })
  end

  def test_models_out_of_quota_are_not_run_until_they_are_back_and_the_role_says_when
    limits = Ghwatch::ModelLimits.new(clock: -> { NOW.to_i })
    command = Command.new("opus" => "You've hit your 5-hour limit · resets 10:50am (Asia/Tokyo)",
      "sonnet" => "You've hit your session limit · resets 10:30am (Asia/Tokyo)")
    outcome = roles(command, limits).run("worker", context: "", cwd: ".")
    assert_equal %w[opus sonnet], command.runs
    assert_equal "quota", outcome.error_kind
    assert_equal Time.new(2026, 12, 11, 10, 30, 0, "+09:00").to_i, outcome.retry_at, "when the first model is back"
    assert_equal "You've hit your session limit · resets 10:30am (Asia/Tokyo)", limits.said("claude", "sonnet")

    outcome = roles(command, limits).run("worker", context: "", cwd: ".")
    assert_equal %w[opus sonnet], command.runs, "neither is run again before it is back"
    assert_equal Time.new(2026, 12, 11, 10, 30, 0, "+09:00").to_i, outcome.retry_at
  end

  def test_a_model_is_tried_again_within_an_hour_whatever_its_cli_said
    limits = Ghwatch::ModelLimits.new(clock: -> { NOW.to_i })
    command = Command.new("opus" => "You've hit your weekly limit · resets Dec 13, 6am (Asia/Tokyo)",
      "sonnet" => "You've hit your weekly limit · resets Dec 13, 6am (Asia/Tokyo)")
    outcome = roles(command, limits).run("worker", context: "", cwd: ".")
    assert_equal NOW.to_i + 3600, outcome.retry_at
    assert_equal NOW.to_i + 3600, limits.until("claude", "opus")
  end

  def test_a_model_out_of_quota_is_skipped_for_the_next_one
    limits = Ghwatch::ModelLimits.new(clock: -> { NOW.to_i })
    limits.limit("claude", "opus", NOW.to_i + 3600)
    command = Command.new("sonnet" => "connection reset")
    outcome = roles(command, limits).run("worker", context: "", cwd: ".")
    assert_equal %w[sonnet], command.runs
    assert_equal "command", outcome.error_kind
    assert_nil outcome.retry_at, "sonnet may run; the task is tried again as usual"
  end

  def test_a_limit_without_a_time_lasts_retry_after
    limits = Ghwatch::ModelLimits.new(clock: -> { NOW.to_i })
    command = Command.new("opus" => "quota exceeded", "sonnet" => "quota exceeded")
    outcome = roles(command, limits).run("worker", context: "", cwd: ".")
    assert_equal NOW.to_i + 600, outcome.retry_at
  end

  def test_the_task_waits_until_a_model_is_back
    machine = Ghwatch::StateMachine.new(github: nil, config: OpenStruct.new(retry_after: 600), human_channel: nil,
      log: Ghwatch::Log.new(StringIO.new))
    task = Ghwatch::Task.for_issue(3, branch: "b", worktree: nil)
    back = Time.now.to_i + 5 * 3600
    machine.apply_result(task, "worker", "failed", retry_at: back)
    assert_equal ["implementing", back], [task.state, task.retry_at]

    machine.apply_result(task, "worker", "failed")
    assert_in_delta Time.now.to_i + 600, task.retry_at, 5
  end
end
