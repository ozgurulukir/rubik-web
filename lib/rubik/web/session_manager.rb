# frozen_string_literal: true

require "digest"
require_relative "session"
require_relative "session_capacity"

module Rubik
  module Web
    class SessionManager
      include SessionCapacity

      # Upper bound on simultaneously registered sessions. Each session owns a
      # runtime context, EventBus subscriptions, recorder, buffer, and warmup
      # work, so unbounded creation grows threads/memory/disk without limit.
      MAX_SESSIONS = 16

      # Default snapshot dirs survive dispose/eviction so an evicted id can be
      # re-activated with its staged buffer intact. They still need bounded
      # retention: 30 days covers restarts and resume windows, while 4x
      # MAX_SESSIONS (64) caps total confined web-<id> dirs (registered + orphan)
      # on long-lived servers.
      SNAPSHOT_RETENTION_TTL = 30 * 24 * 60 * 60
      MAX_SNAPSHOT_DIRS = 64

      class SessionLimitError < Rubik::Web::Error; end
      class ShutdownError < Rubik::Web::Error; end

      SHUTDOWN_MESSAGE = "Cannot create a session because the server is shutting down."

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
        @shutting_down = false
        initialize_capacity
      end

      def create(root_dir: @default_root_dir, id: nil, **opts)
        creating_key = id&.to_s
        mark_creating!(creating_key) if creating_key
        begin
          reserve_session_slot!
          session = begin
            Session.new(root_dir: root_dir, id: id, **@default_session_opts.merge(opts))
          rescue StandardError
            release_slot!
            raise
          end
          register_session(session, set_default_if_missing: true)
        ensure
          unmark_creating!(creating_key) if creating_key
        end
      end

      def [](id)
        @mutex.synchronize do
          session = @sessions[id.to_s]
          touch_locked(id.to_s) if session && !session.disposed?
          session
        end
      end

      def fetch(id)
        @mutex.synchronize do
          session = @sessions.fetch(id.to_s)
          touch_locked(id.to_s) unless session.disposed?
          session
        end
      end

      def default_config
        @default_session_opts[:config]
      end

      def default_session
        existing = @mutex.synchronize do
          current = default_session_locked
          touch_locked(current.id) if current
          current
        end
        return existing if existing

        reserve_session_slot!
        candidate = begin
          Session.new(root_dir: @default_root_dir, **@default_session_opts)
        rescue StandardError
          release_slot!
          raise
        end

        mark_creating!(candidate.id)
        begin
          winner = @mutex.synchronize do
            release_slot_locked!
            raise ShutdownError, SHUTDOWN_MESSAGE if @shutting_down

            current = default_session_locked
            if current
              touch_locked(current.id)
              current
            else
              @sessions[candidate.id] = candidate
              @default_id = candidate.id
              touch_locked(candidate.id)
              prune_stale_snapshot_dirs_locked(candidate.id)
              candidate
            end
          end
          candidate.dispose! unless winner.equal?(candidate)
          winner
        ensure
          unmark_creating!(candidate.id)
        end
      rescue ShutdownError
        candidate&.dispose!
        raise
      end

      # Makes +id+ the default session served at "/". Returns [session, fresh]
      # where fresh is true when a new Session had to be booted for that id.
      # The previous session stays registered (its staged buffer is never
      # dropped implicitly); a running turn blocks the switch.
      # With create_if_missing: false, a missing or disposed id raises instead
      # of booting a fresh copy so a reattach can never silently create one.
      def activate(id, create_if_missing: true)
        key = id.to_s
        current = @mutex.synchronize { default_session_locked } || default_session
        return [current, false] if current.id == key

        raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}." if current.status[:turn_active]

        target = self[key]
        fresh = target.nil? || target.disposed?
        raise activation_error_for(target, key) if fresh && !create_if_missing

        target = create(id: key, root_dir: current.root_dir) if fresh
        @mutex.synchronize do
          if @shutting_down
            drop_registration_locked(key, target) if fresh && @sessions[key].equal?(target)
            raise ShutdownError, SHUTDOWN_MESSAGE
          end

          if current.status[:turn_active]
            drop_registration_locked(key, target) if fresh && @sessions[key].equal?(target)
            raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}."
          end

          registered = @sessions[key]
          unless registered.equal?(target) && !target.disposed?
            drop_registration_locked(key, target) if fresh && registered.equal?(target)
            raise activation_error_for(target, key)
          end

          @default_id = key
          touch_locked(key)
        end
        [target, fresh]
      rescue Session::TurnInProgressError, ShutdownError, HistoryService::SessionNotFoundError, Session::DisposedError
        target&.dispose! if fresh
        raise
      end

      # Creates a brand-new session and makes it the active default session.
      # Refuses to switch while a turn is active in the current session.
      def create_and_activate(root_dir: @default_root_dir, **)
        current = @mutex.synchronize { default_session_locked } || default_session
        raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{current.id}." if current.status[:turn_active]

        session = create(root_dir: root_dir, **)
        @mutex.synchronize do
          raise ShutdownError, SHUTDOWN_MESSAGE if @shutting_down || session.disposed?

          active = default_session_locked
          if active&.status&.dig(:turn_active)
            drop_registration_locked(session.id, session)
            raise Session::TurnInProgressError, "Cannot switch session because a turn is active in #{active.id}."
          end

          @default_id = session.id
          touch_locked(session.id)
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
          @last_used.delete(key)
          @default_id = nil if @default_id == key
          removed
        end
        session&.dispose!
        delete_snapshot_dir(key, except_session: session) if session.nil? || session.default_snapshot_dir?
        session
      end

      # Removes the web-managed default snapshot directory for an explicitly
      # deleted session. Never called on dispose or LRU eviction so crash-durable
      # resume (which reuses web-<id>) keeps its staged buffer intact.
      # A different live registration with the same id (e.g. in another root)
      # owns that snapshot and is never affected.
      def delete_snapshot_dir(id, except_session: nil)
        key = id.to_s
        return false unless Session::ID_PATTERN.match?(key)

        # Hold @mutex across the recheck and removal so a concurrent create
        # cannot register (or mark as creating) the same id in the middle of
        # deleting its directory.
        @mutex.synchronize do
          return false if @creating_ids.key?(key)

          existing = @sessions[key]
          if existing && !existing.disposed?
            return false unless existing.equal?(except_session)
            return false unless existing.default_snapshot_dir?
          end
          SessionBoot.remove_default_snapshot_dir(key)
        end
      end

      def dispose_all!
        @mutex.synchronize { @shutting_down = true }
        total = 0
        # Loop until a full snapshot yields nothing: an in-flight request may
        # insert a freshly booted session after an earlier pass cleared the map.
        loop do
          sessions = @mutex.synchronize do
            list = @sessions.values
            @sessions.clear
            @last_used.clear
            @default_id = nil
            list
          end
          break if sessions.empty?

          total += sessions.size
          sessions.each(&:dispose!)
        end
        total
      end

      private

      def max_sessions
        self.class::MAX_SESSIONS
      end

      def default_session_locked
        current = @default_id && @sessions[@default_id]
        current unless current.nil? || current.disposed?
      end

      def activation_error_for(target, key)
        if target&.disposed?
          Session::DisposedError.new("Session '#{key}' disposed.")
        else
          HistoryService::SessionNotFoundError.new("Session '#{key}' not found.")
        end
      end

      def drop_registration_locked(id, session)
        @sessions.delete(id) if @sessions[id].equal?(session)
        @last_used.delete(id)
      end

      def register_session(session, set_default_if_missing: false)
        replaced = @mutex.synchronize do
          release_slot_locked!
          raise ShutdownError, SHUTDOWN_MESSAGE if @shutting_down

          previous = @sessions[session.id]
          @sessions[session.id] = session
          @default_id = session.id if set_default_if_missing && !default_session_locked
          touch_locked(session.id)
          prune_stale_snapshot_dirs_locked
          previous
        end
        replaced.dispose! if replaced && replaced != session
        session
      rescue ShutdownError
        session.dispose!
        raise
      end
    end
  end
end
