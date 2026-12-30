# frozen_string_literal: true

require "json"
require "time"

module Rubik
  module Web
    module PartialPresenters
      # View-model builders for the subagent tabs, summary, and detail pane.
      # Reuses SubagentTracker snapshots and PayloadSanitizer so secrets never leak.
      module Subagents
        EVENT_LABELS = {
          "subagent_started" => "Started",
          "subagent_state_changed" => "State change",
          "subagent_completed" => "Completed",
          "subagent_error_paused" => "Paused on error",
          "subagent_budget_exhausted" => "Step budget exhausted",
          "subagent_context_compacted" => "Context compacted",
          "subagent_auto_apply_failed" => "Auto-apply failed",
          "subagent_question" => "Asked a question",
          "subagent_message_to_parent" => "Message to Rubik",
          "unit_state_changed" => "State change"
        }.freeze

        KIND_RANK = { "running" => 0, "waiting" => 1, "error" => 2 }.freeze
        PROMPT_PREVIEW_LIMIT = 500
        RESULT_LIMIT = 12_000

        module_function

        def locals(session, selected_id: nil)
          events = Array(session.subagent_tracker.snapshot)
          live_list = Array(session.subagent_tracker.live_snapshot(session.subagent_supervisor))
          groups = build_groups(events, live_list)
          total = groups.length
          running = groups.count { |group| group[:kind] == "running" }
          has_attention = running.positive? || groups.any? { |group| group[:kind] == "error" }
          selected = select_group(groups, selected_id)

          {
            session_id: session.id.to_s,
            groups: groups,
            selected: selected,
            selected_id: selected ? selected[:id] : "",
            total: total,
            running: running,
            summary: format_summary(total, running),
            toggle_badge_classes: toggle_badge_classes(groups, total: total, running: running),
            tab_badge_classes: tab_badge_classes(total: total, has_attention: has_attention),
            tabs_classes: total.zero? ? "subagent-tabs hidden" : "subagent-tabs"
          }
        end

        def build_groups(events, live_list)
          by_id = {}
          ensure_group = lambda do |id|
            by_id[id] ||= { id: id, events: [], live: nil }
          end

          live_list.each do |live|
            next unless live.is_a?(Hash) && live[:id] && !live[:id].to_s.empty?

            ensure_group.call(live[:id].to_s)[:live] = live
          end
          events.each do |entry|
            next unless entry.is_a?(Hash)

            id = entry[:id] && !entry[:id].to_s.empty? ? entry[:id].to_s : "(no id)"
            ensure_group.call(id)[:events] << entry
          end

          by_id.values.map { |raw| finalize_group(raw) }.sort_by do |group|
            [KIND_RANK.fetch(group[:kind], 3), -parse_time(group[:timestamp])]
          end
        end

        def finalize_group(raw)
          last_event = raw[:events].last
          live = raw[:live]
          state_text = (live ? live[:state] : last_event&.dig(:status)).to_s
          kind = classify_state(state_text)
          payload = last_event&.dig(:payload)
          label = (live && (live[:role] || live[:type])) || (payload.is_a?(Hash) && (payload[:role] || payload["role"])) || raw[:id]

          {
            id: raw[:id],
            label: PayloadSanitizer.redact_text(label.to_s),
            state_label: humanize_state(state_text),
            kind: kind,
            badge_class: badge_class(kind),
            timestamp: (live && live[:started_at]) || last_event&.dig(:timestamp),
            meta_rows: build_meta_rows(kind, live),
            prompt: build_prompt(raw[:id], live),
            live_rows: live ? build_live_rows(live) : [],
            result_text: build_result_text(live),
            refs: live ? [live[:result_ref], live[:transcript_ref]].compact.map(&:to_s).reject(&:empty?) : [],
            flow: build_flow(raw[:events])
          }
        end

        def build_meta_rows(kind, live)
          return [] unless live

          rows = []
          add_row(rows, "Started", format_started(live[:started_at])) if live[:started_at]
          unless live[:uptime_seconds].nil?
            label = ["done", "error"].include?(kind) ? "Ran for" : "Running for"
            add_row(rows, label, format_duration(live[:uptime_seconds]))
          end
          if !live[:current_step].nil? && live[:max_steps]
            add_row(rows, "Steps", "#{live[:current_step]} of #{live[:max_steps]}")
          elsif live[:max_steps]
            add_row(rows, "Step budget", live[:max_steps].to_s)
          end
          add_row(rows, "Budget grants", live[:grants_received].to_s) if live[:grants_received]
          add_row(rows, "Run", live[:run].to_s) if live[:run]
          rows
        end

        def build_prompt(group_id, live)
          return nil unless live && live[:prompt] && !live[:prompt].to_s.empty?

          text = PayloadSanitizer.redact_text(live[:prompt].to_s)
          rows = []
          add_row(rows, "Type", live[:type].to_s)
          add_row(rows, "Model", live[:model].to_s)
          parent_id = live[:parent_id].to_s
          add_row(rows, "Parent", parent_id) if !parent_id.empty? && parent_id != group_id

          {
            truncated: text.length > PROMPT_PREVIEW_LIMIT,
            preview: text[0, PROMPT_PREVIEW_LIMIT],
            full: text,
            rows: rows
          }
        end

        def build_live_rows(live)
          rows = []
          op = live[:operation]
          op_text = format_operation(op)
          add_row(rows, "Now", op_text)
          unless live[:last_progress_seconds_ago].nil?
            ago = live[:last_progress_seconds_ago].to_f.round
            add_row(rows, "Last activity", ago < 2 ? "just now" : "#{ago}s ago")
          end
          add_row(rows, "Note", PayloadSanitizer.redact_text(live[:state_note].to_s)) if live[:state_note]
          add_row(rows, "Error", PayloadSanitizer.redact_text(live[:last_error].to_s), "is-error-text") if live[:last_error]
          rows
        end

        def build_result_text(live)
          return "" unless live

          raw = live[:result] || live[:result_summary]
          return "" if raw.nil? || raw.to_s.empty?

          PayloadSanitizer.redact_text(raw.to_s)[0, RESULT_LIMIT].to_s
        end

        def build_flow(events)
          events.map do |entry|
            event_name = entry[:event].to_s
            payload = entry[:payload]
            {
              time: format_clock_time(entry[:timestamp]),
              label: EVENT_LABELS.fetch(event_name, event_name.empty? ? "Event" : event_name),
              badge_class: badge_class(classify_state(entry[:status].to_s)),
              summary: PayloadSanitizer.redact_text(entry[:summary].to_s),
              details_json: payload.is_a?(Hash) && !payload.empty? ? JSON.pretty_generate(PayloadSanitizer.sanitize(payload)) : ""
            }
          end
        end

        def select_group(groups, requested_id)
          return nil if groups.empty?

          candidate = requested_id.to_s
          match = groups.find { |group| group[:id] == candidate } unless candidate.empty?
          match || groups.find { |group| group[:kind] == "running" } || groups.first
        end

        def classify_state(state_text)
          s = state_text.to_s.downcase
          return "error" if /error|fail|paused_error|budget_exhausted|auto_apply/.match?(s)
          return "running" if /(^|_)(running|active|executing)(_|$)/.match?(s)
          return "done" if /complete|done|reaped|disposed|settled/.match?(s)
          return "waiting" if /pending|queued|spawning|waiting|paused|canceling|question|message/.match?(s)

          "idle"
        end

        def badge_class(kind)
          { "running" => "badge-accent", "done" => "badge-success", "error" => "badge-error", "waiting" => "badge-dirty" }.fetch(kind, "badge-muted")
        end

        def humanize_state(state_text)
          text = state_text.to_s.tr("_", " ").strip
          text.empty? ? "Unknown" : text[0].upcase + text[1..]
        end

        def format_summary(total, running)
          return "No subagents yet" if total.zero?
          return "#{running} running · #{total} total" if running.positive?

          total == 1 ? "1 subagent" : "#{total} subagents"
        end

        def toggle_badge_classes(groups, total:, running:)
          classes = ["changes-badge"]
          classes << "hidden" if total.zero?
          classes << "is-running" if running.positive?
          classes << "is-done" if total.positive? && groups.all? { |group| group[:kind] == "done" }
          classes.join(" ")
        end

        def tab_badge_classes(total:, has_attention:)
          classes = ["count-chip"]
          classes << "hidden" if total.zero?
          classes << "has-items" if has_attention
          classes.join(" ")
        end

        def add_row(rows, label, value, extra_class = "")
          return if value.nil? || value.to_s.empty?

          rows << { label: label, value: value.to_s, extra_class: extra_class }
        end

        def format_operation(operation)
          return PayloadSanitizer.redact_text(operation)[0, 120].to_s if operation.is_a?(String)
          return "" unless operation.is_a?(Hash)

          raw = operation[:name] || operation["name"] || operation[:tool] || operation["tool"] ||
                operation[:action] || operation["action"] || JSON.generate(PayloadSanitizer.sanitize(operation))
          PayloadSanitizer.redact_text(raw.to_s)[0, 120].to_s
        end

        def format_started(iso_value)
          clock = format_clock_time(iso_value)
          rel = Sessions.relative_time(iso_value)
          [rel, clock].reject(&:empty?).join(" · ")
        end

        def format_clock_time(iso_value)
          return "" if iso_value.to_s.empty?

          Time.parse(iso_value.to_s).localtime.strftime("%H:%M:%S")
        rescue ArgumentError
          ""
        end

        def format_duration(total_seconds)
          sec = [0, total_seconds.to_f.floor].max
          return "#{sec}s" if sec < 60
          return "#{sec / 60}m #{sec % 60}s" if sec < 3600

          "#{sec / 3600}h #{(sec % 3600) / 60}m"
        end

        def parse_time(iso_value)
          return 0.0 if iso_value.to_s.empty?

          Time.parse(iso_value.to_s).to_f
        rescue ArgumentError
          0.0
        end
      end
    end
  end
end
