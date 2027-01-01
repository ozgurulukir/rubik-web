# frozen_string_literal: true

require "rubik/repl/commands/workspace/approval_commands"

module Rubik
  module Web
    # Headless-safe bang commands backed by rubik's UI-agnostic
    # CommandRegistry / CommandRunner (rubik >= 0.25.0). Handlers use only
    # rubik-web's own services, never a TTY, and never expose secrets.
    class HeadlessCommands
      TTY_ONLY = {
        "quit" => "Exit the REPL shell",
        "exit" => "Exit the REPL shell",
        "paste" => "Multi-line paste mode (finish with lone '.')",
        "replay" => "Replay session file",
        "verbose" => "Toggle verbose mode on/off",
        "verbosity" => "Get or set UI verbosity level (quiet|normal|verbose|debug)",
        "connect" => "Connect to a remote Rubik runtime",
        "goal" => "Run long-running autonomous goal loop",
        "plan" => "Formulate step-by-step plan for a task and ask for confirmation"
      }.freeze

      # Output context for handlers; inherits out/output/puts/print/flush from
      # rubik's sealed synthesized context and adds explicit service readers.
      class Context < Rubik::Runtime::SynthesizedCommandContext
        attr_reader :session, :buffer_service, :model_service, :config, :guard, :agent_caller

        def initialize(output:, session:, buffer_service:, model_service:, agent_caller: false)
          super(output: output)
          @session = session
          @buffer_service = buffer_service
          @model_service = model_service
          @config = session.config
          @guard = session.guard
          @agent_caller = agent_caller
        end
      end

      attr_reader :registry, :runner

      def initialize(session)
        @session = session
        @buffer_service = BufferService.new(session)
        @model_service = ModelService.new(session)
        @registry = Rubik::REPL::CommandRegistry.new
        @runner = Rubik::REPL::CommandRunner.new(registry: @registry, host: self)
        register_commands!
      end

      # CommandRunner host protocol: no terminal, so TTY-only commands resolve
      # to :unsupported before their handler is ever called.
      def interactive?
        false
      end

      def build_context(output)
        Context.new(output: output, session: @session,
                    buffer_service: @buffer_service, model_service: @model_service)
      end

      def run(input)
        @runner.run(input)
      end

      private

      def register_commands!
        @registry.register_command("help", description: "List available commands or show help for a command",
                                           usage: "!help [command]") { |args, ctx| help(args, ctx) }
        @registry.register_command("status", description: "Show session status") { |_args, ctx| status(ctx) }
        @registry.register_command("model", description: "Show or switch the active model/role",
                                            usage: "!model [<name> | role <role>]") { |args, ctx| model(args, ctx) }
        @registry.register_command("diff", description: "Show the unified diff of staged changes") { |_args, ctx| diff(ctx) }
        @registry.register_command("buffers", description: "List staged files and diff stats") { |_args, ctx| buffers(ctx) }
        @registry.register_command("apply", description: "Apply staged changes to disk",
                                            usage: "!apply [--force] [path...]") { |args, ctx| apply(args, ctx) }
        @registry.register_command("clear", description: "Clear conversation history") { |_a, ctx| ctx.puts "Cleared #{@session.clear_conversation!} conversation message(s)." }
        @registry.register_command("history", description: "Show recent conversation messages",
                                              usage: "!history [count]") { |args, ctx| history(args, ctx) }
        @registry.register_command("subagents", description: "Show recent subagent activity") { |_args, ctx| subagents(ctx) }
        @registry.register_command("context", description: "Show workspace context and AST index stats") { |_args, ctx| context(ctx) }
        Rubik::REPL::Commands::Workspace::ApprovalCommands.register_allow_cmd_command(@registry)
        guard_allow_cmd_global_scope!

        TTY_ONLY.each { |name, description| @registry.register_command(name, description: description, interactive: true) { |_a, _c| nil } }
      end

      # Screen global scope flags before the upstream !allow-cmd handler runs.
      # Base.parse_scope is the authoritative scope parser (leading flags plus
      # one trailing flag, normalized via ProviderKey.normalize), so wrapping
      # the registered handler covers every browser dispatch path without
      # inventing a second flag vocabulary or rejecting legitimate prefixes
      # such as "git commit -g".
      def guard_allow_cmd_global_scope!
        meta = @registry.lookup("allow-cmd")
        return unless meta

        upstream_handler = meta[:handler]
        @registry.register_command(
          "allow-cmd", description: meta[:description], usage: meta[:usage],
                       audience: meta[:audience], interactive: meta[:interactive]
        ) do |args, ctx|
          if allow_cmd_global_scope?(args)
            ctx.out.puts global_scope_refusal
            next
          end
          upstream_handler.call(args, ctx)
        end
      end

      def allow_cmd_global_scope?(args)
        scope, = Rubik::REPL::Commands::Base.parse_scope(args)
        return true if scope == :global

        # Also refuse a stray --global token outside the flag positions that
        # Base.parse_scope recognizes (e.g. `!allow-cmd add --global "cmd"`),
        # so browser input never records it as a session/project entry.
        args.any? do |arg|
          normalized = Rubik::ProviderKey.normalize(arg)
          normalized == "--global" || normalized.start_with?("--global=")
        end
      end

      # Browser sessions must not widen the shared global command allowlist
      # (~/.rubik/config.yml), which every session in the process inherits.
      def global_scope_refusal
        "Refusing !allow-cmd --global: browser sessions cannot widen the shared " \
          "global command allowlist (~/.rubik/config.yml) inherited by all sessions. " \
          "Use session scope (default) or --project for an explicit local opt-in."
      end

      def help(args, ctx)
        name = args.first&.downcase
        if name
          meta = @registry.lookup(name)
          return ctx.puts("Unknown command: !#{name}") unless meta

          ctx.puts "!#{name} — #{meta[:description]}"
          ctx.puts "Usage: #{meta[:usage]}" if meta[:usage]
          return ctx.puts("Unavailable in headless mode (requires an interactive TTY).") if meta[:interactive]

          return
        end

        ctx.puts "Available commands (headless):"
        @registry.names.sort.each do |cmd|
          meta = @registry[cmd]
          next if meta[:interactive]

          ctx.puts "  !#{cmd.ljust(12)} #{meta[:description]}"
        end
        ctx.puts "Use !help <command> for details."
      end

      def status(ctx)
        info = @session.status
        ctx.puts "Session: #{info[:id]}"
        ctx.puts "Workspace: #{info[:root_dir]}"
        ctx.puts "Model: #{info[:model] || 'default'} (role: #{info[:role]})"
        ctx.puts "Turn active: #{info[:turn_active]}"
        ctx.puts "History messages: #{info[:history_size]}"
        ctx.puts "Staged files: #{@session.buffer_manager.dirty_files.size}"
      end

      def model(args, ctx)
        info = if args.empty?
                 @model_service.list_models
               elsif args.first == "role"
                 raise ArgumentError, "Usage: !model [<name> | role <role>]" unless args.size == 2

                 @model_service.switch_model(role: args[1])
               else
                 @model_service.switch_model(model: args.join(" "))
               end
        ctx.puts "Active model: #{info[:active_model]} (role: #{info[:active_role]})"
        ctx.puts "Configured models:"
        info[:models].each { |entry| ctx.puts "  #{entry[:role]}: #{entry[:name]}" }
      end

      def diff(ctx)
        snapshot = @buffer_service.snapshot_under_lock
        return ctx.puts("No staged changes.") if snapshot[:diff].to_s.empty?

        stats = snapshot[:stats]
        ctx.puts "Staged changes: #{stats[:files]} file(s), +#{stats[:additions]} -#{stats[:deletions]}"
        ctx.puts snapshot[:diff].to_s
      end

      def buffers(ctx)
        snapshot = @buffer_service.snapshot_under_lock
        files = snapshot[:dirty_files]
        ctx.puts(files.empty? ? "No staged files." : "Staged files (#{files.size}):")
        files.each { |file| ctx.puts "  #{file}" }
        stats = snapshot[:stats]
        ctx.puts "Diff: +#{stats[:additions]} -#{stats[:deletions]}"
      end

      def apply(args, ctx)
        force = args.include?("--force")
        paths = args.reject { |arg| arg == "--force" }
        result = @buffer_service.apply_under_lock(paths: paths.empty? ? nil : paths, force: force)
        applied = Array(result[:applied])
        ctx.puts "Applied #{applied.size} file(s): #{applied.join(', ')}" unless applied.empty?
        if result[:error]
          ctx.puts "Apply failed: #{result[:error]}"
          skipped = Array(result[:skipped]).map { |entry| result_path(entry) }
          failed = Array(result[:failed]).map { |entry| result_path(entry) }
          skipped_or_failed = (skipped + failed).uniq
          ctx.puts "Skipped/Failed: #{skipped_or_failed.join(', ')}" unless skipped_or_failed.empty?
        elsif applied.empty?
          ctx.puts "No staged changes to apply."
        end
        conflicts = Array(result[:conflicts]).map { |entry| result_path(entry) }
        ctx.puts "Conflicts: #{conflicts.join(', ')}" unless conflicts.empty?
      end

      def result_path(entry)
        entry.is_a?(Hash) ? entry[:path].to_s : entry.to_s
      end

      def history(args, ctx)
        messages = @session.conversation_history.last(history_limit(args.first))
        return ctx.puts("No conversation history.") if messages.empty?

        messages.each_with_index do |msg, idx|
          text = PayloadSanitizer.redact_text(msg[:content].to_s).lines.first.to_s.strip[0, 160]
          ctx.puts "#{(idx + 1).to_s.rjust(2)}. [#{msg[:role].ljust(9)}] #{text}"
        end
      end

      def history_limit(arg)
        arg.nil? ? 10 : Integer(arg, 10).clamp(1, 50)
      rescue ArgumentError, TypeError
        10
      end

      def subagents(ctx)
        events = @session.subagent_tracker.snapshot
        live = @session.subagent_tracker.live_snapshot(@session.subagent_supervisor)
        ctx.puts "Live subagents: #{live.size}"
        return ctx.puts("No subagent events.") if events.empty?

        ctx.puts "Recent subagent events (#{events.size}):"
        events.last(10).each do |ev|
          ctx.puts "  #{ev[:id] || '-'} [#{ev[:status]}] #{ev[:event]}: #{PayloadSanitizer.redact_text(ev[:summary].to_s)[0, 120]}"
        end
      end

      def context(ctx)
        summary = @session.context_index.status_summary
        languages = summary[:languages]
        lang_text = languages.respond_to?(:keys) ? languages.keys.join(", ") : Array(languages).join(", ")
        ctx.puts "Indexed files: #{summary[:file_count]}"
        ctx.puts "Languages: #{lang_text}"
        ctx.puts "AST symbols: #{@session.ast_graph.symbol_count}"
      end
    end
  end
end
