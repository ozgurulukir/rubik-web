# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"
require "fileutils"

# End-to-end built-in tool security approvals (rubik #1255): a config-backed
# Guard routes an unclassified command in `ask` mode through UI_APPROVAL ->
# ApprovalBroker -> SSE approval_requested card -> browser approval decision.
class TestSecurityApproval < Minitest::Test
  include Rack::Test::Methods

  COMMAND = "expr 1 + 1"
  SESSION_ID = "sess_sec_approval"

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-security-approval-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @config = Rubik::Config.new(root_dir: @tmpdir)
    @config.set("security.approval_mode", "ask")
    @config.set("security.audit_log_path", nil)
    @config.set("subagents.maestro_gate", false)
    @provider = ScriptedProvider.new([run_command_call, "Done"])
    @session_manager = build_session_manager(@provider)
    @session = @session_manager.create(id: SESSION_ID)
    @rack_app = build_rack_app
  end

  def build_session_manager(provider)
    Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: provider,
      config: @config,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
  end

  def build_rack_app
    Rubik::Web::App.build(
      session_manager: @session_manager,
      sse_keepalive_interval: 0.1
    ).freeze.app
  end

  def teardown
    @session.broadcaster.close
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @rack_app
  end

  def test_session_wires_config_backed_guard_to_shell_without_double_wiring
    guard = Rubik::Coeffects.get(@session.runtime_manager.context, Rubik::Coeffects::GUARD)

    assert_same @session.guard, guard
    assert_same @session.shell, guard.shell
    assert_equal "ask", guard.approval_mode
    assert_same guard, Rubik::Coeffects.get(@session.context, Rubik::Coeffects::GUARD)

    @session.dispose!
    assert_nil guard.shell
  end

  def test_ask_mode_unclassified_command_prompts_via_sse_and_browser_card_admits
    token = fetch_csrf_token
    frames = start_sse_stream

    post "/sessions/#{SESSION_ID}/turns",
         JSON.generate(prompt: "run #{COMMAND}"),
         json_headers(token)
    assert_equal 202, last_response.status

    pending = wait_for_pending
    assert_equal "approval", pending[:kind]
    assert_includes pending[:title], "Allow unclassified command execution"
    assert_includes pending[:title], COMMAND
    assert_equal({ "default" => "n" }, pending[:details])

    get "/sessions/#{SESSION_ID}/approvals", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    approval_ids = JSON.parse(last_response.body)["approvals"].map { |a| a["id"] }
    assert_equal [pending[:id]], approval_ids

    post "/sessions/#{SESSION_ID}/approvals/#{pending[:id]}",
         JSON.generate(decision: "approve"),
         json_headers(token)
    assert_equal 200, last_response.status
    assert_equal "approve", JSON.parse(last_response.body)["approval"]["decision"]

    wait_until(timeout: 5.0, message: "Timed out waiting for turn_completed SSE frame") do
      sse_text(frames).include?("event: turn_completed")
    end

    events = parse_sse_events(frames)
    requested = events.find { |ev| ev[:event] == "approval_requested" }
    refute_nil requested
    assert_equal "approval", requested[:data]["kind"]
    assert_equal pending[:id], requested[:data]["id"]
    assert_includes requested[:data]["title"], COMMAND
    assert_equal({ "default" => "n" }, requested[:data]["details"])

    resolved = events.find { |ev| ev[:event] == "approval_resolved" }
    refute_nil resolved
    assert_equal pending[:id], resolved[:data]["id"]
    assert_equal "approve", resolved[:data]["decision"]

    result = events.find { |ev| ev[:event] == "tool_result" && ev[:data]["tool"] == "run_command" }
    refute_nil result
    assert_equal "ok", result[:data]["status"]
    assert_includes result[:data]["output"].to_s, "2"
  ensure
    @session.approval_broker.cancel_all!
    @session.broadcaster.close
    join_or_kill(@sse_thread)
  end

  def test_ask_mode_unclassified_command_denies_from_browser_card
    token = fetch_csrf_token
    frames = start_sse_stream

    post "/sessions/#{SESSION_ID}/turns",
         JSON.generate(prompt: "run #{COMMAND}"),
         json_headers(token)
    assert_equal 202, last_response.status

    pending = wait_for_pending
    post "/sessions/#{SESSION_ID}/approvals/#{pending[:id]}",
         JSON.generate(decision: "deny"),
         json_headers(token)
    assert_equal 200, last_response.status
    assert_equal "deny", JSON.parse(last_response.body)["approval"]["decision"]

    wait_until(timeout: 5.0, message: "Timed out waiting for turn_completed SSE frame") do
      sse_text(frames).include?("event: turn_completed")
    end

    events = parse_sse_events(frames)
    resolved = events.find { |ev| ev[:event] == "approval_resolved" }
    refute_nil resolved
    assert_equal "deny", resolved[:data]["decision"]

    result = events.find { |ev| ev[:event] == "tool_result" && ev[:data]["tool"] == "run_command" }
    refute_nil result
    assert_equal "error", result[:data]["status"]
    assert_includes result[:data]["output"].to_s, "Security blocked"
  ensure
    @session.approval_broker.cancel_all!
    @session.broadcaster.close
    join_or_kill(@sse_thread)
  end

  def test_secret_shaped_token_in_unclassified_command_is_never_published
    secret = "sk-ant-api03-#{'A' * 30}"
    command = "expr 1 + 1 --api-key=#{secret}"
    @session_manager.dispose_all!
    @provider = ScriptedProvider.new([run_command_call(command), "Done"])
    @session_manager = build_session_manager(@provider)
    @session = @session_manager.create(id: SESSION_ID)
    @rack_app = build_rack_app

    token = fetch_csrf_token
    frames = start_sse_stream

    post "/sessions/#{SESSION_ID}/turns",
         JSON.generate(prompt: "run #{command}"),
         json_headers(token)
    assert_equal 202, last_response.status

    pending = wait_for_pending
    assert_includes pending[:title], "Allow unclassified command execution"
    refute_includes pending[:title], secret

    get "/sessions/#{SESSION_ID}/approvals", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, secret

    wait_until(timeout: 5.0, message: "Timed out waiting for approval_requested SSE frame") do
      sse_text(frames).include?("event: approval_requested")
    end
    requested = parse_sse_events(frames).find { |ev| ev[:event] == "approval_requested" }
    refute_nil requested
    assert_equal pending[:id], requested[:data]["id"]
    refute_includes requested[:data]["title"], secret
    refute_includes sse_text(frames), secret

    post "/sessions/#{SESSION_ID}/approvals/#{pending[:id]}",
         JSON.generate(decision: "deny"),
         json_headers(token)
    assert_equal 200, last_response.status
  ensure
    @session.approval_broker.cancel_all!
    @session.broadcaster.close
    join_or_kill(@sse_thread)
  end

  private

  def run_command_call(command = COMMAND)
    [
      Rubik::LLM::Chunk.new(
        tool_use_delta: {
          "index" => 0,
          "id" => "call_sec_1",
          "tool" => "run_command",
          "args" => { "command" => command }
        },
        done: true
      )
    ]
  end

  def json_headers(token)
    {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => token
    }
  end

  # Allow headroom for first-time tree-sitter grammar download on cold caches.
  def wait_for_pending(timeout: 15.0)
    wait_until(timeout: timeout, message: "Timed out waiting for approval_requested") do
      @session.approval_broker.pending.first
    end
  end

  def start_sse_stream
    env = Rack::MockRequest.env_for(
      "/sessions/#{SESSION_ID}/events",
      "HTTP_HOST" => "127.0.0.1"
    )
    status, headers, body = @rack_app.call(env)
    assert_equal 200, status
    assert_equal "text/event-stream; charset=utf-8", headers["content-type"]

    frames = []
    @frames_mutex = Mutex.new
    @sse_thread = Thread.new do
      body.each { |chunk| @frames_mutex.synchronize { frames << chunk } }
    end
    wait_until(timeout: 2.0, message: "Timed out waiting for SSE subscriber") do
      @session.broadcaster.subscriber_count == 1
    end
    frames
  end

  def sse_text(frames)
    @frames_mutex.synchronize { frames.join }
  end

  def parse_sse_events(frames)
    sse_text(frames).scan(/event: (\w+)\ndata: (.+)\n\n/).map do |name, json|
      { event: name, data: JSON.parse(json) }
    end
  end
end
