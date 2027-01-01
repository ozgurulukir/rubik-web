# frozen_string_literal: true

require_relative "audit_log"

module Rubik
  module Web
    # Disposal / worker shutdown for Session: cooperative cancellation of
    # the turn worker and teardown of the per-session runtime.
    module SessionDisposal
      def dispose!
        had_active_turn = false
        already_disposed = @state_mutex.synchronize do
          next true if @disposed

          @disposed = true
          had_active_turn = true if @turn_active
          @cancel_requested = true if @turn_active && !@finalizing_turn
          false
        end
        return nil if already_disposed

        # #65: disposing a session with a live turn is a potential anomaly.
        if had_active_turn
          AuditLog.emit(event: :session_disposal_active_turn, result: :anomaly,
                        extra: { session: @id })
        end

        # Cancel cooperative work and pending approvals before tearing down
        # the runtime: the worker observes the token while its context and
        # subagent supervisor are still alive.
        cancel_turn
        @approval_broker&.dispose!
        @broadcaster&.close

        await_worker_shutdown
        @context&.dispose
        @runtime_manager&.dispose!
        nil
      end

      private

      # Waits until the turn slot is released AND the worker thread has
      # exited, so a registration racing with dispose! cannot join after the
      # runtime is gone. Skipped when called from the worker itself to avoid
      # self-deadlock.
      def await_worker_shutdown
        worker = @state_mutex.synchronize { @worker_thread }
        return if worker == Thread.current

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Session::DISPOSE_WORKER_TIMEOUT
        @state_mutex.synchronize do
          while @turn_active
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break if remaining <= 0

            @state_cv.wait(@state_mutex, remaining)
          end
          worker ||= @worker_thread
        end
        return if worker.nil? || worker == Thread.current

        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        worker.join(remaining) if remaining.positive?
        return unless worker.alive?

        AuditLog.emit(event: :session_disposal_timeout, result: :anomaly,
                      extra: { session: @id, timeout_seconds: Session::DISPOSE_WORKER_TIMEOUT })
      end
    end
  end
end
