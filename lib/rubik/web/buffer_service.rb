# frozen_string_literal: true

module Rubik
  module Web
    class BufferService
      def initialize(session)
        @session = session
      end

      def snapshot
        @session.with_buffer_lock { snapshot_under_lock }
      end

      # Caller must hold @session.with_buffer_lock (e.g. a turn running
      # a bang command); avoids re-entering the non-reentrant turn mutex.
      def snapshot_under_lock
        dirty = sorted_dirty_files
        diff = buffer_manager.diff_all
        {
          session_id: @session.id,
          dirty_files: dirty,
          diff: diff,
          stats: diff_stats(diff, dirty.size)
        }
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
          apply_under_lock(paths: paths, force: force)
        end
      end

      # Caller must hold @session.with_buffer_lock (e.g. a turn running
      # !apply). Publishes the same buffer_updated event as #apply.
      def apply_under_lock(paths: nil, force: false)
        raise Session::DisposedError, "Cannot modify buffer because session #{@session.id} is disposed." if @session.disposed?

        target_paths = normalize_paths(paths, for_write: true)
        result = if target_paths && target_paths.empty?
                   { applied: [], conflicts: [], dirty_files: sorted_dirty_files }
                 else
                   apply_locked(target_paths, force: force)
                 end
        publish_buffer_updated("apply", result) unless target_paths && target_paths.empty?
        result
      rescue Rubik::Buffer::InvalidPathError => e
        raise ArgumentError, e.message
      end

      def discard(paths: nil)
        ensure_mutable!
        should_publish = false

        result = @session.with_buffer_lock do
          ensure_mutable!
          target_paths = if paths.nil?
                           buffer_manager.dirty_files.keys.sort
                         else
                           normalize_paths(paths, for_write: false)
                         end
          if target_paths.empty?
            { discarded: [], dirty_files: sorted_dirty_files }
          else
            should_publish = true
            discarded = target_paths.filter_map do |rel_path|
              next unless buffer_manager.dirty_files.key?(rel_path)

              buffer_manager.discard(rel_path)
            end
            { discarded: discarded, dirty_files: sorted_dirty_files }
          end
        rescue Rubik::Buffer::InvalidPathError => e
          raise ArgumentError, e.message
        end

        publish_buffer_updated("discard", result) if should_publish
        result
      end

      private

      def apply_locked(target_paths, force:)
        policy = force ? "overwrite" : nil
        applied = buffer_manager.apply!(target_paths, policy: policy)
        sync_shell(applied)
        {
          applied: applied,
          conflicts: format_conflicts(buffer_manager.last_conflicts),
          dirty_files: sorted_dirty_files
        }
      rescue Rubik::Buffer::ApplyFailedError => e
        # Partial apply: files already flushed to disk must be synced too.
        sync_shell(e.applied)
        {
          applied: e.applied,
          conflicts: format_conflicts(e.conflicts),
          skipped: e.skipped,
          failed: e.failed,
          error: e.message,
          dirty_files: sorted_dirty_files
        }
      end

      # Disk apply already succeeded; a sync failure must not turn the
      # response into an error that hides the applied files from the browser.
      def sync_shell(applied)
        Rubik::ShellSync.call(@session.shell, applied)
      rescue StandardError => e
        Rubik::Log.warn(:web, "[BufferService] post-apply shell sync failed: #{e.class}: #{e.message}") if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
        nil
      end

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
