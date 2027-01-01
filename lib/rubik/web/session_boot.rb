# frozen_string_literal: true

require "fileutils"
require_relative "workspace_warmup"
require_relative "session_config"
require_relative "session_coeffects"

module Rubik
  module Web
    # Session boot concerns: runtime context, durable transcript recorder,
    # virtual-buffer workspace, coeffects, tools, and identity validation.
    module SessionBoot
      include SessionCoeffects

      AUTO_APPLY_CONFIG_KEYS = [
        "buffer.model_can_apply",
        "subagents.auto_apply_buffer",
        "buffer.auto_apply"
      ].freeze

      module_function

      def default_snapshot_root
        File.expand_path(File.join(Rubik::Platform.home_dir, ".rubik", "snapshots"))
      end

      def default_snapshot_dir_for(id)
        File.join(default_snapshot_root, "web-#{id}")
      end

      # Removes only a web-managed default snapshot directory on explicit
      # session deletion. Refuses symlinks and anything outside the default
      # snapshots root so an embedder-supplied or tampered path is never erased.
      def remove_default_snapshot_dir(id)
        return false unless Session::ID_PATTERN.match?(id.to_s)

        root = default_snapshot_root
        expected_name = "web-#{id}"
        target = File.join(root, expected_name)
        return false unless File.exist?(target) && !File.symlink?(target)

        real_root = File.realpath(root)
        real_target = File.realpath(target)
        return false unless File.directory?(real_target)
        return false unless File.basename(real_target) == expected_name && File.dirname(real_target) == real_root

        FileUtils.rm_rf(real_target)
        true
      rescue SystemCallError
        false
      end

      private

      def boot_runtime!(event_bus)
        @runtime_manager = Rubik::Runtime::Manager.new
        @context = @runtime_manager.context.extend

        @broadcaster = Broadcaster.new
        @context.on_dispose { @broadcaster.close }

        @approval_broker = ApprovalBroker.new(
          on_event: lambda do |event, data|
            @broadcaster.publish(event: event, data: PayloadSanitizer.sanitize(data).merge(session_id: @id))
          end
        )
        @context.on_dispose { @approval_broker.dispose! }

        @subagent_tracker = SubagentTracker.new
        @owns_event_bus = event_bus.nil?
        @event_bus = event_bus || Rubik::EventBus.new
        @context.on_dispose { @event_bus.stop } if @owns_event_bus
        subscribe_event_bus!
      end

      # Config must exist before boot_recorder! resolves the storage-aware
      # sessions directory via Storage::Layout.sessions_dir_for. Caller-supplied
      # Rubik::Config instances are wrapped in a per-session scoped child so
      # auto-apply writes, event_bus rebinding, and on_change listeners never
      # leak across sessions sharing the same parent config.
      def boot_config!(config)
        @config = config.nil? ? Rubik::Config.new(root_dir: @root_dir) : build_session_config(config)
        @config.event_bus = @event_bus
        @config_forbids_model_apply = config_forbids_model_apply?
        sync_auto_apply_config!(@auto_apply_mode)
      end

      def build_session_config(config)
        config.is_a?(Rubik::Config) ? SessionConfig.new(config) : config
      end

      # Checks non-session layers (env > project > global) so a shared
      # Rubik::Config written by another session's session_layer does not
      # latch buffer.model_can_apply: false here. Falls back to Config.get
      # for Hash, Scoped, and stub configs.
      def config_forbids_model_apply?
        key = "buffer.model_can_apply"
        if @config.respond_to?(:env_layer) && @config.respond_to?(:project_layer) && @config.respond_to?(:global_layer) &&
           (@config.env_layer.is_a?(Hash) || @config.project_layer.is_a?(Hash) || @config.global_layer.is_a?(Hash))
          [@config.env_layer, @config.project_layer, @config.global_layer].each do |layer|
            present, value = dig_config_key(layer, key)
            return value == false if present
          end
          false
        else
          Rubik::Config.get(@config, key, true) == false
        end
      end

      # Keeps @config's in-memory session scope synchronized with the session
      # auto-apply policy without touching disk (persist: nil). Subagents stay
      # on buffer.auto_apply (subagents.auto_apply_buffer: false) instead of
      # forcing "always", and explicit buffer.model_can_apply: false from user
      # config is never escalated. Returns a rollback Proc for the caller.
      # Caller-supplied Rubik::Config instances are wrapped in a per-session
      # SessionConfig, so these writes stay local to this session.
      def sync_auto_apply_config!(mode)
        return nil unless @config.respond_to?(:set)

        model_can_apply = mode != "manual" && !@config_forbids_model_apply
        writes = if model_can_apply
                   [
                     ["subagents.auto_apply_buffer", false],
                     ["buffer.auto_apply", mode],
                     ["buffer.model_can_apply", true]
                   ]
                 else
                   [
                     ["buffer.model_can_apply", false],
                     ["subagents.auto_apply_buffer", false],
                     ["buffer.auto_apply", mode]
                   ]
                 end

        snapshot = snapshot_auto_apply_config
        applied_keys = []
        begin
          writes.each do |key, value|
            @config.set(key, value, persist: nil)
            applied_keys << key
          end
        rescue StandardError
          restore_auto_apply_config!(snapshot, applied_keys)
          raise
        end
        -> { restore_auto_apply_config!(snapshot, applied_keys) }
      end

      def snapshot_auto_apply_config
        if @config.respond_to?(:session_layer) && @config.session_layer.is_a?(Hash)
          AUTO_APPLY_CONFIG_KEYS.to_h { |key| [key, dig_config_key(@config.session_layer, key)] }
        elsif @config.respond_to?(:overrides) && @config.overrides.is_a?(Hash)
          AUTO_APPLY_CONFIG_KEYS.to_h { |key| [key, dig_config_key(@config.overrides, key)] }
        elsif @config.respond_to?(:fetch)
          AUTO_APPLY_CONFIG_KEYS.to_h { |key| [key, [true, @config.fetch(key)]] }
        else
          {}
        end
      end

      # Restores buffer.model_can_apply first when reverting away from true
      # (fail-closed) and last when reverting back to true.
      def restore_auto_apply_config!(snapshot, keys)
        ordered = keys.sort_by do |key|
          next 0 unless key == "buffer.model_can_apply"

          present, prev_val = snapshot[key]
          present && prev_val == true ? 1 : -1
        end
        ordered.each do |key|
          next unless snapshot.key?(key)

          present, prev_val = snapshot[key]
          begin
            if present
              @config.set(key, prev_val, persist: nil)
            elsif @config.respond_to?(:delete)
              @config.delete(key, persist: nil)
            end
          rescue StandardError => e
            log_web_warn("failed to roll back config key #{key} for session #{@id}", e)
          end
        end
      end

      def dig_config_key(hash, key)
        return [false, nil] unless hash.is_a?(Hash)

        node = hash
        key.split(".").each do |segment|
          return [false, nil] unless node.is_a?(Hash) && node.key?(segment)

          node = node[segment]
        end
        [true, node]
      end

      # Appends to <sessions_dir>/<id>.jsonl so resumed sessions keep one
      # durable transcript and show up in Rubik's own session listings.
      def boot_recorder!(sessions_dir)
        dir = sessions_dir || Rubik::Storage::Layout.sessions_dir_for(@root_dir, @config)
        @recorder = Rubik::Session::Recorder.new(sessions_dir: dir, session_name: "#{@id}.jsonl", root_dir: @root_dir)
        return unless File.exist?(@recorder.session_file)

        @recorder.switch_session_file(@recorder.session_file, cleanup_empty_current: false)
      end

      def boot_workspace!(snapshot_dir:, llm_router:)
        boot_buffers!(snapshot_dir: snapshot_dir)
        @adapter_registry = Rubik::Adapter::Registry.new
        boot_coeffects!(llm_router: llm_router)
        boot_tools!
      end

      # @config is initialized in boot_config! before boot_recorder! resolves
      # the storage-aware sessions directory.
      def boot_buffers!(snapshot_dir:)
        # One config-backed policy guard shared by the buffer manager, tools,
        # and sandbox so security.approval_mode reaches the shell approval path.
        @guard = Rubik::Security::Guard.for_config(@config, root_dir: @root_dir)
        @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @root_dir, event_bus: @event_bus, config: @config, guard: @guard)
        @snapshot_dir_default = snapshot_dir.nil?
        @snapshot_dir = snapshot_dir ? File.expand_path(snapshot_dir) : default_snapshot_dir
        @snapshot_store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snapshot_dir)
        @buffer_manager.snapshot_store = @snapshot_store
      end

      def boot_tools!
        @tool_registry = Rubik::Tools::Registry.build_default(
          buffer_manager: @buffer_manager, shell: @shell, runtime_manager: @runtime_manager,
          lsp_manager: @lsp_manager,
          config: @config, root_dir: @root_dir, context_index: @context_index,
          subagent_supervisor: @subagent_supervisor
        )
        ToolPolicy.apply!(@tool_registry, allow_unsafe_tools: @allow_unsafe_tools)
        @shell.tool_registry = @tool_registry
        @subagent_supervisor.tool_registry = @tool_registry
        boot_tool_epochs!
      end

      def build_ui_approval_callback
        broker = @approval_broker
        disposed_probe = -> { disposed? }
        lambda do |prompt, default: "n"|
          return nil if disposed_probe.call

          result = broker.request(
            kind: "approval",
            title: PayloadSanitizer.redact_text(prompt.to_s),
            details: { "default" => default.to_s },
            timeout: WebDialog::DEFAULT_TIMEOUT
          )
          result[:decision] == "approve"
        rescue ApprovalBroker::TimeoutError, ApprovalBroker::CancelledError
          nil
        end
      end

      def build_subagent_supervisor
        Rubik::Orchestrator::Subagent::Supervisor.new(
          root_context: @runtime_manager.context,
          buffer_manager: @buffer_manager,
          tool_registry: nil,
          provider: @provider,
          router: @llm_router,
          config: @config,
          root_dir: @root_dir,
          event_bus: @event_bus
        )
      end

      def normalize_history_messages(messages)
        messages.filter_map do |msg|
          next unless msg.is_a?(Hash)

          role = (msg[:role] || msg["role"]).to_s
          content = (msg[:content] || msg["content"]).to_s
          next unless ["user", "assistant"].include?(role) && !content.strip.empty?

          { role: role, content: content }
        end
      end

      def validate_id!(value)
        return if Session::ID_PATTERN.match?(value)

        raise ArgumentError, "Invalid session id '#{value}'. Allowed characters: letters, digits, underscores, hyphens."
      end

      def default_snapshot_dir
        SessionBoot.default_snapshot_dir_for(@id)
      end
    end
  end
end
