# frozen_string_literal: true

module Rubik
  module Web
    # Synchronizes active-loop notice routing, pre-loop capture across
    # Loop#run's subagent_notice_inbox.reset_for_new_run!, and teardown
    # draining under @state_mutex (upstream rubik #686 parity).
    #
    # Lock contract: @state_mutex guards @active_loop, @pre_loop_notices,
    # and @turn_active transitions together with leaf Queue#push / drain_all
    # calls on the loop inbox. Callbacks (history injection for idle/stranded
    # delivery, request_wakeup, warn logging) always run outside @state_mutex.
    module SessionLoopNotices
      # Atomically check whether an active loop or pre-loop buffer owns the
      # notice and enqueue it. Returns [status, autonomous_turn] where status
      # is :enqueued or :idle; callers run idle history injection and wakeup
      # outside the lock using the returned autonomous snapshot.
      def route_loop_notice(notice)
        @state_mutex.synchronize do
          loop_instance = @active_loop
          if loop_instance && @turn_active && loop_instance.respond_to?(:enqueue_subagent_notice)
            loop_instance.enqueue_subagent_notice(notice)
            next [:enqueued, @autonomous_turn]
          end

          unless @pre_loop_notices.nil?
            @pre_loop_notices << notice
            next [:enqueued, @autonomous_turn]
          end

          [:idle, @autonomous_turn]
        end
      end

      def drain_loop_notices(loop_instance)
        return [] if loop_instance.nil? || !loop_instance.respond_to?(:subagent_notice_inbox)

        @state_mutex.synchronize { loop_instance.subagent_notice_inbox.drain_all }
      end

      private

      # Snapshot conversation history and open the pre-loop notice buffer
      # atomically so notices arriving after the snapshot (including while
      # Loop#run executes reset_for_new_run!) are never dropped or lost to
      # compaction.
      def begin_pre_loop_notice_capture!
        @state_mutex.synchronize do
          @pre_loop_notices = []
          @conversation_history.map(&:dup)
        end
      end

      # Move notices captured between the history snapshot and Loop#run into
      # both @conversation_history and the snapshot passed to step 1, while
      # keeping @pre_loop_notices open until step 1's on_step fires (after
      # reset_for_new_run!).
      def merge_pre_loop_notices_into!(history_snapshot)
        drained = @state_mutex.synchronize do
          next [] if @pre_loop_notices.nil? || @pre_loop_notices.empty?

          items = @pre_loop_notices.dup
          @pre_loop_notices.clear
          items
        end
        return history_snapshot if drained.empty?

        begin
          block = Rubik::SubagentContract::Notices.history_block(drained)
          @state_mutex.synchronize do
            Rubik::Text::ConversationRows.append_notice!(@conversation_history, block)
          end
          Rubik::Text::ConversationRows.append_notice!(history_snapshot, block)
        rescue StandardError => e
          log_web_warn("pre-loop notice merge failed for session #{@id}", e)
          @subagent_notice_router.deliver_notices(drained, arm_wake: !autonomous_turn?)
        end
        history_snapshot
      end

      # Returned lambda runs once on the loop's first on_step callback, which
      # Loop#run invokes strictly after subagent_notice_inbox.reset_for_new_run!.
      def once_activate_loop_callback(loop_runner)
        activated = false
        lambda do
          return if activated

          activated = true
          activate_active_loop!(loop_runner)
        end
      end

      def activate_active_loop!(loop_runner)
        autonomous = false
        overflow = @state_mutex.synchronize do
          autonomous = @autonomous_turn
          next [] unless @turn_active
          next [] if @active_loop.equal?(loop_runner)

          @active_loop = loop_runner
          pending = @pre_loop_notices ? @pre_loop_notices.dup : []
          @pre_loop_notices = nil
          pending.reject do |notice|
            next false unless loop_runner.respond_to?(:enqueue_subagent_notice)

            loop_runner.enqueue_subagent_notice(notice)
            true
          rescue StandardError
            false
          end
        end
        @subagent_notice_router.deliver_notices(overflow, arm_wake: !autonomous) unless overflow.empty?
      end

      # Clear @active_loop, @active_cancel_token, and @pre_loop_notices in the
      # same critical section as draining the loop inbox so concurrent notices
      # either land in the returned array or observe :idle and take the history
      # path — never stranding in a dead inbox.
      def finish_active_loop_and_drain(loop_runner, token)
        @state_mutex.synchronize do
          @active_loop = nil if @active_loop.equal?(loop_runner)
          @active_cancel_token = nil if @active_cancel_token.equal?(token)
          pending = @pre_loop_notices ? @pre_loop_notices.dup : []
          @pre_loop_notices = nil
          pending.concat(loop_runner.subagent_notice_inbox.drain_all) if loop_runner.respond_to?(:subagent_notice_inbox)
          pending
        end
      end

      # Safety net when turn setup raises before run_loop_with_cleanup runs.
      def flush_pre_loop_notices!(arm_wake: true)
        pending = @state_mutex.synchronize do
          next [] if @pre_loop_notices.nil?

          drained = @pre_loop_notices.dup
          @pre_loop_notices = nil
          drained
        end
        @subagent_notice_router.deliver_notices(pending, arm_wake: arm_wake) unless pending.empty?
      end
    end
  end
end
