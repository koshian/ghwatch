# frozen_string_literal: true

require "json"

module Ghwatch
  class BuildCache
    def initialize(root, log:, command: Command.new)
      @command = command
      @root = root
      @log = log
    end

    def with_slot(settings, task_id, cwd)
      return yield({}) unless settings["enabled"]

      identity = [task_id, File.expand_path(cwd), File.stat(cwd).ino].join("\n")
      # Refresh slots last used with workspace-only cleanup, even for the same task.
      identity += "\ncargo-local-v1" if settings.fetch("env").key?("CARGO_TARGET_DIR")
      slots = (1..settings.fetch("slots", 2)).map { |i| @root.join("slot-#{i}") }
      # Affinity is a hint. Only the lock grants exclusive use.
      preferred = slots.find { |slot| owner(slot) == identity }
      slots.unshift(slots.delete(preferred)) if preferred
      slots.each do |slot|
        FileUtils.mkdir_p(slot)
        File.open(slot.join(".lock"), "a") do |lock|
          next unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          env = settings.fetch("env").transform_values { |value| value.gsub("{cache}") { slot.to_s } }
          if env.key?("CARGO_TARGET_DIR") && owner(slot) != identity && slot.join("target").exist?
            unless clean_local_packages(slot, cwd)
              @log.warn("[#{task_id}] cannot refresh local Cargo packages, using local build paths")
              return yield({})
            end
          end
          slot.join(".owner").write(identity)
          @log.info("[#{task_id}] using build cache #{slot.basename}")
          return yield(env)
        end
      end
      @log.info("[#{task_id}] all build caches busy, using local build paths")
      yield({})
    end

    private

    # Source mtimes can predate the last build in another checkout.
    def clean_local_packages(slot, cwd)
      target = slot.join("target")
      return false if target.symlink? || slot.symlink?

      # --workspace misses path dependencies such as [patch.crates-io] overrides.
      metadata = @command.run("cargo", "metadata", "--format-version", "1", "--frozen", "--all-features", chdir: cwd)
      unless metadata.success?
        @log.warn(metadata.stderr)
        return false
      end
      packages = JSON.parse(metadata.stdout).fetch("packages").filter_map do |package|
        package.fetch("name") if package.fetch("source").nil?
      end
      # Without any -p arguments Cargo would clean the entire profile.
      return false if packages.empty?

      selectors = packages.uniq.flat_map { |name| ["-p", name] }
      %w[dev release].all? do |profile|
        result = @command.run("cargo", "clean", "--frozen", "--profile", profile,
          "--target-dir", target.to_s, *selectors, chdir: cwd)
        @log.warn(result.text) unless result.success?
        result.success?
      end
    rescue ChildProcess::LaunchError, Errno::ENOENT, JSON::ParserError, KeyError, TypeError => e
      @log.warn(e.message)
      false
    end

    def owner(slot)
      slot.join(".owner").read
    rescue Errno::ENOENT
      nil
    end
  end
end
