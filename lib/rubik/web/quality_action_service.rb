# frozen_string_literal: true

require "json"
require "shellwords"
require "tempfile"

module Rubik
  module Web
    # Fixed, allowlisted quality actions for a single session workspace.
    # Browser requests choose an action name and optional relative paths;
    # no browser input is ever interpolated into a command string.
    # All commands run with chdir: session.root_dir (never Dir.pwd).
    class QualityActionService
      ACTIONS = ["test", "lint", "format"].freeze
      MAX_OUTPUT_BYTES = 16 * 1024
      OUTPUT_CHUNK_BYTES = 4000
      TIMEOUTS = { "test" => 60, "lint" => 20, "format" => 20 }.freeze

      # Ordered fixed argv allowlist; the first marker present in root_dir
      # selects the runner. No shell metacharacters or custom commands.
      TEST_RUNNERS = [
        { marker: "Gemfile", argv: ["bundle", "exec", "rake", "test"] },
        { marker: "Rakefile", argv: ["rake", "test"] },
        { marker: "pyproject.toml", argv: ["python3", "-m", "pytest", "-q"] },
        { marker: "package.json", argv: ["npm", "test", "--", "--silent"] },
        { marker: "go.mod", argv: ["go", "test", "./..."] },
        { marker: "Cargo.toml", argv: ["cargo", "test"] },
        { marker: "shard.yml", argv: ["crystal", "spec"] }
      ].freeze

      EXTENSION_ADAPTERS = {
        ".rb" => "ruby", ".py" => "python", ".go" => "go", ".rs" => "rust",
        ".c" => "c", ".h" => "c", ".zig" => "zig", ".cr" => "crystal",
        ".js" => "javascript", ".mjs" => "javascript", ".cjs" => "javascript",
        ".ts" => "typescript", ".vue" => "vue"
      }.freeze

      # Rubocop --stdin prints its report, then this separator, then the
      # corrected source. Only the tail after the separator is buffer content.
      FORMAT_SEPARATOR = "===================="

      def initialize(session)
        @session = session
        @buffer_service = BufferService.new(session)
      end

      def run(action, paths: nil)
        name = action.to_s.downcase
        raise ArgumentError, "Unknown quality action '#{action}'. Allowed: #{ACTIONS.join(', ')}." unless ACTIONS.include?(name)

        @buffer_service.ensure_mutable!
        # Capture target paths and staged contents together under the buffer
        # lock so lint/format operate on a stable snapshot even if a turn
        # starts mutating the buffer while the action subprocess runs.
        targets, staged = @session.with_buffer_lock do
          @buffer_service.ensure_mutable!
          resolved = resolve_targets(paths)
          [resolved, resolved.to_h { |rel_path| [rel_path, staged_content(rel_path)] }]
        end

        publish("quality_action_started", { action: name, paths: targets })
        result = dispatch(name, targets, staged)
        publish_output(name, result[:output])
        payload = result.merge(session_id: @session.id, action: name)
        publish("quality_action_completed", payload.except(:output))
        payload
      end

      private

      def dispatch(name, targets, staged)
        case name
        when "test" then run_test
        when "lint" then run_lint(targets, staged)
        when "format" then run_format(targets, staged)
        end
      end

      def resolve_targets(paths)
        return @buffer_service.sorted_dirty_files.map { |path| @buffer_service.confine_target(path) } if paths.nil?

        raise ArgumentError, "Paths must be an Array of relative file paths." unless paths.is_a?(Array)

        paths.map { |path| @buffer_service.confine_target(path) }.uniq
      end

      def run_test
        # on_test / always: explicit per-session opt-in applies staged edits
        # BEFORE the test run so tests exercise the buffer, not stale disk.
        auto_applied = @buffer_service.auto_apply_if_allowed(:pre_execution, tool: "test")
        runner = select_test_runner
        return { ok: false, exit_code: 127, output: "No allowlisted test runner found for this workspace.", auto_applied: auto_applied } unless runner

        res = Rubik::Platform.popen_capture(*runner[:argv], timeout: TIMEOUTS["test"], chdir: @session.root_dir)
        {
          ok: res[:ok],
          exit_code: res[:exit_code],
          output: sanitize_output(res[:output]),
          auto_applied: auto_applied
        }
      end

      def select_test_runner
        TEST_RUNNERS.find do |candidate|
          File.exist?(File.join(@session.root_dir, candidate[:marker])) &&
            Rubik::Platform.which(candidate[:argv].first)
        end
      end

      # Lint checks syntax on staged content via a temp copy, so no workspace
      # file is written (Virtual Buffer Safety). Adapters that ignore the file
      # path (e.g. cargo check) are skipped rather than run against Dir.pwd.
      def run_lint(targets, staged)
        return { ok: true, exit_code: 0, output: "No staged files to lint.", checked: [] } if targets.empty?

        lines = []
        checked = []
        ok = true
        exit_code = 0
        targets.each do |rel_path|
          adapter = adapter_for(rel_path)
          unless adapter&.verifies_file_path?
            lines << "#{rel_path}: no file-scoped syntax checker configured"
            next
          end
          checked << rel_path
          result = check_syntax_for(rel_path, adapter, staged[rel_path])
          lines << "#{rel_path}: #{result[:output]}"
          unless result[:ok]
            ok = false
            exit_code = result[:exit_code].to_i
          end
        end
        { ok: ok, exit_code: exit_code, output: sanitize_output(lines.join("\n")), checked: checked }
      end

      def adapter_for(rel_path)
        lang = EXTENSION_ADAPTERS[File.extname(rel_path).downcase]
        lang && @session.adapter_registry.get(lang)
      end

      def check_syntax_for(rel_path, adapter, content)
        content = confined_disk_content(rel_path) if content.nil?
        return { ok: false, exit_code: 1, output: "file not found" } if content.nil?

        Tempfile.create(["rubik-lint", File.extname(rel_path)]) do |tmp|
          tmp.binmode
          tmp.write(content)
          tmp.flush
          adapter.check_syntax(tmp.path)
        end
      end

      # Re-confine immediately before touching the filesystem: resolve_targets
      # ran under the buffer lock, but a symlink swapped in after that check
      # (or during dispatch) could otherwise redirect the read outside root_dir.
      # Reading the confined realpath into a temp copy also means the adapter
      # subprocess never receives a workspace path to re-resolve.
      def confined_disk_content(rel_path)
        disk_path = confined_disk_path(rel_path)
        return nil if disk_path.nil?
        # Regular files only: directories and FIFOs would raise EISDIR or
        # block indefinitely on binread.
        return nil unless File.file?(disk_path)

        File.binread(disk_path)
      rescue SystemCallError
        nil
      end

      def confined_disk_path(rel_path)
        @buffer_service.confine_target(rel_path)
        resolved = Rubik::Platform.resolved_path(File.expand_path(rel_path, @session.root_dir), strict: true)
        return nil if resolved.nil?
        return resolved if Rubik::Platform.resolved_path_under?(resolved, @session.root_dir)

        label = PayloadSanitizer.redact_text(rel_path.to_s.gsub(/[[:cntrl:]]/, "?"))[0, 120].to_s
        raise ArgumentError, "Path must stay within workspace root: '#{label}'."
      end

      # Format staged Ruby files in memory through rubocop --stdin and stage
      # the result via Buffer::Manager#write. BaseAdapter#format_code writes
      # directly to disk (rubocop -a), which would violate Virtual Buffer
      # Safety on unapplied files, so it is deliberately not used here.
      def run_format(targets, staged)
        return { ok: true, exit_code: 0, output: "No staged files to format.", formatted: [] } if targets.empty?

        ruby_targets = targets.select { |rel_path| File.extname(rel_path).downcase == ".rb" }
        if ruby_targets.size != targets.size
          return {
            ok: false,
            exit_code: 127,
            output: "In-memory formatting supports Ruby (.rb) files only; apply other files before formatting them.",
            formatted: []
          }
        end

        lines = []
        formatted = []
        ok = true
        exit_code = 0
        ruby_targets.each do |rel_path|
          result = format_ruby_file(rel_path, staged[rel_path])
          lines << "#{rel_path}: #{result[:output]}"
          formatted << rel_path if result[:changed]
          next if result[:ok]

          ok = false
          exit_code = result[:exit_code].to_i
        end
        publish_buffer_updated("format", formatted) unless formatted.empty?
        { ok: ok, exit_code: exit_code, output: sanitize_output(lines.join("\n")), formatted: formatted }
      end

      def format_ruby_file(rel_path, previous)
        return { ok: false, exit_code: 1, output: "file not found", changed: false } if previous.nil?

        # Re-confine before handing the path to rubocop --stdin so a symlink
        # swapped in after snapshot capture cannot redirect its path lookup.
        @buffer_service.confine_target(rel_path)
        argv = ["rubocop", "--force-default-config", "--format", "quiet", "--autocorrect", "--stdin", rel_path]
        res = run_with_stdin(argv, previous)
        report = sanitize_output(res[:output])
        marker = "\n#{FORMAT_SEPARATOR}\n"
        idx = res[:stdout].rindex(marker)
        # Rubocop exits 1 when offenses remain even after autocorrect;
        # exit >= 2 signals a real error (bad config, missing binary).
        return { ok: false, exit_code: res[:exit_code], output: report, changed: false } if res[:exit_code].to_i >= 2 || idx.nil?

        formatted = res[:stdout][(idx + marker.length)..].to_s.dup.force_encoding(Encoding::UTF_8).scrub
        return { ok: true, exit_code: 0, output: report, changed: false } if formatted == previous

        # Optimistic concurrency: never overwrite a buffer edit that landed
        # while the formatter subprocess was running.
        changed = @session.with_buffer_lock do
          @buffer_service.ensure_mutable!
          next false unless @session.buffer_manager.read(rel_path) == previous

          @session.buffer_manager.write(rel_path, formatted)
          true
        end
        output = changed ? report : "#{report}\nSkipped: buffer changed concurrently"
        { ok: true, exit_code: 0, output: output, changed: changed }
      end

      # Reuses Rubik::Platform.popen_capture's timeout, process-tree kill,
      # and dual-pipe drain by feeding stdin from a temporary file.
      def run_with_stdin(argv, stdin_text)
        Tempfile.create(["rubik-format-in", ".rb"]) do |tmp|
          tmp.binmode
          tmp.write(stdin_text)
          tmp.flush
          cmd = "#{Shellwords.join(argv)} < #{Shellwords.escape(tmp.path)}"
          res = Rubik::Platform.popen_capture(cmd, timeout: TIMEOUTS["format"], chdir: @session.root_dir)
          { ok: res[:ok], exit_code: res[:exit_code], stdout: res[:stdout], output: res[:output] }
        end
      end

      def staged_content(rel_path)
        return nil unless @session.buffer_manager.dirty_files.key?(rel_path)

        @session.buffer_manager.read(rel_path)
      end

      def publish_buffer_updated(action, formatted)
        @session.broadcaster.publish(
          event: "buffer_updated",
          data: PayloadSanitizer.sanitize(
            action: action, formatted: formatted
          ).merge(session_id: @session.id)
        )
      end

      def publish(event, data)
        @session.broadcaster.publish(
          event: event,
          data: PayloadSanitizer.sanitize(data).merge(session_id: @session.id)
        )
      end

      def publish_output(action, output)
        text = sanitize_output(output)
        return if text.empty?

        text.scan(/.{1,#{OUTPUT_CHUNK_BYTES}}/m) do |chunk|
          publish("quality_action_output", { action: action, text: chunk })
        end
      end

      def sanitize_output(output)
        text = output.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        text = text.gsub(%r{\e\[[0-9;?]*[ -/]*[@-~]}, "") # ANSI CSI sequences
        text = text.gsub(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, "")
        PayloadSanitizer.redact_text(text)[0, MAX_OUTPUT_BYTES].to_s
      end
    end
  end
end
