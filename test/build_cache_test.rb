# frozen_string_literal: true

require_relative "test_helper"

class BuildCacheTest < Minitest::Test
  def setup
    @dir = Pathname(Dir.mktmpdir)
    @output = StringIO.new
    @log = Ghwatch::Log.new(@output)
    @cache = Ghwatch::BuildCache.new(@dir.join("cache"), log: @log)
    @settings = {"enabled" => true, "slots" => 2, "env" => {"CARGO_TARGET_DIR" => "{cache}/target"}}
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_exclusive_slots_affinity_and_exception_release
    @cache.with_slot({}, "disabled", @dir) { |env| assert_empty env }
    refute @dir.join("cache").exist?
    second = nil
    assert_raises(RuntimeError) do
      @cache.with_slot(@settings, "one", @dir) do |first|
        @cache.with_slot(@settings, "two", @dir) do |env|
          second = env
          refute_equal first, second
          @cache.with_slot(@settings, "three", @dir) { |busy| assert_empty busy }
          raise "interrupt"
        end
      end
    end
    @cache.with_slot(@settings, "two", @dir) { |env| assert_equal second, env }
  end

  def test_invalid_settings
    [{"enabled" => "yes"}, {"slots" => 0}, {"env" => {"CARGO_TARGET_DIR" => "/tmp"}}, {"env" => {}}].each do |bad|
      assert_raises(Ghwatch::Config::Error) { Ghwatch::Config.new({"build_cache" => @settings.merge(bad)}) }
    end
  end

  def test_only_build_roles_receive_the_slot_environment
    prompts = Object.new
    def prompts.compose(role, context:) = "prompt"
    command = Object.new
    def command.run(*argv, **options)
      output = "GHWATCH_RESULT_BEGIN\n{\"status\":\"continue\"}\nGHWATCH_RESULT_END\n"
      Ghwatch::Command::Result.new(argv: argv, stdout: output, stderr: "", timed_out: false, exit_code: 0).tap do
        @env = options.fetch(:env)
      end
    end

    def command.env = @env
    roles = %w[worker reviewer deep_reviewer splitter].to_h do |role|
      [role, {"models" => [{"runner" => "codex", "model" => "test"}]}]
    end
    config = Ghwatch::Config.new({"roles" => roles, "build_cache" => @settings})
    runner = Ghwatch::RoleRunner.new(config: config, command: command, prompt_store: prompts, log: @log, build_cache: @cache)
    task = Ghwatch::Task.for_issue(1, branch: "branch", worktree: @dir)
    roles.each_key do |role|
      runner.run(role, context: "", cwd: @dir, task: task)
      assert_equal role != "splitter", command.env.key?("CARGO_TARGET_DIR")
      assert command.env.key?(Ghwatch::ProcessReaper::VARIABLE)
    end
  end

  def test_workspace_switch_rebuilds_older_sources
    command = Ghwatch::Command.new
    skip unless command.executable?("cargo")
    %w[a b a].each do |name|
      cwd = @dir.join(name)
      cwd.join("src").mkpath
      cwd.join("Cargo.toml").write("[package]\nname='example'\nversion='0.1.0'\nedition='2021'\n")
      source = cwd.join("src/main.rs")
      source.write(%(fn main(){println!("#{name}");}))
      File.utime(1, 1, source)
      assert command.run("cargo", "generate-lockfile", "--offline", chdir: cwd).success?
      @cache.with_slot(@settings, name, cwd) do |env|
        assert_equal @dir.join("cache/slot-1/target").to_s, env["CARGO_TARGET_DIR"], @output.string
        result = command.run("cargo", "run", "--offline", chdir: cwd, env: env)
        assert result.success?, result.text
        assert_equal name, result.stdout.strip
      end
    end
  end
end
