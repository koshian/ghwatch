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
      Ghwatch::Command::Result.new(argv: argv, stdout: output, stderr: "", timed_out: false, exit_code: 0,
        write_bytes: options.fetch(:measure_writes) ? 4096 : nil, cancelled_write_bytes: 0).tap do
        @env = options.fetch(:env)
      end
    end

    def command.env = @env
    roles = %w[worker reviewer deep_reviewer splitter].to_h do |role|
      [role, {"models" => [{"runner" => "codex", "model" => "test"}]}]
    end
    config = Ghwatch::Config.new({"roles" => roles, "build_cache" => @settings})
    path = @dir.join("state.sqlite3")
    runner = Ghwatch::RoleRunner.new(config: config, command: command, prompt_store: prompts,
      log: @log, build_cache: @cache, state: Ghwatch::StateStore.new(path))
    task = Ghwatch::Task.for_issue(1, branch: "branch", worktree: @dir)
    roles.each_key do |role|
      runner.run(role, context: "", cwd: @dir, task: task)
      assert_equal role != "splitter", command.env.key?("CARGO_TARGET_DIR")
      assert command.env.key?(Ghwatch::ProcessReaper::VARIABLE)
    end
    Sequel.sqlite(path.to_s) do |db|
      rows = db[:agent_runs].order(:id).all
      assert_equal roles.keys, rows.map { |row| row[:role] }
      assert_equal %w[cold cold cold disabled], rows.map { |row| row[:cache] }
      assert rows.all? { |row| row[:task_id] == task.id && row[:write_bytes] == 4096 }
    end
  end

  def test_legacy_owner_refreshes_only_local_packages_once
    slot = @dir.join("cache/slot-1")
    slot.join("target").mkpath
    slot.join(".owner").write(["task", @dir, @dir.stat.ino].join("\n"))
    calls = []
    metadata = JSON.generate(packages: [
      {name: "app", source: nil}, {name: "helper", source: nil},
      {name: "external", source: "registry+https://example.org"},
      {name: "upstream", source: "git+https://example.org/repo"}
    ])
    command = Object.new
    command.define_singleton_method(:run) do |*args, **|
      calls << args
      Ghwatch::Command::Result.new(argv: args, stdout: metadata, stderr: "", timed_out: false, exit_code: 0)
    end
    cache = Ghwatch::BuildCache.new(slot.parent, log: @log, command: command)
    2.times do
      cache.with_slot(@settings, "task", @dir) { |env| assert_equal slot.join("target").to_s, env["CARGO_TARGET_DIR"] }
    end
    assert_equal %w[metadata clean clean], calls.map { |args| args[1] }
    calls.drop(1).each do |args|
      assert_equal %w[app helper], args.each_cons(2).filter_map { |flag, value| value if flag == "-p" }
    end
  end

  def test_missing_metadata_falls_back_without_claiming_slot
    slot = @dir.join("cache/slot-1")
    slot.join("target").mkpath
    slot.join(".owner").write("previous")
    @cache.with_slot(@settings, "new", @dir) { |env| assert_empty env }
    assert_equal "previous", slot.join(".owner").read
  end

  def test_workspace_switch_reuses_only_unchanged_nonmember_patches
    command = Ghwatch::Command.new
    skip unless command.executable?("cargo")
    [["a", "one", "cold"], ["b", "one", "vendor"], ["a", "two", "refresh"],
      ["b", "one", "refresh"]].each do |name, value, decision|
      cwd = @dir.join(name)
      cwd.join("app/src").mkpath
      cwd.join("vendor/helper/src").mkpath
      cwd.join("Cargo.toml").write(<<~TOML)
        [workspace]
        members = ["app"]
        resolver = "2"
        [patch.crates-io]
        ghwatch-helper = { path = "vendor/helper" }
      TOML
      cwd.join("app/Cargo.toml").write(<<~TOML)
        [package]
        name = "example"
        version = "0.1.0"
        edition = "2021"
        [dependencies]
        ghwatch-helper = "0.1"
      TOML
      cwd.join("vendor/helper/Cargo.toml").write("[package]\nname='ghwatch-helper'\nversion='0.1.0'\nedition='2021'\n")
      main = cwd.join("app/src/main.rs")
      helper = cwd.join("vendor/helper/src/lib.rs")
      main.write(%(fn main(){println!("#{name} {}", ghwatch_helper::VALUE);}))
      helper.write(%(pub const VALUE: &str = "#{value}";))
      File.utime(1, 1, main, helper)
      assert command.run("cargo", "generate-lockfile", "--offline", chdir: cwd).success?
      @cache.with_slot(@settings, name, cwd) do |env, actual|
        assert_equal decision, actual
        assert_equal @dir.join("cache/slot-1/target").to_s, env["CARGO_TARGET_DIR"], @output.string
        %w[dev release].each do |profile|
          result = command.run("cargo", "run", "--frozen", "--profile", profile, chdir: cwd, env: env)
          assert result.success?, result.text
          assert_equal "#{name} #{value}", result.stdout.strip, profile
          if decision == "vendor"
            refute_includes result.stderr, "Compiling ghwatch-helper"
          else
            assert_includes result.stderr, "Compiling ghwatch-helper"
          end
        end
      end
    end
  end

  def test_edited_then_restored_vendor_and_interrupted_runs_require_refresh
    @dir.join("vendor").mkpath
    source = @dir.join("vendor/lib.rs")
    source.write("original")
    @dir.join("Cargo.toml").write("")
    @dir.join("Cargo.lock").write("")
    @cache.with_slot(@settings, "task", @dir) do
      source.write("modified")
      restored = @dir.join("original")
      restored.write("original")
      restored.rename(source)
    end
    marker = @dir.join("cache/slot-1/.owner")
    assert_equal "pending", marker.readlines(chomp: true).last
    assert_raises(RuntimeError) { @cache.with_slot(@settings, "task", @dir) { raise "interrupted" } }
    assert_equal "pending", marker.readlines(chomp: true).last
  end
end
