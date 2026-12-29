# frozen_string_literal: true

require "fileutils"
require "json"
require "shellwords"
require "tmpdir"
require_relative "test_helper"

class TestPartialPanels < Minitest::Test
  include Rack::Test::Methods

  HOST_ENV = { "HTTP_HOST" => "127.0.0.1" }.freeze

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-panels-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-panels-home-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-panels-snap-")
    @config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      config: @config,
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.default_session
    @rack_app = Rubik::Web::App.build(session_manager: @session_manager).freeze.app
  end

  def teardown
    @session_manager&.dispose_all!
    [@workspace_dir, @home_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def app
    @rack_app
  end

  def test_tasks_partial_renders_empty_state_with_oob_badges_and_no_store
    get "/sessions/#{@session.id}/partials/tasks", {}, HOST_ENV

    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, "No background tasks in this session."
    assert_includes last_response.body, 'id="tasks-summary" class="status-live-summary" hx-swap-oob="true">No background tasks</span>'
    assert_includes last_response.body, 'id="tasks-tab-count" class="count-chip hidden" hx-swap-oob="true">0</span>'
    assert_includes last_response.body, 'id="status-toggle-count" class="changes-badge hidden" hx-swap-oob="true">0</span>'

    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal({ "running" => 0, "total" => 0 }, triggers["rubik:tasks-updated"])
  end

  def test_tasks_partial_escapes_untrusted_command_and_log_output_and_redacts_secrets
    secret = "sk-ant-api03-#{'x' * 30}"
    payload = "<script>alert('xss')</script> OPENAI_API_KEY=#{secret}"
    task = @session.task_manager.start("echo #{payload.shellescape}")
    wait_until { @session.task_manager.logs(task.id).any? }

    get "/sessions/#{@session.id}/partials/tasks", {}, HOST_ENV

    assert_equal 200, last_response.status
    body = last_response.body
    refute_includes body, "<script>"
    assert_includes body, "&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;"
    refute_includes body, secret
    assert_includes body, "***MASKED***"
    assert_includes body, task.id
    assert_includes body, 'id="tasks-tab-count" class="count-chip'
    refute_includes body, 'id="tasks-tab-count" class="count-chip hidden"'
  end

  def test_tasks_partial_renders_running_badge_and_status_classes
    @session.task_manager.start("sleep 5")

    get "/sessions/#{@session.id}/partials/tasks", {}, HOST_ENV

    assert_equal 200, last_response.status
    assert_includes last_response.body, "1 running · 1 total"
    assert_includes last_response.body, "status-dot is-running"
    assert_includes last_response.body, "status-badge is-running"
    assert_includes last_response.body, 'id="status-toggle-count" class="changes-badge is-running" hx-swap-oob="true">1</span>'

    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal({ "running" => 1, "total" => 1 }, triggers["rubik:tasks-updated"])
  end

  def test_dmesg_partial_renders_empty_state_then_escaped_redacted_lines_with_limit
    get "/sessions/#{@session.id}/partials/dmesg", {}, HOST_ENV

    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, "No kernel diagnostics recorded yet."
    assert_includes last_response.body, 'id="dmesg-summary" class="status-live-summary" hx-swap-oob="true">No diagnostics yet</span>'

    secret = "sk-ant-api03-#{'z' * 30}"
    @session.dmesg.log("sub<b>", :warn, "first <img src=x onerror=alert(1)> #{secret}")
    @session.dmesg.log(:kernel, :err, "second <script>boom()</script>")

    get "/sessions/#{@session.id}/partials/dmesg?limit=1", {}, HOST_ENV

    assert_equal 200, last_response.status
    body = last_response.body
    refute_includes body, "<script>"
    refute_includes body, "first "
    assert_includes body, "status-log-level is-error"
    assert_includes body, "ERR"
    assert_includes body, "&lt;script&gt;boom()&lt;/script&gt;"
    assert_includes body, "1 recent lines"

    get "/sessions/#{@session.id}/partials/dmesg?limit=10", {}, HOST_ENV
    assert_equal 200, last_response.status
    refute_includes last_response.body, "<img"
    refute_includes last_response.body, "<b>"
    refute_includes last_response.body, secret
    assert_includes last_response.body, "&lt;img src=x onerror=alert(1)&gt;"
    assert_includes last_response.body, "[sub&lt;b&gt;]"
    assert_includes last_response.body, "***MASKED***"
    assert_includes last_response.body, "2 recent lines"
  end

  def test_buffer_recovery_partial_renders_empty_and_populated_snapshots
    get "/sessions/#{@session.id}/partials/buffer_recovery", {}, HOST_ENV

    assert_equal 200, last_response.status
    assert_equal "text/html; charset=utf-8", last_response.content_type
    assert_equal "no-store", last_response.headers["cache-control"]
    assert_includes last_response.body, "No snapshots"
    assert_match(/id="btn-buffer-undo"[^>]*disabled/, last_response.body)
    assert_match(/id="btn-buffer-rollback"[^>]*disabled/, last_response.body)
    assert_match(%r{<option value="manual" selected>Manual</option>}, last_response.body)

    snap1 = stage_and_snapshot("a.txt", "one")
    snap2 = stage_and_snapshot("b.txt", "two")

    get "/sessions/#{@session.id}/partials/buffer_recovery?snapshot_id=#{snap1.id}", {}, HOST_ENV

    assert_equal 200, last_response.status
    assert_includes last_response.body, %(<option value="#{snap1.id}" selected>)
    assert_includes last_response.body, %(<option value="#{snap2.id}">)
    assert last_response.body.index(snap2.id) < last_response.body.index(snap1.id), "Newest snapshot should appear first"
    refute_match(/id="btn-buffer-undo"[^>]*disabled/, last_response.body)
    refute_match(/id="btn-buffer-rollback"[^>]*disabled/, last_response.body)
  end

  def test_buffer_recovery_post_actions_enforce_csrf
    ["undo", "rollback", "auto_apply"].each do |action|
      post "/sessions/#{@session.id}/partials/buffer_recovery/#{action}", {}, HOST_ENV
      assert_equal 403, last_response.status, "Expected 403 for unauthenticated #{action}"
    end

    token = fetch_csrf_token
    post "/sessions/#{@session.id}/partials/buffer_recovery/undo", {}, HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => "wrong-#{token}")
    assert_equal 403, last_response.status
  end

  def test_buffer_recovery_undo_and_rollback_restore_snapshots_and_emit_hx_trigger
    token = fetch_csrf_token
    headers = HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => token)

    post "/sessions/#{@session.id}/partials/buffer_recovery/undo", {}, headers
    assert_equal 200, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal "warning", triggers.dig("rubik:toast", "kind")
    assert_equal "No snapshots to undo", triggers.dig("rubik:toast", "message")
    refute_includes triggers.keys, "rubik:buffer-refresh"

    snap = stage_and_snapshot("note.txt", "before")
    @session.buffer_manager.write("note.txt", "after")

    post "/sessions/#{@session.id}/partials/buffer_recovery/rollback", { "snapshot_id" => snap.id }, headers
    assert_equal 200, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal "success", triggers.dig("rubik:toast", "kind")
    assert_includes triggers.keys, "rubik:buffer-refresh"
    assert_equal "before", @session.buffer_manager.read("note.txt")

    post "/sessions/#{@session.id}/partials/buffer_recovery/rollback", { "snapshot_id" => "deadbeef0000" }, headers
    assert_equal 404, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_equal "Snapshot not found", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "message")

    secret = "sk-live-secret-1234567890"
    post "/sessions/#{@session.id}/partials/buffer_recovery/rollback", { "snapshot_id" => "../#{secret}" }, headers
    assert_equal 422, last_response.status
    assert_includes last_response.content_type, "text/html"
    refute_includes last_response.headers["hx-trigger"], secret
    assert_includes last_response.headers["hx-trigger"], "***MASKED***"

    stage_and_snapshot("undo.txt", "v1")
    post "/sessions/#{@session.id}/partials/buffer_recovery/undo", {}, headers
    assert_equal 200, last_response.status
    triggers = JSON.parse(last_response.headers["hx-trigger"])
    assert_equal "Restored previous snapshot", triggers.dig("rubik:toast", "message")
    assert_includes triggers.keys, "rubik:buffer-refresh"
  end

  def test_buffer_recovery_auto_apply_updates_and_rejects_invalid_or_busy_state
    token = fetch_csrf_token
    headers = HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => token)

    post "/sessions/#{@session.id}/partials/buffer_recovery/auto_apply", { "mode" => "on_test" }, headers
    assert_equal 200, last_response.status
    assert_equal "on_test", @session.auto_apply_mode
    assert_match(%r{<option value="on_test" selected>On test</option>}, last_response.body)

    post "/sessions/#{@session.id}/partials/buffer_recovery/auto_apply", { "mode" => "bogus" }, headers
    assert_equal 422, last_response.status
    assert_equal "on_test", @session.auto_apply_mode
    assert_match(%r{<option value="on_test" selected>On test</option>}, last_response.body)
    assert_equal "error", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "kind")

    @session.instance_variable_set(:@turn_active, true)
    post "/sessions/#{@session.id}/partials/buffer_recovery/auto_apply", { "mode" => "always" }, headers
    assert_equal 409, last_response.status
    assert_equal "on_test", @session.auto_apply_mode
    assert_match(/id="buffer-auto-apply"[^>]*disabled/, last_response.body)
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_partials_return_404_for_unknown_and_410_for_disposed_sessions
    token = fetch_csrf_token
    headers = HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => token)

    ["tasks", "dmesg", "buffer_recovery"].each do |name|
      get "/sessions/missing-session/partials/#{name}", {}, HOST_ENV
      assert_equal 404, last_response.status, "Expected 404 for unknown session GET #{name}"
    end

    disposed = @session_manager.create(id: "sess_disposed_panels")
    disposed.dispose!

    ["tasks", "dmesg", "buffer_recovery"].each do |name|
      get "/sessions/#{disposed.id}/partials/#{name}", {}, HOST_ENV
      assert_equal 410, last_response.status, "Expected 410 for disposed session GET #{name}"
    end

    ["undo", "rollback", "auto_apply"].each do |action|
      post "/sessions/#{disposed.id}/partials/buffer_recovery/#{action}", { "mode" => "always" }, headers
      assert_equal 410, last_response.status, "Expected 410 for disposed session POST #{action}"
    end
  end

  def test_buffer_recovery_partial_refuses_poisoned_snapshot_without_crashing_index
    @session.buffer_manager.write("safe.txt", "ok\n")
    malicious = Rubik::Buffer::Snapshot.new(
      id: "abcdef123456",
      files: { "../outside/sentinel.txt" => "pwned\n" }
    )
    @session.snapshot_store.snapshots << malicious

    get "/", {}, HOST_ENV
    assert_equal 200, last_response.status
    refute_includes last_response.body, "sentinel.txt"

    get "/sessions/#{@session.id}/partials/buffer_recovery", {}, HOST_ENV
    assert_equal 422, last_response.status
    assert_includes last_response.content_type, "text/html"
    assert_includes last_response.body, "No snapshots"
    assert_match(/id="btn-buffer-undo"[^>]*disabled/, last_response.body)
    assert_equal "error", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "kind")
  ensure
    @session.snapshot_store.snapshots.reject! { |snap| snap.id == "abcdef123456" }
  end

  def test_existing_json_endpoints_remain_intact_alongside_partials
    token = fetch_csrf_token
    headers = HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => token)

    ["/tasks", "/dmesg", "/buffer/snapshots", "/buffer/auto_apply"].each do |suffix|
      get "/sessions/#{@session.id}#{suffix}", {}, HOST_ENV
      assert_equal 200, last_response.status, "Expected 200 for JSON GET #{suffix}"
      assert_includes last_response.content_type, "application/json"
    end

    post "/sessions/#{@session.id}/buffer/undo", "{}", headers.merge("CONTENT_TYPE" => "application/json")
    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"

    post "/sessions/#{@session.id}/buffer/auto_apply", JSON.generate(mode: "manual"), headers.merge("CONTENT_TYPE" => "application/json")
    assert_equal 200, last_response.status
    assert_includes last_response.content_type, "application/json"
  end

  private

  def stage_and_snapshot(rel_path, content)
    File.write(File.join(@workspace_dir, rel_path), content)
    @session.buffer_manager.write(rel_path, content)
    @session.snapshot_store.snapshots.last
  end
end
