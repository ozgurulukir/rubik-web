# frozen_string_literal: true

require "json"
require "securerandom"

module Rubik
  module Web
    module PartialPresenters
      # View-model builders for Phase 3 timeline, tool-card, transcript, and model-menu partials.
      # Reuses PayloadSanitizer so secrets never leak into rendered HTML fragments.
      module Timeline
        TOOL_STATUS_TITLES = {
          "running" => "Running",
          "done" => "Done",
          "error" => "Failed",
          "muted" => "Stopped"
        }.freeze

        TOOL_VERBS = [
          [/(^|_)(read|view)(_|$)|(^|_)open_file(_|$)/, "Reading"],
          [/(^|_)write(_|$)|(^|_)create_file(_|$)/, "Creating"],
          [/(^|_)(edit|patch)(_|$)|(^|_)apply_patch(_|$)|(^|_)str_replace(_|$)/, "Editing"],
          [/(^|_)(grep|search|rg)(_|$)|(^|_)find_in(_|$)/, "Searching"],
          [/(^|_)(glob|ls)(_|$)|(^|_)find_files(_|$)|(^|_)list_files(_|$)/, "Finding files"],
          [/(^|_)(bash|exec|shell|terminal)(_|$)|(^|_)run_command(_|$)/, "Running"],
          [/(^|_)(web|fetch|http)(_|$)/, "Fetching"],
          [/(^|_)(subagent|delegate|spawn)(_|$)/, "Delegating"],
          [/(^|_)(test|lint)(_|$)/, "Checking"],
          [/(^|_)git(_|$)/, "Git"]
        ].freeze

        FILE_PREVIEW_KEYS = ["path", "file_path", "file", "query", "pattern", "command", "cmd", "url", "symbol",
                             "name"].freeze
        ALLOWED_NOTICE_KINDS = ["info", "success", "warning", "error"].freeze
        MAX_TITLE_LEN = 64

        module_function

        def tool_card_locals(data, is_result: false, hydrated: true)
          payload = PayloadSanitizer.sanitize(normalize_hash(data))
          name = (fetch(payload, :name) || fetch(payload, :tool) || "tool").to_s
          raw_key = fetch(payload, :tool_call_id) || fetch(payload, :call_id) || fetch(payload, :id)
          dom_key = sanitize_dom_key(raw_key)
          raw_args = payload.key?("arguments") ? payload["arguments"] : payload["args"]
          label, target = humanize_tool(name, raw_args)

          has_output = is_result || payload.key?("output") || payload.key?("result") || truthy?(payload["is_result"])
          raw_output = payload.key?("output") ? payload["output"] : payload["result"]
          is_error = truthy?(payload["error"]) || payload["status"].to_s == "error"
          status_kind = resolve_tool_status(has_output: has_output, is_error: is_error, status: payload["status"])

          output_text = if has_output
                          format_json(raw_output.nil? ? "" : raw_output)
                        else
                          ""
                        end

          {
            dom_key: dom_key,
            name: name,
            label: label,
            target: target,
            args_text: format_tool_args(name, raw_args),
            has_output: has_output,
            output_text: output_text,
            status_kind: status_kind,
            status_title: TOOL_STATUS_TITLES.fetch(status_kind, "Failed"),
            hydrated: hydrated
          }
        end

        def message_locals(role:, content:, kind: nil)
          normalized_role = role.to_s
          safe_content = PayloadSanitizer.redact_text(content.to_s)
          if normalized_role == "notice"
            notice_kind = ALLOWED_NOTICE_KINDS.include?(kind.to_s) ? kind.to_s : "info"
            return {
              role: "notice",
              content: safe_content,
              kind: notice_kind,
              dismissible: ["error", "warning"].include?(notice_kind)
            }
          end

          is_user = normalized_role == "user"
          {
            role: is_user ? "user" : "assistant",
            role_label: is_user ? "You" : "Rubik",
            content: safe_content,
            kind: "",
            dismissible: false
          }
        end

        def transcript_locals(session, messages)
          displayable = Array(messages).select { |msg| displayable_message?(msg) }
          items = build_transcript_items(displayable)
          first_user = displayable.find { |msg| fetch(msg, :role).to_s == "user" }
          title, custom_title = format_conversation_title(first_user ? fetch(first_user, :content) : nil)

          {
            session_id: session.id.to_s,
            workspace_name: File.basename(session.root_dir.to_s),
            items: items,
            empty: items.empty?,
            conversation_title: title,
            has_custom_title: custom_title
          }
        end

        def model_menu_locals(session, model_data: nil)
          data = model_data || ModelService.new(session).list_models
          active_role = data[:active_role].to_s
          active_model = data[:active_model].to_s
          raw_models = Array(data[:models])
          active_idx = raw_models.index { |m| m[:role].to_s == active_role && m[:name].to_s == active_model } || 0
          active_entry = raw_models[active_idx]
          label = active_entry ? "#{active_entry[:name]} (#{active_entry[:role]})" : active_model

          {
            session_id: session.id.to_s,
            models: raw_models.each_with_index.map do |entry, idx|
              {
                index: idx,
                name: entry[:name].to_s,
                role: entry[:role].to_s,
                selected: idx == active_idx,
                hx_vals: PayloadSanitizer.json_safe({ role: entry[:role].to_s, model: entry[:name].to_s })
              }
            end,
            active_model: active_model,
            active_role: active_role,
            active_label: label
          }
        end

        def build_transcript_items(displayable)
          items = []
          tool_index = {}
          running_by_name = Hash.new { |h, k| h[k] = [] }

          displayable.each do |msg|
            role = fetch(msg, :role).to_s
            case role
            when "user", "assistant"
              items << { kind: "message", locals: message_locals(role: role, content: fetch(msg, :content)) }
            when "tool_call"
              # Transcript cards were never hydrated (no data-hydrated attr);
              # keep that output byte-identical now that they share _tool_card.
              locals = tool_card_locals(msg, is_result: false, hydrated: false)
              items << { kind: "tool_card", locals: locals }
              key = fetch(msg, :call_id) || fetch(msg, :tool_call_id)
              tool_index[key.to_s] = locals if key
              running_by_name[locals[:name]] << locals
            when "tool_result"
              key = fetch(msg, :call_id) || fetch(msg, :tool_call_id)
              existing = key ? tool_index[key.to_s] : nil
              existing ||= running_by_name[fetch(msg, :tool).to_s].shift
              result_locals = tool_card_locals(msg, is_result: true, hydrated: false)
              if existing
                existing[:has_output] = true
                existing[:output_text] = result_locals[:output_text]
                existing[:status_kind] = result_locals[:status_kind]
                existing[:status_title] = result_locals[:status_title]
              else
                items << { kind: "tool_card", locals: result_locals }
              end
            end
          end

          items
        end

        def displayable_message?(msg)
          role = fetch(msg, :role).to_s
          if ["user", "assistant"].include?(role)
            !fetch(msg, :content).to_s.strip.empty?
          elsif ["tool_call", "tool_result"].include?(role)
            !fetch(msg, :tool).to_s.empty?
          else
            false
          end
        end

        # Linear-time (O(n), no backtracking) camelCase -> snake_case conversion.
        # A single pass over the characters inserts "_" at a lower/digit -> upper
        # boundary and at an upper-run -> Upper+lower boundary (acronyms such as
        # "XMLHttp" -> "xml_http"), then maps "-" to "_" and downcases. No regex
        # is applied to the untrusted tool name, so arbitrarily long adversarial
        # names cannot trigger polynomial backtracking (CodeQL rb/polynomial-redos).
        def snake_case_tool_name(name)
          chars = name.each_char.to_a
          out = +""
          chars.each_with_index do |char, idx|
            out << "_" if idx.positive? && snake_case_boundary?(chars[idx - 1], char, chars[idx + 1])
            out << char
          end
          out.tr("-", "_").downcase
        end

        def snake_case_boundary?(prev, char, nxt)
          return true if (prev.between?("a", "z") || prev.between?("0", "9")) && char.between?("A", "Z")

          prev.between?("A", "Z") && char.between?("A", "Z") && nxt&.between?("a", "z")
        end

        def humanize_tool(name, args)
          normalized = snake_case_tool_name(name)
          verb_entry = TOOL_VERBS.find { |pattern, _| pattern.match?(normalized) }
          label = if verb_entry
                    verb_entry[1]
                  else
                    cleaned = name.tr("_", " ")
                    cleaned.empty? ? "Tool" : cleaned[0].upcase + cleaned[1..]
                  end
          target = extract_tool_preview(args)
          target = File.basename(target) if !target.empty? && /(^|_)(read|edit|write|create|open|view)(_|$)/.match?(normalized)
          [label, target]
        end

        def extract_tool_preview(args)
          return "" if args.nil?

          if args.is_a?(String)
            parsed = begin
              JSON.parse(args)
            rescue JSON::ParserError
              nil
            end
            return extract_tool_preview(parsed) if parsed.is_a?(Hash)

            return PayloadSanitizer.scrub_text(args.strip.lines.first)[0, 72]
          end

          return "" unless args.is_a?(Hash)

          FILE_PREVIEW_KEYS.each do |key|
            val = args.key?(key) ? args[key] : args[key.to_sym]
            next if val.nil?

            str = val.to_s.strip
            return PayloadSanitizer.scrub_text(str.lines.first)[0, 72] unless str.empty?
          end
          ""
        end

        def format_tool_args(name, raw_args)
          return name if raw_args.nil?

          "#{name}\n#{format_json(raw_args)}"
        end

        def format_json(value)
          return PayloadSanitizer.scrub_text(value) if value.is_a?(String)

          PayloadSanitizer.json_safe(value, pretty: true)
        end

        def format_conversation_title(raw)
          clean = PayloadSanitizer.redact_text(raw.to_s).gsub(/\s+/, " ").strip
          return ["New conversation", false] if clean.empty?

          truncated = clean.length > MAX_TITLE_LEN ? "#{clean[0, MAX_TITLE_LEN]}…" : clean
          [truncated, true]
        end

        def resolve_tool_status(has_output:, is_error:, status:)
          return "error" if is_error
          return "done" if has_output
          return "muted" if ["cancelled", "muted"].include?(status.to_s)

          "running"
        end

        def sanitize_dom_key(raw)
          cleaned = raw.to_s.gsub(/[^a-zA-Z0-9_-]/, "_")
          cleaned.empty? ? "tool_#{SecureRandom.hex(4)}" : cleaned[0, 96]
        end

        def normalize_hash(data)
          return {} unless data.is_a?(Hash)

          data.transform_keys(&:to_s)
        end

        def truthy?(val)
          return false if val.nil? || val == false || (val.is_a?(Numeric) && val.zero?)

          !["false", "0", ""].include?(val)
        end

        def fetch(hash, key)
          return nil unless hash.is_a?(Hash)

          hash.key?(key) ? hash[key] : hash[key.to_s]
        end
      end
    end
  end
end
