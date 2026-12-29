# frozen_string_literal: true

module Rubik
  module Web
    # Non-blocking, session-scoped workspace index + AST warm-up.
    # Runs on a dedicated thread (unless the config/test knob asks for sync),
    # observes cooperative cancellation on session disposal, and never reads
    # or writes ambient Rubik globals.
    class WorkspaceWarmup
      JOIN_TIMEOUT = 2.0

      attr_reader :thread

      def initialize(runtime_manager:, context_index:, ast_graph:, cache_store:, buffer_manager:, root_dir:, config:, ctx:)
        @runtime_manager = runtime_manager
        @context_index = context_index
        @ast_graph = ast_graph
        @cache_store = cache_store
        @additional_roots = Array(buffer_manager&.additional_roots).compact
        @root_dir = File.expand_path(root_dir)
        @config = config
        @ctx = ctx
        @stop_token = { requested: false }
        @mutex = Mutex.new
        @thread = nil
      end

      def start
        return nil if skip_huge_root?
        return run if Rubik::Platform.async_knob(@config, "ast.async_warm") == false

        @ctx.on_dispose { stop }
        @mutex.synchronize do
          if @ctx.respond_to?(:disposed?) && @ctx.disposed?
            @stop_token[:requested] = true
            nil
          else
            @thread = Thread.new { run }
            @thread.name = "rubik-web-ast-warmup" if @thread.respond_to?(:name=)
          end
        end
      end

      def stop
        thread = @mutex.synchronize do
          @stop_token[:requested] = true
          @thread
        end
        return if thread.nil? || thread == Thread.current

        thread.join(JOIN_TIMEOUT)
        return unless thread.alive?
        return unless defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)

        Rubik::Log.warn(
          :web,
          "[WorkspaceWarmup] warmup thread #{thread_label(thread)} did not stop within #{JOIN_TIMEOUT}s dispose timeout"
        )
      end

      private

      # Identifies a leaked warmup thread in the timeout warn without
      # interpolating a raw Thread object (unstable inspect output).
      def thread_label(thread)
        name = thread.respond_to?(:name) ? thread.name : nil
        return name unless name.to_s.empty?

        thread.inspect
      end

      def stopped?
        @mutex.synchronize { @stop_token[:requested] }
      end

      def run
        return nil if stopped?

        Rubik::Runtime::IndexService.sync_roots(
          @runtime_manager, @context_index,
          additional_roots: @additional_roots,
          ast_graph: @ast_graph, cache_store: @cache_store
        )
        return nil if stopped?

        Rubik::Runtime::ASTService.purge_stale_entries!(@ast_graph, @context_index, @root_dir)
        nil
      rescue StandardError, SystemStackError => e
        if defined?(Rubik::Log) && Rubik::Log.respond_to?(:warn)
          Rubik::Log.warn(:web, "[WorkspaceWarmup] AST warm-up failed: #{e.class}: #{PayloadSanitizer.redact_error_message(e)}")
        end
        nil
      end

      def skip_huge_root?
        assessment = Rubik::Context::RootHeuristics.assess(
          @root_dir, home_dir: @config.respond_to?(:home_dir) ? @config.home_dir : nil
        )
        return false unless assessment.strong

        !Rubik::Config.get(@config, "context.boot_scan_on_huge_root", false)
      end
    end
  end
end
