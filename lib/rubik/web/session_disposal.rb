# frozen_string_literal: true

module Rubik
  module Web
    # Disposal / worker shutdown for Session: cooperative cancellation of
    # the turn worker and teardown of the per-session runtime.
    module SessionDisposal
      def dispose!
        already_disposed = @state_mutex.synchronize do
          next true if @disposed

          @disposed = true
          @cancel_requested = true if @turn_active
          false
        end
        return nil if already_disposed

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
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        Rubik::Log.warn(:web, "[Session] turn worker for session #{@id} did not stop within #{Session::DISPOSE_WORKER_TIMEOUT}s dispose timeout")
      end
    end
  end
end
