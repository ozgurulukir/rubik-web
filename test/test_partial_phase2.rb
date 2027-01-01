# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"

class TestPartialPhase2 < Minitest::Test
  include Rack::Test::Methods

  HOST_ENV = { "HTTP_HOST" => "127.0.0.1" }.freeze

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-p2-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-p2-home-")
    @sessions_dir = Dir.mktmpdir("rubik-web-p2-sessions-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-p2-snap-")
    @config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      config: @config,
      sessions_dir: @sessions_dir,
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.default_session
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager, sessions_dir: @sessions_dir).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    [@workspace_dir, @home_dir, @sessions_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def app
    @rack_app
  end

  def test_history_partial_lists_filters_escapes_and_announces_results
    @session.load_history!([{ role: "user", content: "<script>alert(1)</script> alpha task" }])
    other = @session_manager.create(id: "sess_other_p2")
    other.load_history!([{ role: "user", content: "beta report" }])

    get "/sessions/#{@session.id}/partials/history", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    refute_includes last_response.body, "<script>"
    assert_includes last_response.body, "&lt;script&gt;alert(1)&lt;/script&gt; alpha task"
    assert_includes last_response.body, "beta report"
    assert_includes last_response.body, 'id="history-results-live" class="sr-only" aria-live="polite" hx-swap-oob="innerHTML"><span>2 conversations in history</span></span>'
    assert_includes last_response.body, "active-dot"
    assert_includes last_response.body, "history-resume"

    get "/sessions/#{@session.id}/partials/history?q=beta", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, "beta report"
    refute_includes last_response.body, "alpha task"
    assert_includes last_response.body, "1 conversation matches your search"

    get "/sessions/#{@session.id}/partials/history?q=nomatch", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, "No matching conversations"
  end

  def test_history_new_resume_and_delete_actions_enforce_csrf_and_preserve_list_on_error
    post "/sessions/#{@session.id}/partials/sessions/new", {}, HOST_ENV
    assert_equal 403, last_response.status
    delete "/sessions/#{@session.id}/partials/history/sess_nope", {}, HOST_ENV
    assert_equal 403, last_response.status
    post "/sessions/#{@session.id}/partials/history/sess_nope/resume", {}, HOST_ENV
    assert_equal 403, last_response.status

    headers = csrf_headers
    @session.load_history!([{ role: "user", content: "keep me" }])
    other = @session_manager.create(id: "sess_del_p2")
    other.load_history!([{ role: "user", content: "delete me" }])

    delete "/sessions/#{@session.id}/partials/history/missing_id", {}, headers
    assert_equal 404, last_response.status
    assert_includes last_response.body, "keep me"
    assert_equal "error", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "kind")

    delete "/sessions/#{@session.id}/partials/history/#{other.id}", {}, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "keep me"
    refute_includes last_response.body, "delete me"
    assert_equal "Conversation deleted", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "message")

    post "/sessions/#{@session.id}/partials/sessions/new", {}, headers
    assert_equal 200, last_response.status
    created = @session_manager.default_session
    refute_equal @session.id, created.id
    assert_equal "/sessions/#{created.id}", last_response.headers["hx-redirect"]
  end

  def test_history_resume_and_delete_active_redirect_cleanly
    write_persisted_transcript("sess_hist_p2", "Saved <b>prompt</b>")
    headers = csrf_headers

    post "/sessions/#{@session.id}/partials/history/sess_hist_p2/resume", {}, headers
    assert_equal 200, last_response.status
    redirect = last_response.headers["hx-redirect"]
    assert_match %r{\A/sessions/[a-zA-Z0-9_-]+\z}, redirect
    refute_equal "/sessions/sess_hist_p2", redirect

    active = @session_manager.default_session
    assert_equal redirect, "/sessions/#{active.id}"
    delete "/sessions/#{active.id}/partials/history/#{active.id}", {}, headers
    assert_equal 200, last_response.status
    assert_equal "/", last_response.headers["hx-redirect"]
  end

  def test_subagents_partial_renders_empty_and_escaped_redacted_detail_with_oob
    get "/sessions/#{@session.id}/partials/subagents", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, "No subagents yet"

    secret = "sk-ant-api03-#{'s' * 30}"
    @session.subagent_tracker.record(
      "unit_state_changed",
      {
        id: "agent_1",
        role: "<script>bad()</script> Reviewer",
        from_state: "queued",
        to_state: "running",
        reason: "Checking <b>diff</b> OPENAI_API_KEY=#{secret}"
      }
    )

    get "/sessions/#{@session.id}/partials/subagents?selected=agent_1", {}, HOST_ENV
    assert_equal 200, last_response.status
    body = last_response.body
    refute_includes body, "<script>"
    refute_includes body, secret
    assert_includes body, "&lt;script&gt;bad()&lt;/script&gt; Reviewer"
    assert_includes body, "&lt;b&gt;diff&lt;/b&gt;"
    assert_includes body, "***MASKED***"
    assert_includes body, 'id="subagent-tabs"'
    assert_includes body, 'id="subagents-live-summary"'
    assert_includes body, 'hx-swap-oob="true"'
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal({ "running" => 1, "total" => 1 }, triggers["rubik:subagents-updated"])
  end

  def test_approvals_partial_renders_escapes_and_resolves_approval_and_ask_user
    secret = "sk-live-secret-9999999999"
    thread = Thread.new do
      @session.approval_broker.request(
        kind: "approval",
        title: "Allow <b>cmd</b> #{secret}?",
        details: { command: "rm -rf <tmp>" },
        timeout: 5
      )
    end
    wait_until { @session.approval_broker.pending.any? }
    entry = @session.approval_broker.pending.first

    get "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", {}, HOST_ENV
    assert_equal 200, last_response.status
    refute_includes last_response.body, "<b>cmd</b>"
    refute_includes last_response.body, secret
    assert_includes last_response.body, "&lt;b&gt;cmd&lt;/b&gt;"
    assert_includes last_response.body, "***MASKED***"
    assert_includes last_response.body, "Approve"

    post "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", { "decision" => "approve" }, HOST_ENV
    assert_equal 403, last_response.status

    headers = csrf_headers
    post "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", { "decision" => "approve" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "approval-resolved"
    assert_equal "approve", thread.value[:decision]

    post "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", { "decision" => "deny" }, headers
    assert_equal 409, last_response.status
    assert_includes last_response.body, "approval-resolved"
  end

  def test_approvals_partial_handles_ask_user_multi_select_and_blank_error
    thread = Thread.new do
      @session.approval_broker.request(
        kind: "ask_user",
        title: "Pick targets",
        options: ["one", "two"],
        details: { multi_select: true },
        timeout: 5
      )
    end
    wait_until { @session.approval_broker.pending.any? }
    entry = @session.approval_broker.pending.first
    headers = csrf_headers

    get "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'name="answer[]"'

    post "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", { "decision" => "answer" }, headers
    assert_equal 422, last_response.status
    assert_includes last_response.body, "blank"

    post "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", { "decision" => "answer", "answer[]" => ["one", "two"] }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "answer: one, two"
    assert_equal JSON.generate(["one", "two"]), thread.value[:answer]
  end

  def test_quality_actions_partial_enforces_csrf_and_handles_lint_and_invalid_action
    get "/sessions/#{@session.id}/partials/quality_actions", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="quality-status"'

    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint" }, HOST_ENV
    assert_equal 403, last_response.status

    headers = csrf_headers
    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Lint passed"
    assert_includes last_response.body, "No staged files to lint."
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal true, triggers.dig("rubik:quality-completed", "ok")

    @session.buffer_manager.write("broken.rb", "def broken(\n")
    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Lint failed"
    fail_triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal false, fail_triggers.dig("rubik:quality-completed", "ok")
    assert_equal "lint", fail_triggers.dig("rubik:quality-completed", "action")
    refute fail_triggers.key?("rubik:toast"), "Expected failure toast to be driven once by quality_actions.js, not duplicated in HX-Trigger"
    @session.buffer_manager.discard("broken.rb")

    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "rm -rf /" }, headers
    assert_equal 422, last_response.status
    assert_equal "none", last_response.headers["hx-reswap"]
    refute_includes last_response.body, 'id="quality-output"'
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "error", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "kind")
  end

  def test_quality_actions_partial_forwards_paths_and_limits_lint_targets
    headers = csrf_headers
    @session.buffer_manager.write("keep.rb", "puts 'ok'\n")
    @session.buffer_manager.write("skip.rb", "def broken(\n")

    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint", "paths" => ["keep.rb"] }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Lint passed"
    assert_includes last_response.body, "keep.rb: Syntax OK"
    refute_includes last_response.body, "skip.rb"

    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint", "path" => "skip.rb" }, headers
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Lint failed"
    assert_includes last_response.body, "skip.rb"
    refute_includes last_response.body, "keep.rb:"
  end

  def test_quality_actions_partial_conflict_preserves_output
    headers = csrf_headers
    @session.define_singleton_method(:turn_active?) { true }

    post "/sessions/#{@session.id}/partials/quality_actions", { "action" => "lint" }, headers
    assert_equal 409, last_response.status
    assert_equal "none", last_response.headers["hx-reswap"]
    refute_includes last_response.body, 'id="quality-output"'
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal "error", triggers.dig("rubik:toast", "kind")
    assert_equal false, triggers.dig("rubik:quality-completed", "ok")
  end

  def test_goal_partial_renders_inactive_active_and_cancel
    get "/sessions/#{@session.id}/partials/goal", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'class="goal-banner hidden"'

    post "/sessions/#{@session.id}/partials/goal/cancel", {}, HOST_ENV
    assert_equal 403, last_response.status

    secret = "sk-ant-api03-#{'g' * 30}"
    @session.define_singleton_method(:goal_active?) { true }
    @session.define_singleton_method(:goal_snapshot) do
      { goal: "<img src=x> #{secret}", status: "running", steps: 2, max_steps: 10 }
    end

    get "/sessions/#{@session.id}/partials/goal", {}, HOST_ENV
    assert_equal 200, last_response.status
    refute_includes last_response.body, "goal-banner hidden"
    refute_includes last_response.body, "<img"
    refute_includes last_response.body, secret
    assert_includes last_response.body, "&lt;img src=x&gt;"
    assert_includes last_response.body, "***MASKED***"
    assert_includes last_response.body, "2 / 10 steps"

    post "/sessions/#{@session.id}/partials/goal/cancel", {}, csrf_headers
    assert_equal 200, last_response.status
    assert_includes last_response.headers["hx-trigger"], "rubik:toast"
  end

  def test_buffer_panel_partial_apply_conflict_force_discard_and_traversal
    get "/sessions/#{@session.id}/partials/buffer", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Nothing staged in buffer"
    assert_match(/id="btn-apply-all"[^>]*disabled/, last_response.body)

    post "/sessions/#{@session.id}/partials/buffer/apply", {}, HOST_ENV
    assert_equal 403, last_response.status
    post "/sessions/#{@session.id}/partials/buffer/discard", {}, HOST_ENV
    assert_equal 403, last_response.status

    file_path = File.join(@workspace_dir, "demo.txt")
    File.write(file_path, "v1\n")
    @session.buffer_manager.write("demo.txt", "v2\n")
    headers = csrf_headers

    get "/sessions/#{@session.id}/partials/buffer", {}, HOST_ENV
    assert_equal 200, last_response.status
    assert_includes last_response.body, "demo.txt"
    assert_includes last_response.body, "1 file"
    assert_equal ["demo.txt"], JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:buffer-state", "dirty_files")

    File.write(file_path, "disk-changed\n")
    post "/sessions/#{@session.id}/partials/buffer/apply", { "path" => "demo.txt", "force" => "false" }, headers
    assert_equal 409, last_response.status
    assert_includes last_response.body, 'id="conflict-banner" role="alert" hx-swap-oob="innerHTML"'
    assert_includes last_response.body, '<div class="conflict-banner">'
    assert_includes last_response.body, 'name="paths[]" value="demo.txt"'

    post "/sessions/#{@session.id}/partials/buffer/apply", { "paths[]" => ["demo.txt"], "force" => "true" }, headers
    assert_equal 200, last_response.status
    assert_equal "v2\n", File.read(file_path)
    assert_includes last_response.body, "Nothing staged in buffer"

    @session.buffer_manager.write("drop.txt", "bye\n")
    post "/sessions/#{@session.id}/partials/buffer/discard", { "path" => "drop.txt" }, headers
    assert_equal 200, last_response.status
    refute_includes @session.buffer_manager.dirty_files.keys, "drop.txt"

    post "/sessions/#{@session.id}/partials/buffer/apply", { "path" => "../evil.txt" }, headers
    assert_equal 422, last_response.status
  end

  def test_buffer_panel_apply_reports_non_conflict_apply_failure
    headers = csrf_headers
    secret = "sk-ant-api03-#{'f' * 30}"
    @session.buffer_manager.define_singleton_method(:apply!) do |_paths, **_kwargs|
      raise Rubik::Buffer::ApplyFailedError.new(
        "Write failed OPENAI_API_KEY=#{secret}",
        kind: :io_error,
        applied: [],
        conflicts: [],
        skipped: [],
        failed: ["broken.txt"]
      )
    end

    post "/sessions/#{@session.id}/partials/buffer/apply", { "path" => "broken.txt" }, headers
    assert_equal 422, last_response.status
    toast = JSON.parse(last_response.headers["hx-trigger"]).fetch("rubik:toast")
    assert_equal "error", toast["kind"]
    refute_includes toast["message"], secret
    assert_includes toast["message"], "***MASKED***"
  end

  def test_phase2_partials_return_404_for_unknown_and_410_for_disposed_sessions
    headers = csrf_headers
    ["history", "subagents", "quality_actions", "goal", "buffer"].each do |name|
      get "/sessions/missing-id/partials/#{name}", {}, HOST_ENV
      assert_equal 404, last_response.status, "Expected 404 for unknown GET #{name}"
    end

    disposed = @session_manager.create(id: "sess_disposed_p2")
    disposed.dispose!

    ["history", "subagents", "quality_actions", "goal", "buffer"].each do |name|
      get "/sessions/#{disposed.id}/partials/#{name}", {}, HOST_ENV
      assert_equal 410, last_response.status, "Expected 410 for disposed GET #{name}"
    end
    ["sessions/new", "goal/cancel", "quality_actions", "buffer/apply", "buffer/discard"].each do |path|
      post "/sessions/#{disposed.id}/partials/#{path}", {}, headers
      assert_equal 410, last_response.status, "Expected 410 for disposed POST #{path}"
    end
  end

  def test_existing_json_endpoints_remain_intact_alongside_phase2_partials
    ["/sessions", "/sessions/#{@session.id}/subagents", "/sessions/#{@session.id}/approvals",
     "/sessions/#{@session.id}/goals", "/sessions/#{@session.id}/buffer"].each do |path|
      get path, {}, HOST_ENV
      assert_equal 200, last_response.status, "Expected 200 for JSON GET #{path}"
      assert_includes last_response.content_type, "application/json"
    end
  end

  private

  def csrf_headers
    HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => fetch_csrf_token)
  end

  def write_persisted_transcript(session_id, prompt)
    path = File.join(@sessions_dir, "#{session_id}.jsonl")
    line = JSON.generate(type: "user_message", role: "user", content: prompt, timestamp: Time.now.utc.iso8601)
    File.write(path, "#{line}\n")
  end
end
