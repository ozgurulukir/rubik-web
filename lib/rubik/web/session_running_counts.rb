# frozen_string_literal: true

module Rubik
  module Web
    # Live running-work counts for Session#status (issue #92).
    #
    # Each counter reads only per-session state (subagent supervisor,
    # task manager, approval broker) and is computed outside
    # Session's @state_mutex so the status read stays non-mutating
    # (inv.3) and never holds the session lock while acquiring the
    # subsystems' own locks. Every counter is nil-safe and rescues
    # to 0, so a broken or torn-down subsystem degrades to "unknown
    # work is not fabricated" instead of failing the status read.
    module SessionRunningCounts
      # Counting semantics for "running work" (deliberately stricter
      # than the stage-4 presenter bucket of the same name). Unlike
      # PartialPresenters::Subagents#classify_state, which groups
      # pending/queued/spawning/waiting/canceling as a visual
      # "waiting" badge, every still-dispatched unit here counts as
      # running work: it occupies the session/supervisor and would be
      # orphaned by parking, so a truthful status surface must not
      # report zero while such work exists. Error/parked-budget and
      # terminal states (completed/failed/disposed/reaped) never
      # count; a bare paused state with no resumed work in flight
      # does not count either.
      SUBAGENT_ERROR_STATE = /error|fail|paused_error|budget_exhausted|auto_apply/
      SUBAGENT_RUNNING_STATE = /(^|_)(running|active|executing|pending|queued|spawning|waiting|canceling)$/
      ZERO_RUNNING_COUNTS = { running_subagents: 0, running_tasks: 0, pending_approvals: 0 }.freeze

      private

      def running_counts(disposed)
        return ZERO_RUNNING_COUNTS.dup if disposed

        counts = {
          running_subagents: count_running_subagents,
          running_tasks: count_running_tasks,
          pending_approvals: count_pending_approvals
        }
        # Dispose race guard: @disposed was read under @state_mutex
        # before the (lock-free) count pass, so a teardown landing in
        # between could otherwise pair disposed:false with live
        # counts from half-torn-down subsystems. Re-checking via
        # #disposed? here takes @state_mutex fresh (we are outside
        # it), so there is no non-reentrant deadlock; a disposed
        # result always reports zero counts instead of stale work.
        disposed? ? ZERO_RUNNING_COUNTS.dup : counts
      rescue StandardError
        ZERO_RUNNING_COUNTS.dup
      end

      # Direct uncapped count over supervisor.list: no LIVE_LIMIT
      # truncation (50+ units must not under-report) and no
      # sanitize/truncate serialization cost per status read.
      def count_running_subagents
        supervisor = @subagent_supervisor
        return 0 if supervisor.nil? || !supervisor.respond_to?(:list)

        Array(supervisor.list).count { |entry| running_subagent_entry?(entry) }
      rescue StandardError
        0
      end

      def running_subagent_entry?(entry)
        state = subagent_state_text(entry)
        return false if state.empty? || SUBAGENT_ERROR_STATE.match?(state)

        SUBAGENT_RUNNING_STATE.match?(state)
      end

      def subagent_state_text(entry)
        raw = if entry.is_a?(Hash)
                entry[:state] || entry["state"] || entry[:status] || entry["status"]
              elsif entry.respond_to?(:state)
                entry.state
              elsif entry.respond_to?(:to_h)
                data = entry.to_h
                data.is_a?(Hash) ? (data[:state] || data["state"] || data[:status] || data["status"]) : nil
              end
        raw.to_s.downcase
      rescue StandardError
        ""
      end

      def count_running_tasks
        manager = @task_manager
        return 0 if manager.nil? || !manager.respond_to?(:list)

        Array(manager.list).count { |task| running_task?(task) }
      rescue StandardError
        0
      end

      def running_task?(task)
        raw_status = if task.respond_to?(:status)
                       task.status
                     elsif task.is_a?(Hash)
                       task[:status] || task["status"]
                     end
        raw_status.to_s.downcase == "running"
      end

      # ApprovalBroker exposes pending entries only; there is no
      # dedicated count API, so size the live pending list.
      def count_pending_approvals
        broker = @approval_broker
        return 0 if broker.nil?
        return 0 unless broker.respond_to?(:pending)

        [Array(broker.pending).size, 0].max
      rescue StandardError
        0
      end
    end
  end
end
