# frozen_string_literal: true

require "digest"
require_relative "session"

module Rubik
  module Web
    class SessionManager
      attr_reader :default_root_dir, :sessions_dir

      # Deterministic, path-safe workspace identifier (short SHA-256 prefix).
      def self.workspace_id_for(root_dir)
        real = begin
          File.realpath(root_dir.to_s)
        rescue SystemCallError
          File.expand_path(root_dir.to_s)
        end
        Digest::SHA256.hexdigest(real)[0, 12]
      end

      def initialize(default_root_dir: Dir.pwd, sessions_dir: nil, allow_unsafe_tools: false, **default_session_opts)
        @default_root_dir = File.expand_path(default_root_dir)
        @sessions_dir = sessions_dir
        @allow_unsafe_tools = allow_unsafe_tools == true
        @default_session_opts = default_session_opts.merge(
          sessions_dir: sessions_dir,
          allow_unsafe_tools: @allow_unsafe_tools
        )
        @mutex = Mutex.new
        @sessions = {}
        @default_id = nil
      end

      def create(root_dir: @default_root_dir, id: nil, **opts)
        session = Session.new(root_dir: root_dir, id: id, **@default_session_opts.merge(opts))
        replaced = @mutex.synchronize do
          previous = @sessions[session.id]
          @sessions[session.id] = session
          @default_id ||= session.id
          previous
        end
        replaced.dispose! if replaced && replaced != session
        session
      end

      def [](id)
        @mutex.synchronize { @sessions[id.to_s] }
      end

      def fetch(id)
        @mutex.synchronize { @sessions.fetch(id.to_s) }
      end

      def default_config
        @default_session_opts[:config]
      end

      def default_session
        existing = @mutex.synchronize do
          @default_id && @sessions[@default_id]
        end
        return existing if existing && !existing.disposed?

        candidate = Session.new(root_dir: @default_root_dir, **@default_session_opts)
        winner = nil
        @mutex.synchronize do
          current = @default_id && @sessions[@default_id]
          if current && !current.disposed?
            winner = current
          else
            @sessions[candidate.id] = candidate
            @default_id = candidate.id
            winner = candidate
          end
        end
        candidate.dispose! unless winner.equal?(candidate)
        winner
      end

      # Makes +id+ the default session served at "/". Returns [session, fresh]
      # where fresh is true when a new Session had to be booted for that id.
      # The previous session stays registered (its staged buffer is never
      # dropped implicitly); a running turn blocks the switch.
      def activate(id)
        key = id.to_s
        current = default_session
        return [current, false] if current.id == key

        raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}." if current.status[:turn_active]

        target = self[key]
        fresh = target.nil? || target.disposed?
        target = create(id: key, root_dir: current.root_dir) if fresh
        @mutex.synchronize do
          if current.status[:turn_active]
            @sessions.delete(key) if fresh && @sessions[key].equal?(target)
            raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}."
          end

          @default_id = key
        end
        [target, fresh]
      rescue Session::TurnInProgressError
        target&.dispose! if fresh
        raise
      end

      # Creates a brand-new session and makes it the active default session.
      # Refuses to switch while a turn is active in the current session.
      def create_and_activate(root_dir: @default_root_dir, **)
        current = default_session
        raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}." if current.status[:turn_active]

        session = create(root_dir: root_dir, **)
        @mutex.synchronize do
          active = @default_id && @sessions[@default_id]
          if active&.status&.dig(:turn_active)
            @sessions.delete(session.id)
            raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{active.id}."
          end

          @default_id = session.id
        end
        session
      rescue Session::TurnInProgressError
        session&.dispose!
        raise
      end

      def ids
        @mutex.synchronize { @sessions.keys }
      end

      def size
        @mutex.synchronize { @sessions.size }
      end

      def delete(id, reject_active_turn: false)
        key = id.to_s
        session = @mutex.synchronize do
          existing = @sessions[key]
          raise Session::TurnInProgressError, "Cannot delete a session while its turn is active." if reject_active_turn && existing&.status&.dig(:turn_active)

          removed = @sessions.delete(key)
          @default_id = nil if @default_id == key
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
