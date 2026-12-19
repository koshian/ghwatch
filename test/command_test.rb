# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class CommandTest < Minitest::Test
  def test_linux_write_counts_include_waited_children
    skip unless File.readable?("/proc/self/io") && RUBY_PLATFORM.include?("linux")

    Dir.mktmpdir do |dir|
      result = Ghwatch::Command.new.run("sh", "-c", "sleep 0.1; dd if=/dev/zero of=data bs=4096 count=2; echo done",
        chdir: dir, measure_writes: true)
      assert result.success?, result.text
      assert_equal "done\n", result.stdout
      assert_kind_of Integer, result.write_bytes
      assert_kind_of Integer, result.cancelled_write_bytes
      assert_operator result.cpu_ms, :>=, 0
      assert_operator result.peak_rss_kib, :>, 0
      # A tmpfs does not charge storage writes.
      assert_operator result.write_bytes, :>=, 8192 if result.write_bytes.positive?
    end
  end

  def test_measurement_does_not_extend_command_timeout
    result = Ghwatch::Command.new.run("sleep", "10", timeout: 0.2, measure_writes: true)
    assert result.timed_out
    assert_nil result.write_bytes
  end

  def test_child_pwd_matches_its_working_directory
    Dir.mktmpdir("ghwatch-command") do |directory|
      command = Ghwatch::Command.new(log: Ghwatch::Log.new(StringIO.new))
      result = command.run("sh", "-c", 'printf "%s" "$PWD"', chdir: directory)
      assert_equal File.expand_path(directory), result.stdout
    end
  end
end
