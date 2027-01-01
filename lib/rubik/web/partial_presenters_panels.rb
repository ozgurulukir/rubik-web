# frozen_string_literal: true

require "json"

module Rubik
  module Web
    module PartialPresenters
      # View-model builders for approvals, goal banner, quality actions, and buffer panel partials.
      # Reuses existing service payloads and PayloadSanitizer so secrets stay redacted.
      module Panels
        ACTION_LABELS = { "test" => "Tests", "lint" => "Lint", "format" => "Format" }.freeze

        module_function

        def approval_card_locals(session, entry, resolved: nil, error: nil)
          id = entry[:id].to_s
          kind = (entry[:kind] || "approval").to_s
          is_ask_user = kind == "ask_user"
          details = entry[:details].is_a?(Hash) && !entry[:details].empty? ? entry[:details] : nil
          is_multi = is_ask_user && details && (details[:multi_select] == true || details["multi_select"] == true)
          options = Array(entry[:options]).map { |opt| PayloadSanitizer.redact_text(opt.to_s) }
          details_json = details ? PayloadSanitizer.json_safe(details, pretty: true) : ""

          decision, status_label, badge_class = format_approval_status(resolved)
          kind_label = if is_ask_user
                         "Question"
                       elsif kind == "approval"
                         "Permission"
                       else
                         kind
                       end
          {
            session_id: session.id.to_s,
            id: id,
            kind: kind,
            kind_label: kind_label,
            title: PayloadSanitizer.redact_text((entry[:title] || (is_ask_user ? "Rubik has a question for you" : "Rubik needs your permission")).to_s),
            is_ask_user: is_ask_user,
            is_multi: is_multi,
            options: options,
            details_json: details_json,
            resolved: !resolved.nil?,
            decision: decision,
            status_label: status_label,
            status_badge_class: badge_class,
            error_message: error ? PayloadSanitizer.error_message_for(error, limit: 300) : ""
          }
        end

        def format_approval_status(resolved)
          return [nil, "pending", "badge-muted"] unless resolved

          decision = (resolved[:decision] || resolved["decision"] || "resolved").to_s
          answer = resolved[:answer] || resolved["answer"]
          answer_label = format_answer_label(answer)
          label = answer_label.empty? ? decision : "#{decision}: #{answer_label}"
          is_positive = ["approve", "answer"].include?(decision)
          [decision, label, is_positive ? "badge-success" : "badge-error"]
        end

        def format_answer_label(answer)
          return "" if answer.nil?

          text = PayloadSanitizer.redact_text(answer.to_s)
          if text.start_with?("[")
            parsed = JSON.parse(text)
            return parsed.join(", ") if parsed.is_a?(Array)
          end
          text
        rescue JSON::ParserError
          text
        end

        def goal_banner_locals(session)
          active = session.respond_to?(:goal_active?) && session.goal_active? == true
          snapshot = active && session.respond_to?(:goal_snapshot) ? session.goal_snapshot : nil
          status = snapshot ? snapshot[:status].to_s : ""
          goal_text = snapshot ? PayloadSanitizer.redact_text(snapshot[:goal].to_s)[0, 180].to_s : ""
          steps = snapshot ? snapshot[:steps].to_i : 0
          max_steps = snapshot ? snapshot[:max_steps] : nil

          staged_warning = active ? staged_only_goal_title(session) : nil

          detail = if snapshot && snapshot[:last_error] && status == "suspended"
                     PayloadSanitizer.error_message_for(snapshot[:last_error], limit: 180)
                   elsif !goal_text.empty?
                     goal_text
                   else
                     "Autonomous goal run"
                   end
          detail = "#{staged_warning} — #{detail}" if staged_warning

          {
            session_id: session.id.to_s,
            active: active,
            title: if status == "suspended"
                     "Goal suspended"
                   elsif staged_warning
                     "Goal in progress (staged only)"
                   else
                     "Goal in progress"
                   end,
            detail: detail,
            progress: max_steps ? "#{steps} / #{max_steps} steps" : ""
          }
        end

        # Honest staged-only warning for the goal banner when model apply is off.
        def staged_only_goal_title(session)
          return nil unless session.respond_to?(:goal_apply_contract)
          return nil if session.goal_apply_contract[:model_can_apply] != false

          PartialPresenters.goal_mode_title(
            model_can_apply: false,
            model_apply_forbidden: PartialPresenters.model_apply_forbidden?(session)
          )
        end

        def quality_actions_locals(result = nil, error: nil)
          if error
            return {
              status_text: "",
              output: "",
              has_output: false
            }
          end
          return { status_text: "", output: "", has_output: false } unless result

          action = result[:action].to_s
          label = ACTION_LABELS.fetch(action, action.empty? ? "Quality action" : action)
          status_text = result[:ok] ? "#{label} passed" : "#{label} failed (exit #{result[:exit_code]})"
          output = PayloadSanitizer.redact_text(result[:output].to_s)
          {
            status_text: status_text,
            output: output,
            has_output: !output.empty?
          }
        end

        def buffer_panel_locals(session, conflicts: [], conflict_paths: [])
          snapshot = BufferService.new(session).snapshot
          dirty_files = Array(snapshot[:dirty_files]).map(&:to_s)
          stats = snapshot[:stats] || {}
          count = dirty_files.length
          has_dirty = count.positive?
          additions = stats[:additions].to_i
          deletions = stats[:deletions].to_i

          safe_conflicts = Array(conflicts).map do |item|
            {
              path: (item[:path] || item["path"]).to_s,
              reason: (item[:reason] || item["reason"] || "conflict").to_s
            }
          end
          retry_paths = Array(conflict_paths).map(&:to_s).reject(&:empty?)

          {
            session_id: session.id.to_s,
            dirty_files: dirty_files,
            count: count,
            has_dirty: has_dirty,
            additions: additions,
            deletions: deletions,
            has_line_stats: has_dirty && (additions.positive? || deletions.positive?),
            file_label: count == 1 ? "1 file" : "#{count} files",
            conflicts: safe_conflicts,
            has_conflicts: !safe_conflicts.empty?,
            conflict_paths: retry_paths,
            dirty_count_classes: has_dirty ? "count-chip has-items" : "count-chip",
            diff_toggle_count_classes: has_dirty ? "changes-badge is-dirty" : "changes-badge is-dirty hidden",
            staged_group_classes: has_dirty ? "sidebar-group sidebar-files" : "sidebar-group sidebar-files hidden",
            strip_classes: has_dirty ? "diff-files-strip" : "diff-files-strip hidden"
          }
        end
      end
    end
  end
end
