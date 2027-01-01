# frozen_string_literal: true

require "date"
require "time"

module Rubik
  module Web
    module PartialPresenters
      # View-model builders for the conversation history sidebar partial.
      # Reuses HistoryService payloads so secret redaction and ID validation stay SSOT.
      module Sessions
        module_function

        def history_locals(session:, history_service:, query: nil, viewing_id: nil)
          raw_sessions = Array(history_service.list_sessions)
          trimmed_query = query.to_s.strip
          downcased = trimmed_query.downcase
          filtered = if downcased.empty?
                       raw_sessions
                     else
                       raw_sessions.select { |entry| entry_label(entry).downcase.include?(downcased) }
                     end

          active_id = session.id.to_s
          current_viewing = viewing_id.to_s.strip
          current_viewing = active_id if current_viewing.empty?

          groups = build_groups(filtered, active_id: active_id, viewing_id: current_viewing)
          {
            session_id: active_id,
            query: trimmed_query,
            viewing_id: current_viewing,
            groups: groups,
            empty_message: downcased.empty? ? "No past conversations" : "No matching conversations",
            announcement: announcement_text(filtered.length, downcased),
            busy: session.respond_to?(:turn_active?) && session.turn_active? == true
          }
        end

        def build_groups(sessions, active_id:, viewing_id:)
          groups = []
          sessions.each do |entry|
            stamp = (entry[:mtime] || entry[:created_at]).to_s
            group_name = group_label(stamp)
            groups << { label: group_name, items: [] } if groups.empty? || groups.last[:label] != group_name
            groups.last[:items] << present_entry(entry, stamp: stamp, active_id: active_id, viewing_id: viewing_id)
          end
          groups
        end

        def present_entry(entry, stamp:, active_id:, viewing_id:)
          id = entry[:id].to_s
          is_live = entry[:live] == true
          {
            id: id,
            label: entry_label(entry),
            meta: relative_time(stamp),
            is_active: id == active_id,
            is_viewing: id == viewing_id,
            is_live: is_live,
            resume_action: is_live ? "activate" : "resume"
          }
        end

        def entry_label(entry)
          raw = (entry[:last_prompt] || "").to_s.strip
          raw.empty? || raw == "No prompt" ? "New conversation" : raw
        end

        def group_label(iso_value, now: Time.now)
          return "Older" if iso_value.to_s.empty?

          then_time = Time.parse(iso_value.to_s).localtime
          today = Date.new(now.year, now.month, now.day)
          entry_day = Date.new(then_time.year, then_time.month, then_time.day)
          diff_days = (today - entry_day).to_i

          return "Today" if diff_days <= 0
          return "Yesterday" if diff_days == 1
          return "Previous 7 days" if diff_days <= 7

          "Older"
        rescue ArgumentError
          "Older"
        end

        def relative_time(iso_value, now: Time.now)
          return "" if iso_value.to_s.empty?

          then_time = Time.parse(iso_value.to_s)
          diff_sec = [0, (now - then_time).floor].max
          return "Just now" if diff_sec < 60
          return "#{diff_sec / 60}m ago" if diff_sec < 3600
          return "#{diff_sec / 3600}h ago" if diff_sec < 86_400

          days = diff_sec / 86_400
          return "Yesterday" if days == 1
          return "#{days}d ago" if days < 7

          then_time.localtime.strftime("%b %-d")
        rescue ArgumentError
          ""
        end

        def announcement_text(count, downcased_query)
          if downcased_query.empty?
            count == 1 ? "1 conversation in history" : "#{count} conversations in history"
          else
            count == 1 ? "1 conversation matches your search" : "#{count} conversations match your search"
          end
        end
      end
    end
  end
end
