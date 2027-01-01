# frozen_string_literal: true

require "fileutils"

module Rubik
  module Web
    # Confinement and bounded retention for web-managed default snapshot
    # directories (~/.rubik/snapshots/web-<id>). Extended by SessionBoot so
    # explicit deletion and retention share a single confinement path.
    module SnapshotRetention
      # extend self (rather than module_function) keeps the instance methods
      # public so SessionBoot can extend this module with public singletons.
      extend self # rubocop:disable Style/ModuleFunction

      def default_snapshot_root
        File.expand_path(File.join(Rubik::Platform.home_dir, ".rubik", "snapshots"))
      end

      def default_snapshot_dir_for(id)
        File.join(default_snapshot_root, "web-#{id}")
      end

      # Removes only a web-managed default snapshot directory on explicit
      # session deletion. Refuses symlinks and anything outside the default
      # snapshots root so an embedder-supplied or tampered path is never erased.
      def remove_default_snapshot_dir(id)
        real_target = confined_default_snapshot_target(id)
        return false unless real_target

        FileUtils.rm_rf(real_target)
        true
      rescue SystemCallError
        false
      end

      # Bounded retention for default web-<id> snapshot dirs kept for
      # crash-durable resume after dispose/LRU eviction. Only orphans (ids not
      # in except_ids) whose newest snapshot activity is older than +ttl+
      # seconds, or that exceed +max_dirs+ overall, are removed oldest first.
      # Confinement is identical to #remove_default_snapshot_dir: every victim
      # goes through it, so symlinks and paths outside the root are skipped.
      # +ttl+ is required so an unintended call can never prune by age 0.
      def prune_default_snapshot_dirs(ttl:, except_ids: [], now: Time.now, max_dirs: nil)
        root = default_snapshot_root
        return 0 unless File.directory?(root)

        real_root = File.realpath(root)
        protected_ids = Array(except_ids).map(&:to_s)
        cutoff = now.to_f - ttl.to_f
        entries = Dir.children(real_root).filter_map do |name|
          next unless name.start_with?("web-")

          id = name.delete_prefix("web-")
          next unless Session::ID_PATTERN.match?(id)

          real_target = confined_default_snapshot_target(id, root: real_root)
          next unless real_target

          mtime = snapshot_dir_mtime(real_target)
          next unless mtime

          { id: id, mtime: mtime.to_f }
        end

        orphans = entries.reject { |entry| protected_ids.include?(entry[:id]) }
        expired, survivors = orphans.partition { |entry| entry[:mtime] < cutoff }
        excess = max_dirs ? [entries.size - expired.size - max_dirs, 0].max : 0
        excess_victims = survivors.min_by(excess) { |entry| entry[:mtime] } || []
        (expired + excess_victims).count { |entry| remove_default_snapshot_dir(entry[:id]) }
      rescue SystemCallError
        0
      end

      # Canonical path of a web-managed default snapshot dir, or nil when the
      # id is invalid, the entry is a symlink, or its realpath escapes the
      # default snapshots root. Shared by explicit deletion and retention.
      def confined_default_snapshot_target(id, root: default_snapshot_root)
        return nil unless Session::ID_PATTERN.match?(id.to_s)

        expected_name = "web-#{id}"
        target = File.join(root, expected_name)
        return nil unless File.exist?(target) && !File.symlink?(target)

        real_root = File.realpath(root)
        real_target = File.realpath(target)
        return nil unless File.directory?(real_target)
        return nil unless File.basename(real_target) == expected_name && File.dirname(real_target) == real_root

        real_target
      rescue SystemCallError
        nil
      end

      # Last snapshot activity in a confined dir: newest valid *.zdeflate
      # file mtime, or the directory mtime when no snapshot files exist.
      def snapshot_dir_mtime(dir)
        newest = File.lstat(dir).mtime
        Dir.children(dir).each do |name|
          next unless name.end_with?(".zdeflate")
          next unless Rubik::Buffer::SnapshotStore::SNAPSHOT_ID_PATTERN.match?(name.delete_suffix(".zdeflate"))

          stat = File.lstat(File.join(dir, name))
          next unless stat.file?

          newest = stat.mtime if stat.mtime > newest
        end
        newest
      rescue SystemCallError
        nil
      end
    end
  end
end
