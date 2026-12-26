# frozen_string_literal: true

require_relative "session"

module Rubik
  module Web
    class SessionManager
      attr_reader :default_root_dir

      def initialize(default_root_dir: Dir.pwd, **default_session_opts)
        @default_root_dir = File.expand_path(default_root_dir)
        @default_session_opts = default_session_opts
        @mutex = Mutex.new
        @sessions = {}
        @default_id = nil
      end

      def create(root_dir: @default_root_dir, id: nil, **opts)
        session = Session.new(root_dir: root_dir, id: id, **@default_session_opts.merge(opts))
        @mutex.synchronize do
          @sessions[session.id] = session
          @default_id ||= session.id
        end
        session
      end

      def [](id)
        @mutex.synchronize { @sessions[id.to_s] }
      end

      def fetch(id)
        @mutex.synchronize { @sessions.fetch(id.to_s) }
      end

      def default_session
        existing = @mutex.synchronize do
          @default_id && @sessions[@default_id]
        end
        return existing if existing && !existing.disposed?

        create(root_dir: @default_root_dir)
      end

      def ids
        @mutex.synchronize { @sessions.keys }
      end

      def size
        @mutex.synchronize { @sessions.size }
      end

      def delete(id)
        key = id.to_s
        session = @mutex.synchronize do
          removed = @sessions.delete(key)
          @default_id = @sessions.keys.first if @default_id == key
          removed
        end
        session&.dispose!
        session
      end

      def dispose_all!
        sessions = @mutex.synchronize do
          list = @sessions.values
          @sessions.clear
          @default_id = nil
          list
        end
        sessions.each(&:dispose!)
        sessions.size
      end
    end
  end
end
