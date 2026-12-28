# frozen_string_literal: true

module Rubik
  module Web
    # Web-embedder counterpart of the REPL NoticeRouter: routes normalized
    # subagent notices to the active loop (mid-turn, drained at step top)
    # or into conversation history plus an autonomous wake turn (idle).
    # Mirrors the REPL wake policy: WAKE_KINDS plus the
    # `subagents.reactive_wakeup` kill-switch (default on). Subscriptions
    # register their unsubscribe inverse through the session context, and
    # handlers never raise into bus dispatch (the emitter thread is often
    # the subagent worker itself).
    class SubagentNoticeRouter
      WAKE_KINDS = [:completed, :budget_exhausted, :error_paused, :message, :question, :task].freeze

      def initialize(session)
        @session = session
        @mutex = Mutex.new
        @pending_wake_notices = []
        @wired = false
      end

      def wire!
        bus = @session.event_bus
        return unless bus

        should_wire = @mutex.synchronize do
          next false if @wired

          @wired = true
          true
        end
        return unless should_wire

        ctx = @session.context
        Rubik::SubagentContract::Notices::EVENTS.each_key do |event_name|
          bus.subscribe(event_name, context: ctx) { |payload| handle_event(event_name, payload) }
        end
        bus.subscribe(Rubik::Events::SUBAGENT_MESSAGE_TO_PARENT, context: ctx) do |payload|
          handle_parent_message(payload)
        end
        bus.subscribe(Rubik::Events::UNIT_STATE_CHANGED, context: ctx) do |payload|
          handle_unit_event(payload)
        end
      end

      def handle_event(event_name, payload)
        return if @session.disposed? || !payload.is_a?(Hash)

        notice = Rubik::SubagentContract::Notices.normalize(event_name, payload)
        route_notice(notice) if notice
      rescue StandardError => e
        warn_failure("event routing", e)
      end

      def handle_parent_message(payload)
        return if @session.disposed? || !payload.is_a?(Hash)

        route_notice(
          kind: :message,
          id: payload[:sender_id] || payload["sender_id"] || "subagent",
          role: "Subagent",
          state: "message",
          reason: (payload[:message] || payload["message"]).to_s
        )
      rescue StandardError => e
        warn_failure("parent message routing", e)
      end

      def handle_unit_event(payload)
        return if @session.disposed? || !payload.is_a?(Hash)

        type = (payload[:type] || payload["type"]).to_s.to_sym
        return unless [:process, :task].include?(type)

        to_state = (payload[:to_state] || payload["to_state"]).to_s.to_sym
        return unless [:completed, :failed].include?(to_state)

        route_notice(
          kind: :task,
          id: (payload[:unit_id] || payload["unit_id"]).to_s,
          role: "Background Task",
          state: to_state.to_s,
          reason: payload[:reason] || payload["reason"]
        )
      rescue StandardError => e
        warn_failure("unit event routing", e)
      end

      # Active turn: the loop drains the notice into history at its next
      # step top, so the maestro sees it mid-turn. Idle: inject into
      # conversation history (the next user turn sees it too) and arm an
      # autonomous wake turn for wake-worthy kinds.
      def route_notice(notice)
        loop_instance = @session.active_loop
        if loop_instance && @session.turn_active? && loop_instance.respond_to?(:enqueue_subagent_notice)
          loop_instance.enqueue_subagent_notice(notice)
          return :enqueued
        end

        @session.inject_notice_into_history(notice)
        request_wakeup(notice) if wake_kind?(notice) && !@session.autonomous_turn?
        :injected
      end

      # Notices enqueued after the loop's final step drain nowhere; deliver
      # them into history at teardown so nothing is lost. `arm_wake: false`
      # (autonomous teardown) keeps an autonomous turn from chaining.
      def deliver_stranded(loop_instance, arm_wake: true)
        return if loop_instance.nil?
        return unless loop_instance.respond_to?(:subagent_notice_inbox)

        notices = loop_instance.subagent_notice_inbox.drain_all
        notices.each do |notice|
          @session.inject_notice_into_history(notice)
          request_wakeup(notice) if arm_wake && wake_kind?(notice)
        end
      rescue StandardError => e
        warn_failure("stranded notice delivery", e)
      end

      def pending_wake_roster
        @mutex.synchronize { format_wake_roster(@pending_wake_notices) }
      end

      def drain_pending_wake_notices!
        @mutex.synchronize do
          drained = @pending_wake_notices.dup
          @pending_wake_notices.clear
          drained
        end
      end

      def requeue_pending_wake_notices(notices)
        return if notices.nil? || notices.empty?

        @mutex.synchronize { @pending_wake_notices.unshift(*notices) }
      end

      def format_wake_roster(notices)
        notices.map { |notice| "#{notice[:id]}:#{notice[:kind]}" }.uniq.join(", ")
      end

      def pending_wake_notices?
        @mutex.synchronize { !@pending_wake_notices.empty? }
      end

      def clear_pending_wake_notices!
        @mutex.synchronize { @pending_wake_notices.clear }
      end

      private

      def wake_kind?(notice)
        notice.is_a?(Hash) && WAKE_KINDS.include?(notice[:kind])
      end

      def reactive_wakeup_enabled?
        Rubik::Config.get(@session.config, "subagents.reactive_wakeup", true) != false
      end

      # Queue first, then kick: a kick refused because a turn is active
      # leaves the debt pending for the turn-end retry (or the next user
      # turn, whose history already carries the injected notice).
      def request_wakeup(notice)
        return unless reactive_wakeup_enabled?

        @mutex.synchronize { @pending_wake_notices << notice }
        @session.start_autonomous_notice_turn
      rescue Session::TurnInProgressError, Session::DisposedError
        nil
      end

      def warn_failure(action, error)
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        Rubik::Log.warn(:web, "[SubagentNoticeRouter] #{action} failed: #{error.class}: #{sanitize_error_message(error)}")
      end

      def sanitize_error_message(error)
        message = error.message.to_s.lines.first.to_s.strip
        message = error.class.name.to_s if message.empty?
        PayloadSanitizer.redact_text(message).to_s[0, 300]
      end
    end
  end
end
