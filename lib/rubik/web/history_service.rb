# frozen_string_literal: true

require "json"
require "time"
require "rubik"

module Rubik
  module Web
    class HistoryService
      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/
      SENSITIVE_KEY_PATTERN = /api[_-]?key|token|secret|password|authorization|credential/i
      USER_EVENT_TYPES = ["user_turn", "prompt", "input"].freeze
      ASSISTANT_EVENT_TYPES = ["assistant_response", "assistant"].freeze

      class InvalidSessionIdError < Rubik::Web::Error; end
      class SessionNotFoundError < Rubik::Web::Error; end

      def initialize(session_manager:, root_dir: nil, sessions_dir: nil, home_dir: nil, config: nil)
        @session_manager = session_manager
        @root_dir = root_dir
        @sessions_dir = sessions_dir || session_manager.sessions_dir
        @home_dir = home_dir
        @config = config
      end

      def list_sessions
        by_id = persisted_sessions.each_with_object({}) do |meta, acc|
          id = meta[:id].to_s
          next unless ID_PATTERN.match?(id)

          acc[id] = {
            id: id, active: false, scope: meta[:scope].to_s, start_time: meta[:start_time].to_s,
            mtime: meta[:mtime]&.iso8601, event_count: meta[:event_count].to_i, last_prompt: redact_text(meta[:last_prompt].to_s)
          }
        end

        @session_manager.ids.each do |id|
          session = @session_manager[id]
          next unless session

          existing = by_id[id] || {}
          created_at = session.respond_to?(:created_at) ? session.created_at : nil
          last_prompt = existing[:last_prompt].to_s.strip
          last_prompt = last_user_prompt(session) if last_prompt.empty?
          by_id[id] = existing.merge(
            id: session.id, active: true, scope: existing[:scope] || "active",
            mtime: existing[:mtime] || created_at&.iso8601,
            created_at: created_at&.iso8601 || existing[:mtime],
            last_prompt: last_prompt,
            message_count: session.conversation_history.size, active_model: session.active_model, active_role: session.active_role
          )
        end

        by_id.values.sort_by { |entry| -parse_timestamp(entry[:mtime] || entry[:created_at]) }
      end

      def read_transcript(session_id)
        id = validate_id!(session_id)
        active_session = @session_manager[id]
        file = find_persisted_file(id)

        if active_session && (!file || !active_session.conversation_history.empty?)
          messages = active_session.conversation_history.map do |msg|
            { role: msg[:role].to_s, content: redact_text(msg[:content].to_s) }
          end
          return { session_id: id, source: "active", messages: messages }
        end

        raise SessionNotFoundError, "Session '#{id}' not found." unless file

        { session_id: id, source: "persisted", messages: parse_transcript_file(file) }
      end

      # Deletes the persisted transcript file (if any) and disposes the
      # in-memory session (if active). Raises SessionNotFoundError when the
      # id is unknown to both stores so callers can answer 404.
      def delete_session(session_id)
        id = validate_id!(session_id)
        active = @session_manager[id]
        raise Session::TurnInProgressError, "Cannot delete a session while its turn is active." if active&.status&.dig(:turn_active)

        file = find_persisted_file(id)
        raise SessionNotFoundError, "Session '#{id}' not found." unless file || active

        @session_manager.delete(id) if active
        File.delete(file) if file && File.file?(file)
        { deleted: true, session_id: id }
      end

      def resume(target_session:, source_session_id:)
        id = validate_id!(source_session_id)
        transcript = read_transcript(id)
        conversation = transcript[:messages].select { |m| ["user", "assistant"].include?(m[:role]) && !m[:content].strip.empty? }
        target_session.load_history!(conversation)

        { session_id: target_session.id, resumed_from: id, message_count: conversation.size, messages: transcript[:messages] }
      end

      private

      def validate_id!(value)
        id = value.to_s
        return id if ID_PATTERN.match?(id)

        raise InvalidSessionIdError, "Invalid session id '#{id}'. Allowed characters: letters, digits, underscores, hyphens."
      end

      def persisted_sessions
        if @sessions_dir
          return [] unless File.directory?(@sessions_dir)

          Dir.glob(File.join(@sessions_dir, "*.jsonl")).filter_map do |file|
            Rubik::Session::Manager.parse_session_file(file, :project)
          end
        else
          root = @root_dir || @session_manager.default_root_dir
          Rubik::Session::Manager.list_sessions(root, @home_dir || Dir.home, config: @config)
        end
      end

      def find_persisted_file(id)
        if @sessions_dir
          candidate = File.join(@sessions_dir, "#{id}.jsonl")
          expanded_dir = File.expand_path(@sessions_dir)
          expanded_file = File.expand_path(candidate)
          return expanded_file if expanded_file.start_with?("#{expanded_dir}/") && File.file?(expanded_file)

          return nil
        end

        meta = persisted_sessions.find { |s| s[:id].to_s == id }
        meta ? meta[:path] : nil
      end

      def parse_transcript_file(file)
        messages = []
        File.foreach(file, encoding: "UTF-8", invalid: :replace, undef: :replace) do |line|
          next if line.strip.empty?

          event = parse_json_line(line)
          next unless event.is_a?(Hash)

          entry = normalize_event(event)
          messages << entry if entry
        end
        messages
      end

      def parse_json_line(line)
        JSON.parse(line)
      rescue JSON::ParserError
        nil
      end

      def normalize_event(event)
        type = event["type"].to_s
        payload = sanitize_value(event["payload"])
        ts = event["ts"]&.to_s

        if USER_EVENT_TYPES.include?(type)
          content = extract_text(payload)
          return nil if content.empty?

          { role: "user", content: content, ts: ts }.compact
        elsif ASSISTANT_EVENT_TYPES.include?(type)
          content = extract_text(payload)
          return nil if content.empty?

          { role: "assistant", content: content, ts: ts }.compact
        elsif type == "tool_call" && payload.is_a?(Hash)
          { role: "tool_call", tool: payload["tool"].to_s, ts: ts }.compact
        elsif type == "tool_result" && payload.is_a?(Hash)
          { role: "tool_result", tool: payload["tool"].to_s, status: payload["status"].to_s, ts: ts }.compact
        end
      end

      def extract_text(payload)
        raw = case payload
              when Hash then payload["content"] || payload["text"] || payload["command"] || ""
              when String then payload
              else ""
              end
        redact_text(raw.to_s)
      end

      def sanitize_value(value)
        case value
        when Hash
          value.each_with_object({}) do |(k, v), acc|
            next if SENSITIVE_KEY_PATTERN.match?(k.to_s)

            acc[k.to_s] = sanitize_value(v)
          end
        when Array
          value.map { |item| sanitize_value(item) }
        when String
          redact_text(value)
        else
          value
        end
      end

      def last_user_prompt(session)
        history = session.respond_to?(:conversation_history) ? session.conversation_history : []
        last_user = history.reverse.find { |msg| msg[:role].to_s == "user" && !msg[:content].to_s.strip.empty? }
        redact_text(last_user[:content].to_s)
      rescue StandardError
        ""
      end

      def parse_timestamp(value)
        return 0.0 if value.nil? || value.to_s.empty?

        Time.parse(value.to_s).to_f
      rescue ArgumentError
        0.0
      end

      def redact_text(text)
        defined?(Rubik::Redactor) && Rubik::Redactor.respond_to?(:redact) ? Rubik::Redactor.redact(text.to_s) : text.to_s
      end
    end
  end
end
