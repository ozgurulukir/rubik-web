# frozen_string_literal: true

require "time"
require "rubik"
require_relative "history_store"

module Rubik
  module Web
    class HistoryService
      include HistoryStore

      ID_PATTERN = HistoryStore::ID_PATTERN

      class InvalidSessionIdError < Rubik::Web::Error; end
      class SessionNotFoundError < Rubik::Web::Error; end

      def initialize(session_manager:, root_dir: nil, sessions_dir: nil, home_dir: nil, config: nil)
        @session_manager = session_manager
        @root_dir = root_dir
        @sessions_dir = sessions_dir
        @home_dir = home_dir
        @config = config
      end

      def list_sessions
        by_id = persisted_sessions.each_with_object({}) do |meta, acc|
          id = meta[:id].to_s
          next unless ID_PATTERN.match?(id)

          acc[id] = {
            id: id, active: false, live: false, scope: meta[:scope].to_s, start_time: meta[:start_time].to_s,
            mtime: meta[:mtime]&.iso8601, event_count: meta[:event_count].to_i,
            last_prompt: redact_text(meta[:last_prompt].to_s, limit: TranscriptReader::MAX_PREVIEW_CHARS)
          }
        end

        @session_manager.ids.each do |id|
          session = @session_manager[id]
          next if session.nil? || session.disposed?
          next unless same_root?(session.root_dir, effective_root_dir)

          existing = by_id[id] || {}
          created_at = session.respond_to?(:created_at) ? session.created_at : nil
          last_prompt = existing[:last_prompt].to_s.strip
          last_prompt = last_user_prompt(session) if last_prompt.empty?
          by_id[id] = existing.merge(
            id: session.id, active: true, live: true, scope: existing[:scope] || "active",
            mtime: existing[:mtime] || created_at&.iso8601,
            created_at: created_at&.iso8601 || existing[:mtime],
            last_prompt: last_prompt,
            message_count: session.conversation_history.size, active_model: session.active_model, active_role: session.active_role,
            status: session.status
          )
        end

        by_id.values.sort_by { |entry| -parse_timestamp(entry[:mtime] || entry[:created_at]) }
      end

      def read_transcript(session_id, root_dir: nil)
        id = validate_id!(session_id)
        scope_root = root_dir || effective_root_dir
        active_session = @session_manager[id]
        active_session = nil if active_session && !same_root?(active_session.root_dir, scope_root)
        file = find_persisted_file(id)

        if file
          opened = open_confined_file(file, persisted_session_base_dirs)
          if opened
            io, = opened
            begin
              persisted = TranscriptReader.read(io)
              return { session_id: id, source: active_session ? "active" : "persisted", messages: persisted } unless persisted.empty?
            ensure
              io.close
            end
          end
        end

        if active_session
          messages = active_session.conversation_history.map do |msg|
            { role: msg[:role].to_s, content: redact_text(msg[:content].to_s, limit: TranscriptReader::MAX_STRING_CHARS) }
          end
          return { session_id: id, source: "active", messages: messages }
        end

        raise SessionNotFoundError, "Session '#{id}' not found." unless file

        { session_id: id, source: "persisted", messages: [] }
      end

      # Deletes all persisted transcript files matching the id (across
      # confined base directories) and disposes the in-memory session if
      # active. Raises SessionNotFoundError when the id is unknown to both
      # stores so callers can answer 404.
      def delete_session(session_id)
        id = validate_id!(session_id)
        active = @session_manager[id]
        active = nil if active && !same_root?(active.root_dir, effective_root_dir)
        files = persisted_candidate_files(id)
        raise SessionNotFoundError, "Session '#{id}' not found." unless files.any? || active

        if active
          @session_manager.delete(id, reject_active_turn: true)
        else
          @session_manager.delete_snapshot_dir(id)
        end
        base_dirs = persisted_session_base_dirs
        files.each { |file| delete_persisted_file(file, base_dirs) }
        { deleted: true, session_id: id }
      end

      def resume(target_session:, source_session_id:)
        id = validate_id!(source_session_id)
        active_source = @session_manager[id]
        raise SessionNotFoundError, "Session '#{id}' not found." if active_source && !same_root?(active_source.root_dir, target_session.root_dir)

        transcript = read_transcript(id, root_dir: target_session.root_dir)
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

      def effective_root_dir
        @root_dir || @session_manager.default_root_dir
      end

      def same_root?(left, right)
        return false if left.nil? || right.nil?

        File.realpath(left.to_s) == File.realpath(right.to_s)
      rescue SystemCallError
        File.expand_path(left.to_s) == File.expand_path(right.to_s)
      end

      # Workspace-scoped transcript directories only. Global
      # ~/.rubik/sessions entries have no single workspace root, so resuming
      # one from a workspace would append new turns to another root's file.
      def session_search_dirs
        root = effective_root_dir
        dirs = if @sessions_dir
                 [@sessions_dir]
               else
                 [Rubik::Storage::Layout.sessions_dir_for(root, @config, legacy: @config.nil?)] +
                   Rubik::Session::Manager.absorbed_sessions_dirs(root, @config) +
                   [Rubik::Session::Manager.project_sessions_dir(root)]
               end
        storage_root = storage_root_for_config
        dirs.compact.map { |d| File.expand_path(d.to_s) }.uniq.select { |d| confined_base_dir?(d, root, storage_root) }
      rescue StandardError
        []
      end

      def storage_root_for_config
        Rubik::Storage::Layout.storage_root(@config)
      rescue StandardError
        nil
      end

      def persisted_session_base_dirs
        session_search_dirs
      end

      def delete_persisted_file(file, base_dirs = persisted_session_base_dirs)
        opened = open_confined_file(file, base_dirs)
        return nil unless opened

        io, real_target = opened
        begin
          return nil unless File.realpath(file) == real_target

          File.delete(file)
        ensure
          io.close
        end
      rescue SystemCallError
        nil
      end

      def last_user_prompt(session)
        return "" unless session.respond_to?(:conversation_history)

        history = session.conversation_history
        return "" unless history.respond_to?(:reverse_each)

        last_user = history.reverse_each.find { |msg| msg[:role].to_s == "user" && !msg[:content].to_s.strip.empty? }
        return "" unless last_user

        redact_text(last_user[:content].to_s, limit: TranscriptReader::MAX_PREVIEW_CHARS)
      end

      def parse_timestamp(value)
        return 0.0 if value.nil? || value.to_s.empty?

        Time.parse(value.to_s).to_f
      rescue ArgumentError
        0.0
      end

      def redact_text(text, limit: nil)
        TranscriptReader.redact_text(text, limit: limit)
      end
    end
  end
end
