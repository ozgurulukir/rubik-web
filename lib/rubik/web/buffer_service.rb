# frozen_string_literal: true

module Rubik
  module Web
    class BufferService
      def initialize(session)
        @session = session
      end

      def snapshot
        @session.with_buffer_lock do
          dirty = sorted_dirty_files
          diff = buffer_manager.diff_all
          {
            session_id: @session.id,
            dirty_files: dirty,
            diff: diff,
            stats: diff_stats(diff, dirty.size)
          }
        end
      end

      # Line counts parsed from the unified diff (excluding +++/--- headers
      # before the first @@ hunk header, so content lines like +++added
      # still count) so clients can render a summary without re-parsing
      # the diff text.
      def diff_stats(diff, file_count)
        additions = 0
        deletions = 0
        seen_hunk = false
        diff.to_s.each_line do |line|
          if line.start_with?("diff --git")
            seen_hunk = false
            next
          end

          if line.start_with?("@@")
            seen_hunk = true
            next
          end

          next if !seen_hunk && line.start_with?("+++", "---")

          additions += 1 if line.start_with?("+")
          deletions += 1 if line.start_with?("-")
        end
        { files: file_count, additions: additions, deletions: deletions }
      end

      def apply(paths: nil, force: false)
        ensure_mutable!

        @session.with_buffer_lock do
          ensure_mutable!
          target_paths = normalize_paths(paths, for_write: true)
          return { applied: [], conflicts: [], dirty_files: sorted_dirty_files } if target_paths && target_paths.empty?

          policy = force ? "overwrite" : nil

          applied = buffer_manager.apply!(target_paths, policy: policy)
          conflicts = format_conflicts(buffer_manager.last_conflicts)
          dirty = sorted_dirty_files

          result = {
            applied: applied,
            conflicts: conflicts,
            dirty_files: dirty
          }
          publish_buffer_updated("apply", result)
          result
        rescue Rubik::Buffer::ApplyFailedError => e
          conflicts = format_conflicts(e.conflicts)
          dirty = sorted_dirty_files
          result = {
            applied: e.applied,
            conflicts: conflicts,
            skipped: e.skipped,
            failed: e.failed,
            error: e.message,
            dirty_files: dirty
          }
          publish_buffer_updated("apply", result)
          result
        rescue Rubik::Buffer::InvalidPathError => e
          raise ArgumentError, e.message
        end
      end

      def discard(paths: nil)
        ensure_mutable!

        @session.with_buffer_lock do
          ensure_mutable!
          target_paths = if paths.nil?
                           buffer_manager.dirty_files.keys.sort
                         else
                           normalize_paths(paths, for_write: false)
                         end
          return { discarded: [], dirty_files: sorted_dirty_files } if target_paths.empty?

          discarded = target_paths.filter_map do |rel_path|
            next unless buffer_manager.dirty_files.key?(rel_path)

            buffer_manager.discard(rel_path)
          end

          result = {
            discarded: discarded,
            dirty_files: sorted_dirty_files
          }
          publish_buffer_updated("discard", result)
          result
        rescue Rubik::Buffer::InvalidPathError => e
          raise ArgumentError, e.message
        end
      end

      private

      def buffer_manager
        @session.buffer_manager
      end

      def ensure_mutable!
        raise Session::DisposedError, "Cannot modify buffer because session #{@session.id} is disposed." if @session.disposed?
        raise Session::TurnInProgressError, "Cannot modify buffer while a turn is active for session #{@session.id}." if @session.turn_active?
      end

      def sorted_dirty_files
        buffer_manager.dirty_files.keys.sort
      end

      def normalize_paths(paths, for_write:)
        return nil if paths.nil?
        raise ArgumentError, "Paths must be an Array of relative file paths." unless paths.is_a?(Array)

        paths.map do |path|
          str = path.to_s
          raise ArgumentError, "Path cannot be blank." if str.strip.empty?

          buffer_manager.sanitize_path(str, for_write: for_write)
        end.uniq
      end

      def format_conflicts(conflict_paths)
        Array(conflict_paths).map do |rel_path|
          { path: rel_path, reason: "modified_on_disk" }
        end
      end

      def publish_buffer_updated(action, payload)
        @session.broadcaster.publish(
          event: "buffer_updated",
          data: payload.merge(session_id: @session.id, action: action)
        )
      end
    end
  end
end
