# frozen_string_literal: true

module Rubik
  module Web
    # View-model builders for server-rendered htmx HTML partials.
    # Reuses existing service payloads so redaction and confinement stay SSOT.
    module PartialPresenters
      AUTO_APPLY_LABELS = {
        "manual" => "Manual",
        "on_test" => "On test",
        "on_finish" => "On finish",
        "always" => "Always"
      }.freeze
      GOAL_MODE_ENABLED_TITLE = "Goal mode: autonomous multi-step run with live progress and goal ledger"
      GOAL_STAGED_ONLY_WARNING = "buffer.model_can_apply is false: staged edits remain in the virtual buffer for operator review/apply " \
                                 "(`!diff` / `!apply`); disk-dependent verification and commits will not see them"
      GOAL_MODE_MANUAL_TITLE = "Goal mode (staged only) — Auto-apply is Manual. #{GOAL_STAGED_ONLY_WARNING}".freeze
      GOAL_MODE_CONFIG_DISABLED_TITLE = "Goal mode (staged only) — buffer.model_can_apply is disabled by config. #{GOAL_STAGED_ONLY_WARNING}".freeze

      module_function

      def tasks_locals(session)
        raw_tasks = Array(DiagnosticsService.new(session).tasks[:tasks])
        tasks = raw_tasks.map { |entry| present_task(entry) }
        running = tasks.count { |task| task[:raw_status] == "running" }
        done_count = tasks.count { |task| task[:status_class] == "is-done" }
        total = tasks.length

        {
          tasks: tasks,
          total: total,
          running: running,
          summary: total.zero? ? "No background tasks" : "#{running} running · #{total} total",
          tab_badge_classes: badge_classes("count-chip", total: total, running: running, done_count: done_count),
          toggle_badge_classes: badge_classes("changes-badge", total: total, running: running, done_count: done_count)
        }
      end

      def dmesg_locals(session, limit: nil)
        raw_entries = Array(DiagnosticsService.new(session).dmesg(limit: limit)[:entries])
        entries = raw_entries.map { |entry| present_dmesg_entry(entry) }
        count = entries.length

        {
          entries: entries,
          summary: count.zero? ? "No diagnostics yet" : "#{count} recent lines"
        }
      end

      def buffer_recovery_locals(session, selected_snapshot_id: nil, tolerate_invalid_snapshots: false)
        snapshots = read_snapshots(session, tolerate_invalid: tolerate_invalid_snapshots)
        selected_id = resolve_selected_snapshot_id(snapshots, selected_snapshot_id)
        auto_apply_mode = read_auto_apply_mode(session)
        model_apply_forbidden = model_apply_forbidden?(session)
        model_can_apply = model_can_apply?(session)
        busy = session.respond_to?(:turn_active?) && session.turn_active? == true
        disabled = snapshots.empty? || busy

        {
          session_id: session.id.to_s,
          snapshots: snapshots,
          selected_snapshot_id: selected_id,
          auto_apply_mode: auto_apply_mode,
          auto_apply_options: Session::AUTO_APPLY_MODES.map { |mode| [mode, AUTO_APPLY_LABELS.fetch(mode, mode)] },
          model_can_apply: model_can_apply,
          model_apply_forbidden: model_apply_forbidden,
          goal_mode_title: goal_mode_title(
            model_can_apply: model_can_apply,
            model_apply_forbidden: model_apply_forbidden
          ),
          busy: busy,
          disabled: disabled,
          rollback_disabled: disabled || selected_id.empty?
        }
      end

      def goal_mode_title(model_can_apply:, model_apply_forbidden:)
        return GOAL_MODE_ENABLED_TITLE if model_can_apply
        return GOAL_MODE_CONFIG_DISABLED_TITLE if model_apply_forbidden

        GOAL_MODE_MANUAL_TITLE
      end

      def present_task(entry)
        status = (fetch_field(entry, :status) || "unknown").to_s
        raw_status = status.downcase
        pid = fetch_field(entry, :pid)
        uptime = format("%.1f", fetch_field(entry, :uptime_seconds).to_f)
        exit_code = fetch_field(entry, :exit_code)
        exit_part = exit_code.nil? ? "" : " · exit #{exit_code}"
        logs = Array(fetch_field(entry, :logs)).map(&:to_s)

        {
          id: (fetch_field(entry, :id) || "task").to_s,
          raw_status: raw_status,
          status_class: task_status_class(raw_status),
          status_label: status.empty? ? "UNKNOWN" : status.upcase,
          command: fetch_field(entry, :command).to_s,
          meta: "PID #{pid.nil? ? '—' : pid} · uptime #{uptime}s#{exit_part}",
          logs: logs
        }
      end

      def present_dmesg_entry(entry)
        level = (fetch_field(entry, :level) || "info").to_s
        raw_level = level.downcase
        subsystem = fetch_field(entry, :subsystem)

        {
          level_class: dmesg_level_class(raw_level),
          level_label: level.empty? ? "INFO" : level.upcase,
          subsystem: subsystem.nil? || subsystem.to_s.empty? ? "kernel" : subsystem.to_s,
          message: fetch_field(entry, :message).to_s
        }
      end

      def task_status_class(status)
        return "is-running" if status == "running"
        return "is-error" if status == "killed"
        return "is-done" if ["done", "completed", "exited"].include?(status)

        "is-muted"
      end

      def dmesg_level_class(level)
        return "is-error" if ["err", "crit", "alert", "emerg"].include?(level)
        return "is-warn" if ["warn", "notice"].include?(level)

        "is-muted"
      end

      def badge_classes(base, total:, running:, done_count:)
        classes = [base]
        classes << "hidden" if total.zero?
        classes << "is-running" if running.positive?
        classes << "is-done" if total.positive? && running.zero? && done_count == total
        classes.join(" ")
      end

      def read_snapshots(session, tolerate_invalid: false)
        return [] unless session.respond_to?(:snapshot_store) && session.snapshot_store

        Array(BufferService.new(session).snapshots[:snapshots]).reverse.map do |snap|
          {
            id: snap[:id].to_s,
            label: format_snapshot_label(snap)
          }
        end
      rescue ArgumentError
        raise unless tolerate_invalid

        []
      end

      def format_snapshot_label(snap)
        file_count = snap[:file_count].to_i
        created_at = snap[:created_at]
        time_part = if created_at
                      " · #{Time.at(created_at).strftime('%H:%M:%S')}"
                    else
                      ""
                    end
        "#{snap[:id]} · #{file_count} file(s)#{time_part}"
      end

      def resolve_selected_snapshot_id(snapshots, requested_id)
        return "" if snapshots.empty?

        candidate = requested_id.to_s
        return candidate if !candidate.empty? && snapshots.any? { |snap| snap[:id] == candidate }

        snapshots.first[:id]
      end

      def read_auto_apply_mode(session)
        return "manual" unless session.respond_to?(:auto_apply_mode)

        mode = session.auto_apply_mode.to_s
        Session::AUTO_APPLY_MODES.include?(mode) ? mode : "manual"
      end

      def model_apply_forbidden?(session)
        session.respond_to?(:model_apply_forbidden_by_config?) && session.model_apply_forbidden_by_config? == true
      end

      def model_can_apply?(session)
        return session.model_can_apply? == true if session.respond_to?(:model_can_apply?)

        # Duck-type stubs without the session policy method stay fail-closed.
        return false unless session.respond_to?(:auto_apply_mode) && session.respond_to?(:model_apply_forbidden_by_config?)

        session.auto_apply_mode.to_s != "manual" && session.model_apply_forbidden_by_config? != true
      end

      def fetch_field(hash, key)
        return nil unless hash.is_a?(Hash)

        hash.key?(key) ? hash[key] : hash[key.to_s]
      end
    end
  end
end
