# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

class TestBangCommands < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace = Dir.mktmpdir("rubik-web-bang-ws")
    @snapshot_dir = Dir.mktmpdir("rubik-web-bang-snap")
    @home_dir = Dir.mktmpdir("rubik-web-bang-home")
    @file_path = File.join(@workspace, "hello.txt")
    File.write(@file_path, "original\n")

    @provider = ScriptedProvider.new(["LLM should not run for bang commands", "Normal LLM reply"])
    @config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    @config.set("models.default", { "provider" => "scripted", "name" => "model-one" })
    @config.set("models.fast", { "provider" => "scripted", "name" => "model-two" })
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace, snapshot_dir: @snapshot_dir, config: @config)
    @session = @session_manager.create(
      id: "bang_session", root_dir: @workspace, snapshot_dir: @snapshot_dir, provider: @provider
    )
    @app_class = Rubik::Web::App.build(session_manager: @session_manager).freeze
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace)
    FileUtils.rm_rf(@snapshot_dir)
    FileUtils.rm_rf(@home_dir)
  end

  def app
    @app_class
  end

  def test_command_runner_exposes_headless_statuses
    commands = @session.headless_commands

    assert_instance_of Rubik::REPL::CommandRegistry, commands.registry
    assert_instance_of Rubik::REPL::CommandRunner, commands.runner
    refute commands.runner.host.interactive?
    assert_equal :ok, commands.run("!help")[:status]
    assert_equal :unsupported, commands.run("!quit")[:status]
    assert_equal :unknown, commands.run("!doesnotexist")[:status]
    assert_equal :not_command, commands.run("plain prompt")[:status]
    assert_empty @provider.calls
  end

  def test_help_lists_headless_commands_over_sse
    events = run_turn_with_events("!help")
    output = completed_output(events)

    assert_equal "turn_started", events.first[:event]
    ["help", "status", "model", "diff", "buffers", "apply", "clear", "history", "subagents", "context", "allow-cmd"].each do |name|
      assert_includes output, "!#{name}"
    end
    refute_includes output, "  !quit"
    assert_empty @provider.calls
  end

  def test_help_for_single_command_shows_usage
    output = completed_output(run_turn_with_events("!help apply"))

    assert_includes output, "!apply"
    assert_includes output, "Usage: !apply [--force] [path...]"
    assert_empty @provider.calls
  end

  def test_status_and_model_commands_report_safe_session_state
    status_output = completed_output(run_turn_with_events("!status"))
    assert_includes status_output, "Session: bang_session"
    assert_includes status_output, "Workspace: #{@workspace}"
    assert_includes status_output, "Turn active: true"

    model_output = completed_output(run_turn_with_events("!model"))
    assert_includes model_output, "Active model:"
    assert_includes model_output, "Configured models:"
    refute_includes model_output, "api_key"
    assert_empty @provider.calls
  end

  def test_model_command_switches_active_model
    @session.set_model!(model: "model-one")
    output = completed_output(run_turn_with_events("!model model-two"))

    assert_equal "model-two", @session.active_model
    assert_includes output, "Active model: model-two"
    assert_empty @provider.calls
  end

  def test_model_role_requires_exactly_one_role_argument
    @session.set_model!(model: "model-one", role: "default")

    missing_output = completed_output(run_turn_with_events("!model role"))
    assert_includes missing_output, "Command !model failed: Usage: !model [<name> | role <role>]"
    assert_equal "model-one", @session.active_model

    extra_output = completed_output(run_turn_with_events("!model role fast extra"))
    assert_includes extra_output, "Command !model failed: Usage: !model [<name> | role <role>]"
    assert_equal "default", @session.active_role

    valid_output = completed_output(run_turn_with_events("!model role fast"))
    assert_equal "fast", @session.active_role
    assert_includes valid_output, "(role: fast)"
    assert_empty @provider.calls
  end

  def test_diff_and_buffers_show_staged_changes_without_touching_disk
    @session.buffer_manager.write("hello.txt", "updated\n")

    diff_output = completed_output(run_turn_with_events("!diff"))
    assert_includes diff_output, "-original"
    assert_includes diff_output, "+updated"
    assert_includes diff_output, "1 file(s), +1 -1"

    buffers_output = completed_output(run_turn_with_events("!buffers"))
    assert_includes buffers_output, "Staged files (1):"
    assert_includes buffers_output, "hello.txt"
    assert_equal "original\n", File.read(@file_path)
    assert_empty @provider.calls
  end

  def test_apply_flushes_staged_changes_and_broadcasts_buffer_updated
    @session.buffer_manager.write("hello.txt", "updated\n")
    queue = @session.broadcaster.subscribe

    events = run_turn_with_events("!apply")
    output = completed_output(events)
    buffer_events = drain_queue(queue).select { |ev| ev[:event] == "buffer_updated" }

    assert_equal "updated\n", File.read(@file_path)
    assert_includes output, "Applied 1 file(s): hello.txt"
    assert_equal 1, buffer_events.size
    assert_equal "buffer_updated", buffer_events.first[:event]
    assert_equal "apply", buffer_events.first[:data][:action]
    assert_equal ["hello.txt"], buffer_events.first[:data][:applied]
    assert_equal "bang_session", buffer_events.first[:data][:session_id]
    assert_empty @provider.calls
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_apply_reports_conflicts_and_force_overrides_them
    @session.buffer_manager.write("hello.txt", "staged edit\n")
    File.write(@file_path, "external edit\n")

    conflict_output = completed_output(run_turn_with_events("!apply hello.txt"))
    assert_includes conflict_output, "Conflicts: hello.txt"
    assert_equal "external edit\n", File.read(@file_path)

    forced_output = completed_output(run_turn_with_events("!apply --force hello.txt"))
    assert_includes forced_output, "Applied 1 file(s): hello.txt"
    assert_equal "staged edit\n", File.read(@file_path)
    assert_empty @provider.calls
  end

  def test_apply_with_invalid_path_reports_error_without_crashing_turn
    output = completed_output(run_turn_with_events("!apply ../../etc/passwd"))

    assert_includes output, "Command !apply failed:"
    assert_includes output, "Invalid path"
    assert_empty @provider.calls
  end

  def test_apply_reports_partial_progress_when_a_write_fails
    nested = File.join(@workspace, "nested")
    FileUtils.mkdir_p(nested)
    File.write(File.join(@workspace, "a.txt"), "a\n")
    File.write(File.join(nested, "b.txt"), "b\n")
    @session.buffer_manager.write("a.txt", "a-updated\n")
    @session.buffer_manager.write("nested/b.txt", "b-updated\n")
    File.chmod(0o555, nested)

    output = completed_output(run_turn_with_events("!apply"))

    assert_includes output, "Applied 1 file(s): a.txt"
    assert_includes output, "Apply failed:"
    assert_includes output, "Skipped/Failed: nested/b.txt"
    assert_equal "a-updated\n", File.read(File.join(@workspace, "a.txt"))
    assert_empty @provider.calls
  ensure
    File.chmod(0o755, nested) if nested && File.directory?(nested)
  end

  def test_command_failure_preserves_multiline_error_detail
    @session.headless_commands.registry.register_command("multiline_fail", description: "Raise detailed error") do |_args, _ctx|
      raise "First line of failure\nSecond line with remediation"
    end

    output = completed_output(run_turn_with_events("!multiline_fail"))

    assert_includes output, "Command !multiline_fail failed:"
    assert_includes output, "First line of failure"
    assert_includes output, "Second line with remediation"
    assert_empty @provider.calls
  end

  def test_command_failure_scrubs_absolute_paths_but_preserves_multiline_detail
    @session.headless_commands.registry.register_command("leaky_fail", description: "Raise path error") do |_args, _ctx|
      raise "First line at #{@file_path}\nSecond line with remediation"
    end

    output = completed_output(run_turn_with_events("!leaky_fail"))

    assert_includes output, "Command !leaky_fail failed: First line at [path]"
    assert_includes output, "Second line with remediation"
    refute_includes output, @workspace
    refute_match(%r{/tmp/}, output)
    assert_empty @provider.calls
  end

  def test_clear_removes_prior_conversation_messages
    run_turn_with_events("A normal prompt")
    assert_equal 2, @session.conversation_history.size

    output = completed_output(run_turn_with_events("!clear"))
    assert_match(/Cleared \d+ conversation message/, output)
    assert_empty @session.conversation_history
    assert_equal 1, @provider.calls.size
  end

  def test_clear_leaves_history_empty_for_next_llm_turn
    run_turn_with_events("A normal prompt")
    completed_output(run_turn_with_events("!clear"))
    assert_empty @session.conversation_history

    run_turn_with_events("Next normal prompt")
    history = @session.conversation_history
    roles = history.map { |m| m[:role] }
    assert_equal ["user", "assistant"], roles
    assert_equal "Next normal prompt", history.first[:content]
  end

  def test_failed_clear_does_not_wipe_conversation_history
    run_turn_with_events("A normal prompt")
    assert_equal 2, @session.conversation_history.size

    @session.headless_commands.registry.register_command("clear", description: "Failing clear") do |_args, _ctx|
      raise "clear rejected"
    end

    output = completed_output(run_turn_with_events("!clear"))
    assert_includes output, "Command !clear failed: clear rejected"
    assert_equal 4, @session.conversation_history.size
  end

  def test_multiline_bang_block_dispatches_each_line
    output = completed_output(run_turn_with_events("!status\n!buffers\n!help status"))

    assert_includes output, "Session: bang_session"
    assert_includes output, "No staged files."
    assert_includes output, "!status — Show session status"
    assert_empty @provider.calls
  end

  def test_multiline_bang_block_stops_on_cooperative_cancellation
    executed = []
    observed_token = nil
    @session.headless_commands.registry.register_command("cancel_probe", description: "Cancel mid-block") do |_args, _ctx|
      executed << "cancel_probe"
      observed_token = Rubik::Coeffects.get(@session.context, Rubik::Coeffects::TASK_CANCELLATION)
      @session.cancel_turn
      "first"
    end
    @session.headless_commands.registry.register_command("after_cancel", description: "Should not run") do |_args, _ctx|
      executed << "after_cancel"
      "second"
    end

    events = run_turn_with_events("!cancel_probe\n!after_cancel")

    assert_equal ["cancel_probe"], executed
    assert_instance_of Rubik::Orchestrator::TaskCancellation, observed_token
    assert observed_token.cancelled?
    assert events.any? { |ev| ev[:event] == "turn_cancelled" }, "Expected turn_cancelled in #{events.map { |e| e[:event] }.inspect}"
    assert_empty @provider.calls
  end

  def test_mixed_bang_block_is_refused
    output = completed_output(run_turn_with_events("!status\nplain prose follows"))

    assert_includes output, "Refusing input"
    assert_includes output, "non-command lines"
    assert_empty @provider.calls
  end

  def test_tty_only_commands_return_unsupported_message
    ["quit", "exit", "paste", "replay", "verbose", "verbosity", "connect", "goal", "plan"].each do |name|
      output = completed_output(run_turn_with_events("!#{name}"))
      assert_includes output, "requires an interactive TTY", "expected :unsupported message for !#{name}"
    end
    refute @session.disposed?
    assert_empty @provider.calls
  end

  def test_unknown_command_returns_clear_message
    output = completed_output(run_turn_with_events("!unknown_command"))

    assert_includes output, "Unknown command: !unknown_command"
    assert_empty @provider.calls
  end

  def test_history_subagents_and_context_commands_render_safely
    secret = "sk-ant-api03-#{'B' * 30}"
    run_turn_with_events("Remember --api-key=#{secret}")
    history_output = completed_output(run_turn_with_events("!history"))
    assert_includes history_output, "[user"
    refute_includes history_output, secret

    subagents_output = completed_output(run_turn_with_events("!subagents"))
    assert_includes subagents_output, "Live subagents: 0"
    assert_includes subagents_output, "No subagent events."

    context_output = completed_output(run_turn_with_events("!context"))
    assert_includes context_output, "Indexed files:"
    assert_includes context_output, "AST symbols:"
    assert_equal 1, @provider.calls.size
  end

  def test_http_turn_and_sse_stream_render_bang_output_as_assistant_message
    env = Rack::MockRequest.env_for("/sessions/bang_session/events", "HTTP_HOST" => "127.0.0.1")
    _status, headers, body = app.call(env)
    assert_equal "text/event-stream; charset=utf-8", headers["content-type"]

    frames = []
    stream_thread = Thread.new do
      body.each do |chunk|
        frames << chunk
        @session.broadcaster.close if chunk.include?("event: turn_completed")
      end
    end

    wait_until(timeout: 2.0, message: "Timed out waiting for SSE subscriber") do
      @session.broadcaster.subscriber_count == 1
    end

    token = fetch_csrf_token
    post "/sessions/bang_session/turns",
         JSON.generate(prompt: "!status"),
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => token }
    assert_equal 202, last_response.status

    wait_until(timeout: 5.0, message: "Timed out waiting for turn_completed") do
      frames.join.include?("event: turn_completed")
    end
    stream_thread.join(2)

    joined = frames.join
    assert_includes joined, "event: turn_started"
    assert_includes joined, "Session: bang_session"
    assert_includes joined, "event: turn_completed"
    assert_empty @provider.calls
  ensure
    @session.broadcaster.close
    join_or_kill(stream_thread)
  end

  def test_allow_cmd_lists_adds_and_removes_session_command_prefixes
    empty_output = completed_output(run_turn_with_events("!allow-cmd list"))
    assert_includes empty_output, "Allowed Command Prefixes"

    add_output = completed_output(run_turn_with_events('!allow-cmd add "node server/server.js"', timeout: 30.0))
    assert_includes add_output, "Added command prefix: node server/server.js"
    assert_includes Array(Rubik::Config.get(@session.config, "security.command_allowlist", [])), "node server/server.js"
    assert_includes @session.guard.command_allowlist, ["node", "server/server.js"]

    list_output = completed_output(run_turn_with_events("!allow-cmd list"))
    assert_includes list_output, "node server/server.js"

    remove_output = completed_output(run_turn_with_events('!allow-cmd remove "node server/server.js"'))
    assert_includes remove_output, "Removed command prefix: node server/server.js"
    refute_includes Array(Rubik::Config.get(@session.config, "security.command_allowlist", [])), "node server/server.js"
    refute_includes @session.guard.command_allowlist, ["node", "server/server.js"]
    assert_empty @provider.calls
  end

  def test_allow_cmd_rejects_global_scope_over_browser_dispatch
    global_cfg = File.join(@home_dir, ".rubik", "config.yml")
    refute File.exist?(global_cfg)

    [
      '!allow-cmd add "echo rubik-global" --global',
      '!allow-cmd add --global "echo rubik-global"',
      '!allow-cmd add "echo rubik-global" -g',
      '!allow-cmd --global add "echo rubik-global"',
      '!allow-cmd add "echo rubik-global" --global=true',
      '!allow-cmd remove "echo rubik-global" --global',
      "!allow-cmd add \"echo rubik-global\" --global\u00A0",
      "!allow-cmd add \"echo rubik-global\" --global\n!allow-cmd list"
    ].each do |input|
      output = completed_output(run_turn_with_events(input, timeout: 30.0))
      assert_includes output, "Refusing !allow-cmd --global", "Expected refusal for #{input.inspect}"
      refute File.exist?(global_cfg), "Global config written for #{input.inspect}"
      assert_empty Array(Rubik::Config.get(@session.config, "security.command_allowlist", []))
    end

    token = fetch_csrf_token
    post "/sessions/bang_session/turns",
         JSON.generate(prompt: '!allow-cmd add "echo rubik-http-global" --global'),
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => token }
    assert_equal 202, last_response.status
    wait_until(timeout: 5.0, message: "Timed out waiting for HTTP bang turn") do
      @session.conversation_history.last.to_h[:content].to_s.include?("Refusing !allow-cmd --global")
    end
    refute File.exist?(global_cfg)

    # A second session with its own Config sharing the same home inherits no widened approvals.
    other_config = Rubik::Config.new(root_dir: @workspace, home_dir: @home_dir)
    other = @session_manager.create(id: "bang_session_other", root_dir: @workspace,
                                    snapshot_dir: @snapshot_dir, config: other_config, provider: @provider)
    assert_empty Array(Rubik::Config.get(other.config, "security.command_allowlist", []))

    # Session scope and --project opt-in remain functional.
    local_output = completed_output(run_turn_with_events('!allow-cmd add "echo rubik-local"', timeout: 30.0))
    assert_includes local_output, "Added command prefix: echo rubik-local"
    assert_includes Array(Rubik::Config.get(@session.config, "security.command_allowlist", [])), "echo rubik-local"
    refute File.exist?(global_cfg)
    assert_empty Array(Rubik::Config.get(other.config, "security.command_allowlist", []))
    assert_empty @provider.calls
  end

  def test_allow_cmd_rejects_broad_single_token_dangerous_commands
    output = completed_output(run_turn_with_events('!allow-cmd add "node"', timeout: 30.0))

    assert_includes output, "Blocked: 'node' is a broad, single-token dangerous command"
    refute_includes Array(Rubik::Config.get(@session.config, "security.command_allowlist", [])), "node"
    assert_empty @provider.calls
  end

  private

  def run_turn_with_events(prompt, timeout: 5.0)
    queue = @session.broadcaster.subscribe
    worker = @session.start_turn(prompt)
    join_or_kill(worker, timeout: timeout)
    drain_queue(queue)
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def drain_queue(queue)
    events = []
    loop do
      event = queue.pop(true)
      break if event == Rubik::Web::Broadcaster::CLOSE_SENTINEL

      events << event
    rescue ThreadError
      break
    end
    events
  end

  def completed_output(events)
    completed = events.find { |ev| ev[:event] == "turn_completed" }
    refute_nil completed, "Expected a turn_completed event in #{events.map { |e| e[:event] }.inspect}"
    completed[:data][:output].to_s
  end
end
