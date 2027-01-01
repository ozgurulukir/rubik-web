# frozen_string_literal: true

require "weakref"

module Rubik
  module Web
    # Per-session scoped view over a caller-supplied Rubik::Config.
    #
    # Reads inherit from the parent (including global/project/env layers and the
    # session-layer values present when the session boots), while all in-memory
    # writes land in this child's own overrides. Persistent writes (:project /
    # :global) are forwarded to the parent so operator bang commands still reach
    # disk. Each session owns its own event_bus and on_change listeners, so
    # sharing one Rubik::Config across sessions never shares apply authority.
    # Siblings sharing a parent are notified when a persisted key changes so
    # parent-derived listeners (such as the guard allowlist cache) stay fresh.
    class SessionConfig < Rubik::Config::Scoped
      # Per-parent list of WeakRef children held on the parent object. The
      # parent owns the array (so it cannot be collected while sessions use it),
      # while weak child refs avoid retaining disposed sessions.
      CHILDREN_IVAR = :@rubik_web_session_configs
      REGISTRY_MUTEX = Mutex.new

      class << self
        def register_child(parent, child)
          return if parent.frozen?

          REGISTRY_MUTEX.synchronize do
            children = parent.instance_variable_get(CHILDREN_IVAR) ||
                       parent.instance_variable_set(CHILDREN_IVAR, [])
            children.select!(&:weakref_alive?)
            children << WeakRef.new(child)
          end
        end

        def siblings_for(parent, exclude)
          REGISTRY_MUTEX.synchronize do
            children = parent.instance_variable_get(CHILDREN_IVAR)
            return [] unless children

            siblings = []
            children.reject! do |ref|
              if ref.weakref_alive?
                sibling = ref.__getobj__
                siblings << sibling unless sibling.equal?(exclude)
                false
              else
                true
              end
            end
            siblings
          end
        end
      end

      def initialize(parent)
        inherited = parent.respond_to?(:session_layer) && parent.session_layer.is_a?(Hash) ? parent.session_layer : {}
        super(parent, inherited)
        @event_bus = nil
        self.class.register_child(parent, self)
      end

      def session_layer
        @monitor.synchronize { deep_dup(@overrides) }
      end

      def defaults_layer
        parent_layer(:defaults_layer)
      end

      def global_layer
        parent_layer(:global_layer)
      end

      def project_layer
        parent_layer(:project_layer)
      end

      def env_layer
        parent_layer(:env_layer)
      end

      def set(key, value, persist: nil)
        return super unless persisting?(persist)

        old_val = fetch(key)
        parent_old_val = @parent.fetch(key)
        res = @parent.set(key, value, persist: persist)
        return res unless res.is_a?(Hash) && res[:ok]

        sync_persisted_key!(key, old_val: old_val, sibling_old_val: parent_old_val)
        res
      end

      def delete(key, persist: nil)
        return super unless persisting?(persist)

        old_val = fetch(key)
        parent_old_val = @parent.fetch(key)
        res = @parent.delete(key, persist: persist)
        return res unless res.is_a?(Hash) && res[:ok]

        sync_persisted_key!(key, old_val: old_val, sibling_old_val: parent_old_val, deleted: true)
        res
      end

      # Delivers a persisted-key change forwarded to the shared parent. Only
      # listeners fire; no local overrides are written, so session-level apply
      # authority stays isolated.
      def notify_persisted_change(key, new_val, old_val)
        return if local_override?(key)

        notify_change(key, new_val, old_val)
      end

      private

      # Drop any local shadow of a key persisted through the parent so reads
      # resolve to the parent's persisted value and local + sibling listeners
      # fire. old_val is captured before the parent write, since the parent's
      # data already reflects the new value by the time it returns.
      def sync_persisted_key!(key, old_val:, sibling_old_val:, deleted: false)
        @monitor.synchronize { deep_delete(@overrides, key) }
        new_val = fetch(key)
        return if old_val == new_val && sibling_old_val == new_val

        notify_change(key, new_val, old_val) if old_val != new_val
        self.class.siblings_for(@parent, self).each do |sibling|
          sibling.notify_persisted_change(key, new_val, sibling_old_val)
        end
        return unless deleted

        safe_emit(:config_deleted) { { key: key.to_s, old_val: redact_secret_value(key, old_val) } }
      end

      # A sibling with its own shadow override sees an unchanged effective value
      # when the parent's persisted key changes, so its listeners must not fire.
      def local_override?(key)
        keys = key.to_s.split(".", -1)
        return false if keys.empty? || keys.any?(&:empty?)

        @monitor.synchronize do
          node = @overrides
          keys.all? do |segment|
            if node.is_a?(Hash) && node.key?(segment)
              node = node[segment]
              true
            else
              false
            end
          end
        end
      end

      # Caller-supplied Rubik::Config::Scoped parents expose overrides instead
      # of named layers. Surface their merged chain as a fallback so layer
      # readers (e.g. lsp_explicitly_enabled?) still see explicit opt-ins.
      def parent_layer(name)
        if @parent.respond_to?(name)
          layer = @parent.public_send(name)
          return layer unless layer.nil?
        end
        return {} unless @parent.is_a?(Rubik::Config::Scoped)

        overrides = []
        node = @parent
        while node.is_a?(Rubik::Config::Scoped)
          overrides << (node.respond_to?(:overrides) ? node.overrides : node.instance_variable_get(:@overrides))
          node = node.parent
        end
        overrides.reverse.reduce({}) { |merged, layer| deep_merge(merged, layer || {}) }
      end
    end
  end
end
