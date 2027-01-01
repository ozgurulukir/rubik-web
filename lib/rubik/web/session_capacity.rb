# frozen_string_literal: true

module Rubik
  module Web
    # Bounded session capacity with LRU eviction and in-flight creation
    # accounting. Included by SessionManager, which supplies @mutex, @sessions,
    # @shutting_down, #max_sessions, and the SessionLimitError / ShutdownError
    # exception classes.
    module SessionCapacity
      def initialize_capacity
        @last_used = {}
        @access_seq = 0
        @pending_creates = 0
        @creating_ids = {}
      end

      # Records a read of a live session so it is not picked for LRU eviction.
      # Disposed registrations are left untouched so pruning prefers them.
      def touch_locked(id)
        @access_seq += 1
        @last_used[id] = @access_seq
      end

      def prune_disposed_locked
        @sessions.each_key do |id|
          session = @sessions[id]
          next unless session.disposed?

          @sessions.delete(id)
          @last_used.delete(id)
        end
      end

      def eviction_candidate_id_locked
        candidates = @sessions.reject do |id, session|
          id == @default_id || session.disposed? || busy_session?(session)
        end
        return nil if candidates.empty?

        candidates.min_by { |id, _session| @last_used.fetch(id, 0) }&.first
      end

      # Reserves one creation slot, evicting the least recently used idle
      # session(s) when at capacity. The slot is only counted once eviction
      # disposal has succeeded so a failed dispose never leaks a reservation.
      # Must be called without holding @mutex (victims are disposed outside it).
      def reserve_session_slot!
        attempts = 0
        loop do
          attempts += 1
          raise capacity_error if attempts > max_sessions + 2

          victim = @mutex.synchronize do
            raise SessionManager::ShutdownError, SessionManager::SHUTDOWN_MESSAGE if @shutting_down

            prune_disposed_locked
            if @sessions.size + @pending_creates < max_sessions
              @pending_creates += 1
              return
            end

            victim_id = eviction_candidate_id_locked
            raise capacity_error unless victim_id

            @last_used.delete(victim_id)
            @sessions.delete(victim_id)
          end

          # A turn or background work may have started after the victim was
          # selected but before disposal; put it back as MRU and try another.
          if busy_session?(victim)
            restore_victim!(victim)
            next
          end

          begin
            victim.dispose!
          rescue StandardError => e
            warn_eviction_failure(e)
            # Keep the still-live session registered (as MRU) so capacity
            # accounting stays honest and another candidate can be evicted.
            restore_victim!(victim)
          end
        end
      end

      def release_slot!
        @mutex.synchronize { release_slot_locked! }
      end

      def release_slot_locked!
        @pending_creates -= 1 if @pending_creates.positive?
      end

      private

      # A parked session with an active turn, running subagents/tasks, or
      # pending approvals owns in-flight work that disposal would orphan.
      # Session#status is the single source of truth for running counts (#92)
      # so eviction protection and the status surface cannot diverge.
      def busy_session?(session)
        session.turn_active? || running_work?(session)
      end

      def running_work?(session)
        state = session.status
        state[:running_subagents].to_i.positive? ||
          state[:running_tasks].to_i.positive? ||
          state[:pending_approvals].to_i.positive?
      end

      # Protects in-flight create ids from retention pruning: their snapshot
      # dir already exists on disk before the Session is registered.
      def mark_creating!(key)
        @mutex.synchronize { @creating_ids[key] = @creating_ids.fetch(key, 0) + 1 }
      end

      def unmark_creating!(key)
        @mutex.synchronize do
          remaining = @creating_ids.fetch(key, 0) - 1
          remaining.positive? ? @creating_ids[key] = remaining : @creating_ids.delete(key)
        end
      end

      # Lazy on-create prune (not at boot): at boot @sessions is empty, so
      # pruning would erase snapshot dirs of resumable sessions from a prior
      # run. Fail-soft so retention never prevents a session from booting.
      # Must be called while holding @mutex.
      def prune_stale_snapshot_dirs_locked(extra_id = nil)
        return 0 if @shutting_down

        protected_ids = @sessions.keys + @creating_ids.keys
        protected_ids << extra_id.to_s if extra_id
        SessionBoot.prune_default_snapshot_dirs(
          except_ids: protected_ids,
          ttl: SessionManager::SNAPSHOT_RETENTION_TTL,
          max_dirs: SessionManager::MAX_SNAPSHOT_DIRS
        )
      rescue StandardError => e
        warn_snapshot_prune_failure(e)
        0
      end

      def warn_snapshot_prune_failure(error)
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        message = PayloadSanitizer.redact_error_message(error)
        Rubik::Log.warn(:web, "[SessionManager] snapshot retention prune failed: #{error.class}: #{message}")
      rescue StandardError
        nil
      end

      def capacity_error
        SessionManager::SessionLimitError.new("Cannot create session because #{max_sessions} sessions are already in use.")
      end

      def restore_victim!(victim)
        restored = @mutex.synchronize do
          next false if @shutting_down || victim.disposed?
          next false if @sessions[victim.id] && !@sessions[victim.id].disposed?

          @sessions[victim.id] = victim
          touch_locked(victim.id)
          true
        end
        dispose_victim!(victim) unless restored
      end

      def dispose_victim!(victim)
        victim.dispose!
      rescue StandardError => e
        warn_eviction_failure(e)
      end

      def warn_eviction_failure(error)
        Rubik::Log.warn("web", "eviction disposal failed: #{error.class}") if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
      end
    end
  end
end
