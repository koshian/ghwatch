# frozen_string_literal: true

require "json"
require "digest/sha2"
require "find"

module Ghwatch
  class BuildCache
    def initialize(root, log:, command: Command.new)
      @command = command
      @root = root
      @log = log
    end

    def with_slot(settings, task_id, cwd)
      return yield({}, "disabled") unless settings["enabled"]

      identity = [task_id, File.expand_path(cwd), File.stat(cwd).ino].join("\n")
      identity += "\ncargo-local-v2" if settings.fetch("env").key?("CARGO_TARGET_DIR")
      slots = (1..settings.fetch("slots", 2)).map { |i| @root.join("slot-#{i}") }
      # Affinity is a hint. Only the lock grants exclusive use.
      preferred = slots.find { |slot| owner(slot).first == identity }
      slots.unshift(slots.delete(preferred)) if preferred
      slots.each do |slot|
        FileUtils.mkdir_p(slot)
        File.open(slot.join(".lock"), "a") do |lock|
          next unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          env = settings.fetch("env").transform_values { |value| value.gsub("{cache}") { slot.to_s } }
          cargo = env.key?("CARGO_TARGET_DIR")
          previous, digest = owner(slot)
          snapshot = vendor_snapshot(cwd) if cargo
          decision = "cold"
          if cargo && slot.join("target").exist?
            reuse = snapshot && digest == snapshot.first
            decision = if previous == identity && digest == snapshot&.first
              "same"
            elsif clean_local_packages(slot, cwd, reuse)
              reuse ? "vendor" : "refresh"
            else
              @log.warn("[#{task_id}] cannot refresh local Cargo packages, using local build paths")
              return yield({}, "fallback")
            end
          end
          # An interrupted run must never authorize reuse on the next checkout.
          marker = slot.join(".owner")
          marker.write("#{identity}\npending")
          @log.info("[#{task_id}] using build cache #{slot.basename} (#{decision})")
          result = yield(env, decision)
          if !snapshot || snapshot == vendor_snapshot(cwd)
            marker.write([identity, snapshot&.first].compact.join("\n"))
          end
          return result
        end
      end
      @log.info("[#{task_id}] all build caches busy, using local build paths")
      yield({}, "busy")
    end

    private

    # Compare actual inputs across checkouts, including untracked changes. Within
    # one run also compare inode/ctime to catch edits reverted after a build.
    def vendor_snapshot(cwd)
      root = File.realpath(cwd)
      vendor = File.join(root, "vendor")
      return unless File.directory?(vendor)

      digest = Digest::SHA256.new
      changes = []
      paths = %w[Cargo.toml Cargo.lock].map { |name| File.join(root, name) }
      Find.find(*paths, vendor, ignore_error: false) do |path|
        stat = File.lstat(path)
        return nil unless stat.directory? || stat.file?

        changes << [stat.ino, stat.ctime]
        digest << path.delete_prefix(root) << "\0" << stat.mode.to_s << "\0"
        digest << Digest::SHA256.file(path).digest if stat.file?
      end
      [digest.hexdigest, changes]
    rescue SystemCallError
      nil
    end

    # Source mtimes can predate the last build in another checkout.
    def clean_local_packages(slot, cwd, reuse_vendor)
      target = slot.join("target")
      return false if target.symlink? || slot.symlink?

      # --workspace misses path dependencies such as [patch.crates-io] overrides.
      metadata = @command.run("cargo", "metadata", "--format-version", "1", "--frozen", "--all-features", chdir: cwd)
      unless metadata.success?
        @log.warn(metadata.stderr)
        return false
      end
      vendor = File.join(File.realpath(cwd), "vendor") + "/"
      packages = JSON.parse(metadata.stdout).fetch("packages").filter_map do |package|
        next unless package.fetch("source").nil?
        next if reuse_vendor && package["manifest_path"].to_s.start_with?(vendor)

        package.fetch("name")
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
      lines = slot.join(".owner").read.lines(chomp: true)
      [lines.first(4).join("\n"), lines[4]]
    rescue Errno::ENOENT
      []
    end
  end
end
