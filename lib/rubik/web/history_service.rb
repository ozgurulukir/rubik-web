# frozen_string_literal: true

require "time"
require "rubik"

module Rubik
  module Web
    class HistoryService
      ID_PATTERN = /\A[a-zA-Z0-9_-]+\z/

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

        if file
          persisted = TranscriptReader.read(file)
          return { session_id: id, source: active_session ? "active" : "persisted", messages: persisted } unless persisted.empty?
        end

        if active_session
          messages = active_session.conversation_history.map do |msg|
            { role: msg[:role].to_s, content: redact_text(msg[:content].to_s) }
          end
          return { session_id: id, source: "active", messages: messages }
        end

        raise SessionNotFoundError, "Session '#{id}' not found." unless file

        { session_id: id, source: "persisted", messages: [] }
      end

      # Deletes the persisted transcript file (if any) and disposes the
      # in-memory session (if active). Raises SessionNotFoundError when the
      # id is unknown to both stores so callers can answer 404.
      def delete_session(session_id)
        id = validate_id!(session_id)
        active = @session_manager[id]
        file = find_persisted_file(id)
        raise SessionNotFoundError, "Session '#{id}' not found." unless file || active

        @session_manager.delete(id, reject_active_turn: true) if active
        delete_persisted_file(file) if file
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
            # Skip entries whose realpath escapes the sessions dir (e.g. a
            # symlinked transcript pointing outside) before parsing, so
            # list_sessions cannot disclose their metadata.
            next unless confined?(file, [@sessions_dir])

            Rubik::Session::Manager.parse_session_file(file, :project)
          end
        else
          root = @root_dir || @session_manager.default_root_dir
          base_dirs = persisted_session_base_dirs
          Rubik::Session::Manager.list_sessions(root, @home_dir || Dir.home, config: @config).select do |meta|
            confined?(meta[:path], base_dirs)
          end
        end
      end

      # Confines persisted transcripts to their session directories after
      # resolving symlinks (#49): a lexical expand_path prefix check does
      # not stop a symlinked file (or directory) inside the sessions dir
      # from pointing outside the workspace, so the realpath of both the
      # candidate and the base dir must agree. Missing files and realpath
      # failures fail closed instead of raising.
      # Returns the lexical candidate/meta path once its realpath is
      # confined, so delete_session unlinks the alias itself (not the
      # inside-alias target) while read_transcript still follows the
      # confined alias to its target.
      def find_persisted_file(id)
        if @sessions_dir
          candidate = File.join(@sessions_dir, "#{id}.jsonl")
          return candidate if confined?(candidate, [@sessions_dir])

          return nil
        end

        meta = persisted_sessions.find { |s| s[:id].to_s == id }
        return nil unless meta && confined?(meta[:path], persisted_session_base_dirs)

        meta[:path]
      end

      # Fail closed when no search dirs resolve: an empty list makes
      # confined? return false (e.g. a relative meta path must not widen
      # the base to its dirname, which could be ".").
      def persisted_session_base_dirs
        session_search_dirs
      end

      def session_search_dirs
        root = @root_dir || @session_manager.default_root_dir
        Rubik::Session::Manager.session_search_dirs(root, @home_dir || Dir.home, config: @config).map(&:first)
      rescue StandardError
        []
      end

      def confined?(path, base_dirs)
        return false if path.nil? || path.to_s.empty? || Array(base_dirs).empty?

        real_file = File.realpath(path.to_s)
        return false unless File.file?(real_file)

        Array(base_dirs).any? { |dir| within_real_dir?(real_file, dir) }
      rescue SystemCallError
        false
      end

      def within_real_dir?(real_file, dir)
        return false if dir.nil? || dir.to_s.empty?

        real_dir = File.realpath(dir.to_s)
        real_file.start_with?("#{real_dir}#{File::SEPARATOR}")
      rescue SystemCallError
        false
      end

      def delete_persisted_file(file)
        File.delete(file)
      rescue Errno::ENOENT
        nil
      end

      def last_user_prompt(session)
        return "" unless session.respond_to?(:conversation_history)

        history = session.conversation_history
        return "" unless history.respond_to?(:reverse_each)

        last_user = history.reverse_each.find { |msg| msg[:role].to_s == "user" && !msg[:content].to_s.strip.empty? }
        return "" unless last_user

        redact_text(last_user[:content].to_s)
      end

      def parse_timestamp(value)
        return 0.0 if value.nil? || value.to_s.empty?

        Time.parse(value.to_s).to_f
      rescue ArgumentError
        0.0
      end

      def redact_text(text)
        TranscriptReader.redact_text(text)
      end
    end
  end
end
