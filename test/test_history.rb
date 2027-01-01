# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "timeout"
require "tmpdir"

class TestHistory < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik_web_history_")
    @sessions_dir = File.join(@tmpdir, "sessions")
    FileUtils.mkdir_p(@sessions_dir)

    @config = Rubik::Config.new(root_dir: @tmpdir)
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      config: @config,
      snapshot_dir: File.join(@tmpdir, "snapshots")
    )
    @session = @session_manager.create(id: "active_sess_1")
    @app = Rubik::Web::App.build(
      session_manager: @session_manager,
      sessions_dir: @sessions_dir
    )

    write_persisted_session("past_sess_42", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Explain this repo" } },
                              {
                                "ts" => "2026-01-01T10:00:05Z",
                                "type" => "assistant_response",
                                "payload" => { "role" => "assistant", "content" => "It is a Ruby web UI.", "api_key" => "sk-leaked-in-payload" }
                              }
                            ])
  end

  def teardown
    @session_manager&.dispose_all!
    @cross_workspace_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
    (@outside_dirs || []).each { |dir| FileUtils.rm_rf(dir) }
  end

  attr_reader :app

  def test_lists_active_and_persisted_sessions
    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    ids = body["sessions"].map { |s| s["id"] }
    assert_includes ids, "active_sess_1"
    assert_includes ids, "past_sess_42"

    active = body["sessions"].find { |s| s["id"] == "active_sess_1" }
    persisted = body["sessions"].find { |s| s["id"] == "past_sess_42" }
    assert_equal true, active["active"]
    assert_equal false, persisted["active"]
    assert_includes persisted["last_prompt"], "Explain this repo"
    refute_nil active["created_at"], "Active sessions should expose created_at for sidebar grouping"
    refute_nil active["mtime"], "Active sessions should expose an mtime fallback for sidebar grouping"
  end

  def test_delete_removes_persisted_session_file
    csrf = fetch_csrf_token
    delete "/sessions/past_sess_42", {}, json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["deleted"]
    assert_equal "past_sess_42", body["session_id"]
    refute File.exist?(File.join(@sessions_dir, "past_sess_42.jsonl"))
  end

  def test_delete_unknown_session_returns_404
    csrf = fetch_csrf_token
    delete "/sessions/nope_missing_1", {}, json_headers(csrf)

    assert_equal 404, last_response.status
  end

  def test_delete_requires_csrf
    delete "/sessions/past_sess_42", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 403, last_response.status
    assert File.exist?(File.join(@sessions_dir, "past_sess_42.jsonl"))
  end

  def test_delete_on_subpath_does_not_delete_session
    csrf = fetch_csrf_token
    delete "/sessions/past_sess_42/transcript", {}, json_headers(csrf)

    assert_equal 404, last_response.status
    assert File.exist?(File.join(@sessions_dir, "past_sess_42.jsonl"))
  end

  def test_delete_active_session_disposes_it
    csrf = fetch_csrf_token
    delete "/sessions/active_sess_1", {}, json_headers(csrf)

    assert_equal 200, last_response.status
    assert_nil @session_manager["active_sess_1"]
  end

  def test_delete_rejects_while_turn_active_and_retains_session
    @session.instance_variable_set(:@turn_active, true)
    csrf = fetch_csrf_token
    delete "/sessions/active_sess_1", {}, json_headers(csrf)

    assert_equal 409, last_response.status
    refute_nil @session_manager["active_sess_1"]
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_delete_rejects_invalid_session_id
    csrf = fetch_csrf_token
    delete "/sessions/..%2F", {}, json_headers(csrf)

    assert_equal 400, last_response.status
  end

  def test_lists_live_history_last_prompt_for_active_session
    @session.load_history!([{ role: "user", content: "Live prompt fallback check" }])

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    active = JSON.parse(last_response.body)["sessions"].find { |s| s["id"] == "active_sess_1" }
    assert_includes active["last_prompt"], "Live prompt fallback check"
  end

  def test_reads_persisted_transcript_and_sanitizes_sensitive_keys
    get "/sessions/past_sess_42/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    assert_equal "past_sess_42", body["session_id"]
    assert_equal "persisted", body["source"]
    assert_equal 2, body["messages"].size
    assert_equal "user", body["messages"][0]["role"]
    assert_equal "Explain this repo", body["messages"][0]["content"]
    assert_equal "assistant", body["messages"][1]["role"]
    assert_equal "It is a Ruby web UI.", body["messages"][1]["content"]
    refute_includes last_response.body, "sk-leaked-in-payload"
  end

  # Issue #92: Session#status exposes live running-work counts.
  def test_status_includes_running_counts_as_non_negative_integers
    get "/sessions/#{@session.id}/status", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    # Existing fields are preserved (additive-only change).
    assert_equal @session.id, body["id"]
    assert_equal false, body["disposed"]
    ["running_subagents", "running_tasks", "pending_approvals"].each do |field|
      assert_kind_of Integer, body[field], "expected #{field} to be an Integer"
      assert_operator body[field], :>=, 0
    end
    assert_equal 0, body["running_subagents"]
    assert_equal 0, body["running_tasks"]
    assert_equal 0, body["pending_approvals"]
  end

  def test_status_running_counts_track_live_work
    fake_subagent = Struct.new(:prompt, keyword_init: true) do
      def to_h
        { id: "live-92", role: "reviewer", state: "running" }
      end
    end.new(prompt: "review")
    done_subagent = Struct.new(:prompt, keyword_init: true) do
      def to_h
        { id: "done-92", role: "reviewer", state: "completed" }
      end
    end.new(prompt: "review")
    @session.subagent_supervisor.define_singleton_method(:list) { [fake_subagent, done_subagent] }

    task = @session.task_manager.start("sleep 5")
    worker = nil
    worker = Thread.new do
      @session.request_approval(kind: "shell_command", title: "Run it?", timeout: 5)
    end
    wait_until(timeout: 2.0) { @session.approval_broker.pending.first }

    counts = @session.status
    assert_equal 1, counts[:running_subagents]
    assert_equal 1, counts[:running_tasks]
    assert_equal 1, counts[:pending_approvals]

    get "/sessions/#{@session.id}/status", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal 1, body["running_subagents"]
    assert_equal 1, body["running_tasks"]
    assert_equal 1, body["pending_approvals"]

    pending = @session.approval_broker.pending.first
    @session.approval_broker.resolve(pending[:id], decision: "approve")
    join_or_kill(worker)
    @session.task_manager.kill(task.id)
    wait_until(timeout: 2.0) { @session.task_manager.get(task.id).status != :running }

    counts = @session.status
    assert_equal 0, counts[:running_tasks]
    assert_equal 0, counts[:pending_approvals]
  ensure
    join_or_kill(worker) if worker
  end

  # Issue #92 review: still-dispatched subagents count as running
  # work; queued/spawning/paused variants follow the classifier.
  def test_status_running_subagents_count_dispatched_states
    running_states = ["running", "active", "executing", "pending", "queued", "spawning", "waiting", "canceling"]
    fake_for = lambda do |id, state|
      Struct.new(:prompt, keyword_init: true) do
        define_method(:initialize) { |prompt:| @prompt = prompt }
        define_method(:state) { state }
        define_method(:to_h) { { id: id, role: "reviewer", state: state.to_s } }
      end.new(prompt: "review #{id}")
    end
    entries = running_states.each_with_index.map { |state, idx| fake_for.call("run-92-#{idx}", state) }
    @session.subagent_supervisor.define_singleton_method(:list) { entries }

    assert_equal running_states.size, @session.status[:running_subagents]
  end

  def test_status_running_subagents_exclude_terminal_paused_and_error_states
    excluded_states = ["paused", "completed", "failed", "disposed", "reaped",
                       "paused_error", "budget_exhausted", "waiting_budget", "canceled", "unknown_state"]
    fake_for = lambda do |id, state|
      Struct.new(:prompt, keyword_init: true) do
        define_method(:initialize) { |prompt:| @prompt = prompt }
        define_method(:state) { state }
        define_method(:to_h) { { id: id, role: "reviewer", state: state.to_s } }
      end.new(prompt: "review #{id}")
    end
    entries = excluded_states.each_with_index.map { |state, idx| fake_for.call("done-92-#{idx}", state) }
    @session.subagent_supervisor.define_singleton_method(:list) { entries }

    assert_equal 0, @session.status[:running_subagents]
  end

  def test_status_running_subagents_count_is_not_capped_at_live_limit
    fake = Struct.new(:prompt, keyword_init: true) do
      define_method(:initialize) { |prompt:| @prompt = prompt }
      define_method(:state) { "running" }
      define_method(:to_h) { { id: "bulk-92", role: "reviewer", state: "running" } }
    end.new(prompt: "bulk review")
    entries = Array.new(60) { fake }
    @session.subagent_supervisor.define_singleton_method(:list) { entries }

    assert_equal 60, @session.status[:running_subagents]
  end

  def test_status_counts_are_safe_for_disposed_and_unknown_sessions
    disposed = @session_manager.create(id: "sess_status_disposed_92")
    disposed.dispose!

    counts = disposed.status
    assert_equal true, counts[:disposed]
    assert_equal 0, counts[:running_subagents]
    assert_equal 0, counts[:running_tasks]
    assert_equal 0, counts[:pending_approvals]

    get "/sessions/#{disposed.id}/status", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 410, last_response.status

    get "/sessions/does_not_exist_92/status", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_status_counts_degrade_to_zero_when_subsystems_raise
    @session.subagent_supervisor.define_singleton_method(:list) { raise "supervisor boom" }
    @session.task_manager.define_singleton_method(:list) { raise "task manager boom" }
    @session.approval_broker.define_singleton_method(:pending) { raise "broker boom" }

    counts = @session.status
    assert_equal 0, counts[:running_subagents]
    assert_equal 0, counts[:running_tasks]
    assert_equal 0, counts[:pending_approvals]

    get "/sessions/#{@session.id}/status", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal 0, body["running_subagents"]
    assert_equal 0, body["running_tasks"]
    assert_equal 0, body["pending_approvals"]
  end

  def test_transcript_and_resume_strip_sensitive_keys_from_tool_payloads
    canaries = {
      "cookie" => "CANARY_COOKIE_71",
      "auth" => "CANARY_AUTH_71",
      "private_key" => "CANARY_PRIVATE_KEY_71",
      "passwd" => "CANARY_PASSWD_71",
      "access_key" => "CANARY_ACCESS_KEY_71",
      "bearer" => "CANARY_BEARER_71",
      "session_id" => "CANARY_SESSION_ID_71",
      "visible" => "safe-value-71"
    }
    write_persisted_session("spike_sess_71", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Run tool" } },
                              { "ts" => "2026-01-01T10:00:01Z", "type" => "tool_call", "payload" => { "tool" => "http", "args" => canaries } },
                              {
                                "ts" => "2026-01-01T10:00:02Z", "type" => "tool_result",
                                "payload" => { "tool" => "http", "status" => "ok", "output" => [{ "nested" => canaries }] }
                              }
                            ])

    get "/sessions/spike_sess_71/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    canaries.each do |key, value|
      next if key == "visible"

      refute_includes last_response.body, value, "#{key} leaked via /transcript"
    end
    assert_includes last_response.body, "safe-value-71"
    messages = JSON.parse(last_response.body)["messages"]
    assert_equal({ "visible" => "safe-value-71" }, messages[1]["args"])
    assert_equal [{ "nested" => { "visible" => "safe-value-71" } }], messages[2]["output"]

    csrf = fetch_csrf_token
    post "/sessions/spike_sess_71/resume", JSON.generate(target_session_id: @session.id), json_headers(csrf)
    assert_equal 200, last_response.status
    canaries.each do |key, value|
      next if key == "visible"

      refute_includes last_response.body, value, "#{key} leaked via /resume"
    end
    assert_includes last_response.body, "safe-value-71"
  end

  def test_rejects_path_traversal_and_missing_transcript
    get "/sessions/..%2Fetc%2Fpasswd/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 400, last_response.status

    get "/sessions/nonexistent_sess/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_symlink_escape_outside_sessions_dir_is_not_read
    outside = create_outside_transcript("symlink-secret-leak")
    File.symlink(outside, File.join(@sessions_dir, "leak_sess_1.jsonl"))

    get "/sessions/leak_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 404, last_response.status
    refute_includes last_response.body, "symlink-secret-leak"
  end

  def test_symlink_dangling_inside_sessions_dir_is_not_found
    File.symlink(File.join(@tmpdir, "does_not_exist.jsonl"), File.join(@sessions_dir, "dangling_sess_1.jsonl"))

    get "/sessions/dangling_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 404, last_response.status
  end

  def test_symlink_target_inside_sessions_dir_is_read
    write_persisted_session("real_target_1", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Inside target prompt" } }
                            ])
    File.symlink(File.join(@sessions_dir, "real_target_1.jsonl"), File.join(@sessions_dir, "alias_sess_1.jsonl"))

    get "/sessions/alias_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    assert_includes last_response.body, "Inside target prompt"
  end

  def test_symlink_escape_outside_project_sessions_dir_is_not_read_via_service
    project_sessions = File.join(@tmpdir, ".rubik", "sessions")
    FileUtils.mkdir_p(project_sessions)
    outside = create_outside_transcript("fallback-secret-leak")
    File.symlink(outside, File.join(project_sessions, "fallback_leak_1.jsonl"))

    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, home_dir: @tmpdir)

    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("fallback_leak_1") }
  end

  def test_escaping_symlink_absent_from_sessions_listing
    outside = create_outside_transcript("listing-secret-leak")
    File.symlink(outside, File.join(@sessions_dir, "leak_sess_1.jsonl"))

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    ids = JSON.parse(last_response.body)["sessions"].map { |s| s["id"] }
    refute_includes ids, "leak_sess_1"
    refute_includes last_response.body, "leak_sess_1"
    refute_includes last_response.body, "listing-secret-leak"
  end

  def test_escaping_symlink_absent_from_fallback_sessions_listing_via_service
    project_sessions = File.join(@tmpdir, ".rubik", "sessions")
    FileUtils.mkdir_p(project_sessions)
    outside = create_outside_transcript("fallback-listing-secret-leak")
    File.symlink(outside, File.join(project_sessions, "fallback_leak_1.jsonl"))

    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, home_dir: @tmpdir)

    listed = service.list_sessions
    refute_includes listed.map { |s| s[:id] }, "fallback_leak_1"
    refute_includes listed.map { |s| s[:last_prompt] }.join("\n"), "fallback-listing-secret-leak"
  end

  def test_delete_inside_alias_removes_link_not_target
    write_persisted_session("real_target_1", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Inside target prompt" } }
                            ])
    alias_path = File.join(@sessions_dir, "alias_sess_1.jsonl")
    target_path = File.join(@sessions_dir, "real_target_1.jsonl")
    File.symlink(target_path, alias_path)

    csrf = fetch_csrf_token
    delete "/sessions/alias_sess_1", {}, json_headers(csrf)

    assert_equal 200, last_response.status
    assert_equal true, JSON.parse(last_response.body)["deleted"]
    refute File.symlink?(alias_path)
    assert File.exist?(target_path)
    assert_includes File.read(target_path), "Inside target prompt"

    get "/sessions/real_target_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "Inside target prompt"
  end

  def test_delete_fallback_alias_removes_link_not_target_via_service
    project_sessions = File.join(@tmpdir, ".rubik", "sessions")
    FileUtils.mkdir_p(project_sessions)
    target_path = File.join(project_sessions, "real_fb_1.jsonl")
    File.open(target_path, "w") do |f|
      f.puts(JSON.generate(
               { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Fallback target prompt" } }
             ))
    end
    alias_path = File.join(project_sessions, "alias_fb_1.jsonl")
    File.symlink(target_path, alias_path)

    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, home_dir: @tmpdir)
    service.delete_session("alias_fb_1")

    refute File.symlink?(alias_path)
    assert File.exist?(target_path)
    assert_includes File.read(target_path), "Fallback target prompt"
  end

  def test_fallback_with_empty_search_dirs_fails_closed
    project_sessions = File.join(@tmpdir, ".rubik", "sessions")
    FileUtils.mkdir_p(project_sessions)
    File.open(File.join(project_sessions, "fail_closed_1.jsonl"), "w") do |f|
      f.puts(JSON.generate(
               { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Should stay hidden" } }
             ))
    end

    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, home_dir: @tmpdir)
    service.define_singleton_method(:session_search_dirs) { [] }

    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("fail_closed_1") }
    refute_includes service.list_sessions.map { |s| s[:id] }, "fail_closed_1"
  end

  def test_resumes_persisted_session_into_active_session
    csrf = fetch_csrf_token
    post "/sessions/past_sess_42/resume",
         JSON.generate(target_session_id: @session.id),
         json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal @session.id, body["session_id"]
    assert_equal "past_sess_42", body["resumed_from"]
    assert_equal 2, body["message_count"]

    history = @session.conversation_history
    assert_equal 2, history.size
    assert_equal "Explain this repo", history[0][:content]
    assert_equal "It is a Ruby web UI.", history[1][:content]
  end

  def test_activate_resume_makes_a_fresh_workspace_session_the_default
    csrf = fetch_csrf_token
    post "/sessions/past_sess_42/resume", JSON.generate(activate: true), json_headers(csrf)
    source_file = File.join(@sessions_dir, "past_sess_42.jsonl")
    original_content = File.read(source_file)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["activated"]
    assert_equal "past_sess_42", body["resumed_from"]
    refute_equal "past_sess_42", body["session_id"], "Activating must not reuse the source session id"
    assert_equal body["session_id"], @session_manager.default_session.id
    assert_equal 2, @session_manager.default_session.conversation_history.size

    @session_manager.default_session.recorder.record_user_turn("Fresh workspace turn")
    assert_equal original_content, File.read(source_file), "Resumed turns must not append into the source transcript"
    fresh_file = @session_manager.default_session.recorder.session_file
    assert_includes fresh_file, "/#{body['session_id']}.jsonl"
    assert File.exist?(fresh_file)
    assert_includes File.read(fresh_file), "Fresh workspace turn"
  end

  def test_activate_resume_rejects_unknown_session_without_switching
    csrf = fetch_csrf_token
    post "/sessions/ghost_sess/resume", JSON.generate(activate: true), json_headers(csrf)

    assert_equal 404, last_response.status
    assert_equal "active_sess_1", @session_manager.default_session.id
  end

  def test_activate_resume_blocked_while_turn_active
    @session.instance_variable_set(:@turn_active, true)
    csrf = fetch_csrf_token
    post "/sessions/past_sess_42/resume", JSON.generate(activate: true), json_headers(csrf)

    assert_equal 409, last_response.status
    assert_equal "active_sess_1", @session_manager.default_session.id
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_create_new_session_activates_fresh_session
    csrf = fetch_csrf_token
    post "/sessions", JSON.generate({}), json_headers(csrf)

    assert_equal 201, last_response.status
    body = JSON.parse(last_response.body)
    assert body["activated"]
    refute_equal "active_sess_1", body["session_id"]
    assert_equal body["session_id"], @session_manager.default_session.id
    assert_equal 0, @session_manager.default_session.conversation_history.size
    assert_includes @session_manager.ids, "active_sess_1"
  end

  def test_create_new_session_rejects_while_turn_active
    @session.instance_variable_set(:@turn_active, true)
    csrf = fetch_csrf_token
    post "/sessions", JSON.generate({}), json_headers(csrf)

    assert_equal 409, last_response.status
    assert_equal "active_sess_1", @session_manager.default_session.id
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_create_new_session_requires_csrf
    post "/sessions", JSON.generate({}), { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }
    assert_equal 403, last_response.status
  end

  def test_cross_workspace_transcripts_are_not_listed_read_or_resumed
    other_root = Dir.mktmpdir("rubik_web_other_ws_")
    @outside_dirs ||= []
    @outside_dirs << other_root
    other_sessions = File.join(other_root, ".rubik", "sessions")
    FileUtils.mkdir_p(other_sessions)
    write_session_file(other_sessions, "foreign_sess_99", "Foreign workspace secret")

    home = Dir.mktmpdir("rubik_web_home_")
    @outside_dirs << home
    global_sessions = File.join(home, ".rubik", "sessions")
    FileUtils.mkdir_p(global_sessions)
    write_session_file(global_sessions, "global_sess_88", "Global scope secret")

    manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
    @app = Rubik::Web::App.build(session_manager: manager).freeze.app

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    ids = JSON.parse(last_response.body)["sessions"].map { |s| s["id"] }
    refute_includes ids, "foreign_sess_99"
    refute_includes ids, "global_sess_88"
    refute_includes last_response.body, "Foreign workspace secret"
    refute_includes last_response.body, "Global scope secret"

    get "/sessions/foreign_sess_99/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
    refute_includes last_response.body, "Foreign workspace secret"

    get "/sessions/global_sess_88/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
    refute_includes last_response.body, "Global scope secret"

    csrf = fetch_csrf_token
    before = manager.default_session.id
    post "/sessions/foreign_sess_99/resume", JSON.generate(activate: true), json_headers(csrf)
    assert_equal 404, last_response.status
    assert_equal before, manager.default_session.id
    assert_empty manager.default_session.conversation_history

    post "/sessions/foreign_sess_99/resume", JSON.generate(target_session_id: manager.default_session.id), json_headers(csrf)
    assert_equal 404, last_response.status
    assert_empty manager.default_session.conversation_history

    delete "/sessions/foreign_sess_99", {}, json_headers(csrf)
    assert_equal 404, last_response.status
    assert File.exist?(File.join(other_sessions, "foreign_sess_99.jsonl"))
  end

  def test_resume_rejects_active_session_from_another_root
    other_root = Dir.mktmpdir("rubik_web_active_other_")
    (@outside_dirs ||= []) << other_root
    other_manager = Rubik::Web::SessionManager.new(default_root_dir: other_root)
    foreign = other_manager.create(id: "foreign_active_1")
    foreign.load_history!([{ role: "user", content: "Foreign active secret" }])
    @cross_workspace_manager = other_manager
    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, sessions_dir: @sessions_dir)
    @session_manager.instance_variable_get(:@sessions)["foreign_active_1"] = foreign

    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) do
      service.resume(target_session: @session, source_session_id: "foreign_active_1")
    end
    assert_empty @session.conversation_history
    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("foreign_active_1") }
  end

  def test_symlinked_sessions_dir_escaping_workspace_is_rejected
    outside = create_outside_transcript("symlinked-dir-secret")
    outside_sessions = File.dirname(outside)
    link = File.join(@tmpdir, ".rubik", "sessions")
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(outside_sessions, link)

    service = Rubik::Web::HistoryService.new(session_manager: @session_manager, root_dir: @tmpdir, home_dir: @tmpdir)
    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("outside_secret") }
    refute_includes service.list_sessions.map { |s| s[:id] }, "outside_secret"
    refute_includes service.list_sessions.map { |s| s[:last_prompt] }.join("\n"), "symlinked-dir-secret"
  end

  def test_read_transcript_reads_from_confined_descriptor_not_reopened_path
    service = @app.history_service
    seen = nil
    capture = lambda do |io|
      seen = io
      []
    end
    Rubik::Web::TranscriptReader.stub(:read, capture) do
      service.read_transcript("past_sess_42")
    end
    assert_respond_to seen, :gets, "TranscriptReader.read must receive the opened descriptor"

    outside = create_outside_transcript("swap-before-read-secret")
    alias_path = File.join(@sessions_dir, "swap_read_sess_1.jsonl")
    File.symlink(outside, alias_path)
    seen = nil
    Rubik::Web::TranscriptReader.stub(:read, capture) do
      assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("swap_read_sess_1") }
    end
    assert_nil seen, "Escaping symlink must not reach TranscriptReader.read"
  end

  def test_open_confined_file_rejects_descriptor_outside_sessions_dir
    outside = create_outside_transcript("descriptor-escape-secret")
    alias_path = File.join(@sessions_dir, "swap_sess_1.jsonl")
    File.symlink(outside, alias_path)

    service = @app.history_service
    base_dirs = service.send(:persisted_session_base_dirs)
    assert_nil service.send(:open_confined_file, alias_path, base_dirs)

    service.send(:delete_persisted_file, alias_path)
    assert File.symlink?(alias_path)
    assert File.exist?(outside)
    assert_includes File.read(outside), "descriptor-escape-secret"
  end

  def test_transcript_read_is_bounded_by_size_lines_and_string_length
    oversize = File.join(@sessions_dir, "oversize_sess_1.jsonl")
    File.open(oversize, "wb") { |f| f.truncate(Rubik::Web::TranscriptReader::MAX_FILE_BYTES + 1) }
    get "/sessions/oversize_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 422, last_response.status

    too_many_lines = File.join(@sessions_dir, "lines_sess_1.jsonl")
    File.open(too_many_lines, "w") do |f|
      (Rubik::Web::TranscriptReader::MAX_LINES + 1).times do
        f.puts(JSON.generate(type: "user_turn", payload: { content: "x" }))
      end
    end
    assert_raises(Rubik::Web::TranscriptReader::LimitExceededError) do
      Rubik::Web::TranscriptReader.read(too_many_lines)
    end

    long_line = File.join(@sessions_dir, "linebytes_sess_1.jsonl")
    File.write(long_line, "{\"payload\":\"#{'x' * (Rubik::Web::TranscriptReader::MAX_LINE_BYTES + 1)}\"}\n")
    assert_raises(Rubik::Web::TranscriptReader::LimitExceededError) do
      Rubik::Web::TranscriptReader.read(long_line)
    end

    long_string = "#{'a' * (Rubik::Web::TranscriptReader::MAX_STRING_CHARS + 50)}TAIL_SECRET"
    write_persisted_session("longstr_sess_1", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "content" => long_string } }
                            ])
    get "/sessions/longstr_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    content = JSON.parse(last_response.body)["messages"].first["content"]
    assert_equal Rubik::Web::TranscriptReader::MAX_STRING_CHARS + "[truncated]".length, content.length
    assert_includes content, "[truncated]"
    refute_includes content, "TAIL_SECRET"
  end

  def test_active_last_user_prompt_is_truncated
    @session.load_history!([{ role: "user", content: "#{'p' * 3_000}PROMPT_TAIL" }])

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    active = JSON.parse(last_response.body)["sessions"].find { |s| s["id"] == @session.id }
    assert_operator active["last_prompt"].length, :<=, Rubik::Web::TranscriptReader::MAX_PREVIEW_CHARS + "[truncated]".length
    assert_includes active["last_prompt"], "[truncated]"
    refute_includes active["last_prompt"], "PROMPT_TAIL"
  end

  def test_duplicate_ids_across_base_dirs_list_read_and_delete_consistently
    config = Rubik::Config.new(root_dir: @tmpdir)
    config.set("storage.root", File.join(@tmpdir, "absorbed_storage"))
    config.set("storage.absorb_artifacts", true)
    manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir, config: config, snapshot_dir: File.join(@tmpdir, "snapshots_dup")
    )
    primary = Rubik::Storage::Layout.sessions_dir_for(@tmpdir, config)
    secondary = Rubik::Session::Manager.project_sessions_dir(@tmpdir)
    FileUtils.mkdir_p(primary)
    FileUtils.mkdir_p(secondary)
    write_session_file(primary, "dup_sess_1", "PRIMARY_CONTENT_70")
    write_session_file(secondary, "dup_sess_1", "SECONDARY_CONTENT_70")
    service = Rubik::Web::HistoryService.new(session_manager: manager, root_dir: @tmpdir, config: config)

    listed = service.list_sessions.select { |s| s[:id] == "dup_sess_1" }
    assert_equal 1, listed.size
    assert_includes listed.first[:last_prompt], "PRIMARY_CONTENT_70"
    refute_includes listed.first[:last_prompt], "SECONDARY_CONTENT_70"

    transcript = service.read_transcript("dup_sess_1")
    contents = transcript[:messages].map { |m| m[:content] }.join("\n")
    assert_includes contents, "PRIMARY_CONTENT_70"
    refute_includes contents, "SECONDARY_CONTENT_70"

    service.delete_session("dup_sess_1")
    refute File.exist?(File.join(primary, "dup_sess_1.jsonl"))
    refute File.exist?(File.join(secondary, "dup_sess_1.jsonl"))
    refute_includes service.list_sessions.map { |s| s[:id] }, "dup_sess_1"
    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("dup_sess_1") }
  ensure
    manager&.dispose_all!
  end

  def test_foreign_root_active_session_is_not_listed_or_deleted
    other_root = Dir.mktmpdir("rubik_web_active_other_list_")
    (@outside_dirs ||= []) << other_root
    other_manager = Rubik::Web::SessionManager.new(default_root_dir: other_root)
    foreign = other_manager.create(id: "foreign_active_list_1")
    foreign.load_history!([{ role: "user", content: "Foreign active listing secret" }])
    @cross_workspace_manager = other_manager
    @session_manager.instance_variable_get(:@sessions)["foreign_active_list_1"] = foreign

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    refute_includes last_response.body, "foreign_active_list_1"
    refute_includes last_response.body, "Foreign active listing secret"

    csrf = fetch_csrf_token
    delete "/sessions/foreign_active_list_1", {}, json_headers(csrf)
    assert_equal 404, last_response.status
    refute foreign.disposed?
    assert_same foreign, @session_manager["foreign_active_list_1"]
  end

  def test_activate_resume_failure_restores_original_default_session
    csrf = fetch_csrf_token
    failing = @app.history_service
    failing.define_singleton_method(:resume) { |**| raise Rubik::Error, "resume import failed" }

    @app.stub(:history_service, failing) do
      post "/sessions/past_sess_42/resume", JSON.generate(activate: true), json_headers(csrf)
    end

    assert_equal 400, last_response.status
    assert_same @session, @session_manager.default_session
    assert_equal "active_sess_1", @session_manager.default_session.id

    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, "active_sess_1"
  end

  def test_symlinked_ancestor_of_absorbed_dirs_is_rejected
    storage_root = File.join(@tmpdir, "storage")
    FileUtils.mkdir_p(storage_root)
    config = Rubik::Config.new(root_dir: @tmpdir)
    config.set("storage.root", storage_root)
    config.set("storage.absorb_artifacts", true)
    slug = Rubik::Storage::Layout.project_slug(@tmpdir, config)
    absorbed = File.join(storage_root, slug, "sessions")
    FileUtils.mkdir_p(absorbed)
    write_session_file(absorbed, "absorbed_ok_1", "Legit absorbed prompt")

    outside_dir = Dir.mktmpdir("rubik_web_ancestor_outside_")
    (@outside_dirs ||= []) << outside_dir
    outside_sessions = File.join(outside_dir, "sessions")
    FileUtils.mkdir_p(outside_sessions)
    write_session_file(outside_sessions, "ancestor_leak_1", "ancestor-symlink-secret")

    manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir, config: config, snapshot_dir: File.join(@tmpdir, "snapshots_ancestor")
    )
    service = Rubik::Web::HistoryService.new(session_manager: manager, root_dir: @tmpdir, config: config)
    assert_includes service.list_sessions.map { |s| s[:id] }, "absorbed_ok_1"

    FileUtils.rm_rf(File.join(storage_root, slug))
    File.symlink(outside_dir, File.join(storage_root, slug))

    refute_includes service.list_sessions.map { |s| s[:id] }, "ancestor_leak_1"
    refute_includes service.list_sessions.map { |s| s[:last_prompt] }.join("\n"), "ancestor-symlink-secret"
    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.read_transcript("ancestor_leak_1") }
  ensure
    manager&.dispose_all!
  end

  def test_fifo_in_sessions_dir_does_not_block_list_read_or_delete
    Timeout.timeout(5) do
      fifo = File.join(@sessions_dir, "fifo_sess_1.jsonl")
      File.mkfifo(fifo)

      get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }
      assert_equal 200, last_response.status
      refute_includes JSON.parse(last_response.body)["sessions"].map { |s| s["id"] }, "fifo_sess_1"

      get "/sessions/fifo_sess_1/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
      assert_equal 404, last_response.status

      csrf = fetch_csrf_token
      delete "/sessions/fifo_sess_1", {}, json_headers(csrf)
      assert_equal 404, last_response.status
      assert File.exist?(fifo)
    end
  end

  def test_descriptor_swap_between_find_and_open_rejects_outside_content
    outside = create_outside_transcript("swap-after-find-secret")
    write_persisted_session("swap_after_find_1", [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Original prompt" } }
                            ])
    service = @app.history_service
    target = File.join(@sessions_dir, "swap_after_find_1.jsonl")
    original_find = service.method(:find_persisted_file)
    service.define_singleton_method(:find_persisted_file) do |id|
      found = original_find.call(id)
      File.delete(target)
      File.symlink(outside, target)
      found
    end

    transcript = service.read_transcript("swap_after_find_1")
    assert_empty transcript[:messages]
    refute_includes transcript.inspect, "swap-after-find-secret"

    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) { service.delete_session("swap_after_find_1") }
    assert File.exist?(outside)
    assert_includes File.read(outside), "swap-after-find-secret"
  end

  def test_activate_reattaches_live_parked_session_intact
    parked = @session_manager.create(id: "parked_live_1")
    parked.load_history!([{ role: "user", content: "Parked live prompt" }])
    parked.buffer_manager.write("staged.txt", "staged by parked\n")
    parked.subagent_supervisor.define_singleton_method(:list) { [Struct.new(:state).new("running")] }
    broadcaster = parked.broadcaster
    event_bus = parked.event_bus
    buffer_manager = parked.buffer_manager

    csrf = fetch_csrf_token
    post "/sessions/#{parked.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal parked.id, body["session_id"]
    assert_equal true, body["activated"]
    assert_equal true, body["reattached"]
    assert_equal 1, body["status"]["running_subagents"]
    assert_same parked, @session_manager.default_session
    assert_same broadcaster, parked.broadcaster
    assert_same event_bus, parked.event_bus
    assert_same buffer_manager, parked.buffer_manager
    assert_includes parked.buffer_manager.dirty_files.keys, "staged.txt"
    assert_equal 1, parked.conversation_history.size
    assert_equal "Parked live prompt", parked.conversation_history.first[:content]
    refute_predicate parked, :disposed?
    refute_predicate @session, :disposed?
  end

  def test_activate_default_session_is_idempotent
    csrf = fetch_csrf_token
    size = @session_manager.size

    post "/sessions/#{@session.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal @session.id, body["session_id"]
    assert_equal true, body["activated"]
    assert_equal true, body["reattached"]
    assert_same @session, @session_manager.default_session
    assert_equal size, @session_manager.size
  end

  def test_activate_persisted_unknown_and_disposed_sessions
    csrf = fetch_csrf_token
    before_size = @session_manager.size
    post "/sessions/past_sess_42/activate", JSON.generate({}), json_headers(csrf)
    assert_equal 404, last_response.status
    assert_same @session, @session_manager.default_session
    assert_equal before_size, @session_manager.size

    post "/sessions/ghost_sess/activate", JSON.generate({}), json_headers(csrf)
    assert_equal 404, last_response.status
    assert_same @session, @session_manager.default_session

    disposed = @session_manager.create(id: "disposed_activate_1")
    disposed.dispose!
    post "/sessions/#{disposed.id}/activate", JSON.generate({}), json_headers(csrf)
    assert_equal 410, last_response.status
    assert_same @session, @session_manager.default_session
  end

  def test_activate_blocked_while_turn_active
    parked = @session_manager.create(id: "parked_turn_conflict")
    @session.instance_variable_set(:@turn_active, true)
    csrf = fetch_csrf_token

    post "/sessions/#{parked.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 409, last_response.status
    assert_same @session, @session_manager.default_session
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_activate_requires_csrf
    post "/sessions/#{@session.id}/activate", JSON.generate({}), { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }

    assert_equal 403, last_response.status
    assert_same @session, @session_manager.default_session
  end

  def test_list_sessions_exposes_live_status_and_persisted_distinction
    parked = @session_manager.create(id: "parked_status_1")
    parked.subagent_supervisor.define_singleton_method(:list) { [Struct.new(:state).new("running")] }

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    sessions = JSON.parse(last_response.body)["sessions"]
    live = sessions.find { |s| s["id"] == parked.id }
    persisted = sessions.find { |s| s["id"] == "past_sess_42" }
    assert_equal true, live["live"]
    assert_equal 1, live["status"]["running_subagents"]
    assert_equal 0, live["status"]["running_tasks"]
    assert_equal 0, live["status"]["pending_approvals"]
    assert_equal false, persisted["live"]
    assert_nil persisted["status"]
  end

  def test_list_sessions_does_not_count_disposed_registered_session_as_live
    parked = @session_manager.create(id: "parked_disposed_list_1")
    write_persisted_session(parked.id, [
                              { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => "Disposed live prompt" } }
                            ])
    parked.dispose!

    get "/sessions", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    entry = JSON.parse(last_response.body)["sessions"].find { |s| s["id"] == parked.id }
    refute_nil entry, "Persisted record should remain listed"
    assert_equal false, entry["live"]
    assert_equal false, entry["active"]
    assert_nil entry["status"]
  end

  def test_activate_rejects_fresh_copy_from_activate
    parked = @session_manager.create(id: "parked_fresh_stub_1")
    @session_manager.define_singleton_method(:activate) do |id, **kwargs|
      raise "unexpected arguments" unless id == parked.id && kwargs == { create_if_missing: false }

      [parked, true]
    end

    csrf = fetch_csrf_token
    post "/sessions/#{parked.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 410, last_response.status
    assert_same @session, @session_manager.default_session
  end

  def test_activate_delete_race_does_not_boot_fresh_copy
    parked = @session_manager.create(id: "parked_delete_race_1")
    manager = @session_manager
    original_lookup = manager.method(:[])
    original_delete = manager.method(:delete)
    lookups = 0
    manager.define_singleton_method(:[]) do |id|
      result = original_lookup.call(id)
      if id.to_s == parked.id
        lookups += 1
        if lookups == 2
          original_delete.call(parked.id)
          result = original_lookup.call(id)
        end
      end
      result
    end

    csrf = fetch_csrf_token
    size_before = manager.size
    post "/sessions/#{parked.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 404, last_response.status
    assert_same @session, manager.default_session
    assert_equal size_before - 1, manager.size
    refute_includes manager.ids, parked.id
  end

  def test_activate_dispose_race_does_not_boot_fresh_copy
    parked = @session_manager.create(id: "parked_dispose_race_1")
    manager = @session_manager
    original_lookup = manager.method(:[])
    lookups = 0
    manager.define_singleton_method(:[]) do |id|
      result = original_lookup.call(id)
      if id.to_s == parked.id
        lookups += 1
        parked.dispose! if lookups == 2
      end
      result
    end

    csrf = fetch_csrf_token
    size_before = manager.size
    post "/sessions/#{parked.id}/activate", JSON.generate({}), json_headers(csrf)

    assert_equal 410, last_response.status
    assert_same @session, manager.default_session
    assert_equal size_before, manager.size
    assert_predicate parked, :disposed?
  end

  def test_manager_activate_create_if_missing_false_raises_without_booting
    assert_raises(Rubik::Web::HistoryService::SessionNotFoundError) do
      @session_manager.activate("ghost_manager_1", create_if_missing: false)
    end
    assert_equal 1, @session_manager.size

    disposed = @session_manager.create(id: "disposed_manager_1")
    disposed.dispose!
    assert_raises(Rubik::Web::Session::DisposedError) do
      @session_manager.activate(disposed.id, create_if_missing: false)
    end
    assert_equal 2, @session_manager.size
    assert_same @session, @session_manager.default_session
  end

  def test_manager_activate_rejects_target_disposed_before_final_lock
    parked = @session_manager.create(id: "parked_late_dispose_1")
    current = @session_manager.default_session
    status_calls = 0
    original_status = current.method(:status)
    current.define_singleton_method(:status) do
      status_calls += 1
      parked.dispose! if status_calls == 2
      original_status.call
    end

    assert_raises(Rubik::Web::Session::DisposedError) { @session_manager.activate(parked.id) }
    assert_same current, @session_manager.default_session
    assert_predicate parked, :disposed?
  end

  def test_manager_activate_drops_fresh_copy_disposed_before_final_lock
    current = @session_manager.default_session
    status_calls = 0
    original_status = current.method(:status)
    created = nil
    current.define_singleton_method(:status) do
      status_calls += 1
      created&.dispose! if status_calls == 2
      original_status.call
    end
    original_create = @session_manager.method(:create)
    @session_manager.define_singleton_method(:create) do |**kwargs|
      created = original_create.call(**kwargs)
    end

    assert_raises(Rubik::Web::Session::DisposedError) { @session_manager.activate("orphan_final_lock_1") }
    assert_same current, @session_manager.default_session
    assert_nil @session_manager["orphan_final_lock_1"]
    assert_equal 1, @session_manager.size
    assert_predicate created, :disposed?
  end

  def test_history_partial_dispatches_activate_for_live_and_resume_for_persisted
    parked = @session_manager.create(id: "parked_partial_1")
    parked.load_history!([{ role: "user", content: "Parked partial prompt" }])

    get "/sessions/#{@session.id}/partials/history", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    live_button = resume_button_for(last_response.body, parked.id)
    persisted_button = resume_button_for(last_response.body, "past_sess_42")
    refute_nil live_button
    refute_nil persisted_button
    assert_includes live_button, 'hx-post="/sessions/active_sess_1/partials/history/parked_partial_1/activate"'
    assert_includes live_button, 'data-confirm-switch="true"'
    assert_includes persisted_button, 'hx-post="/sessions/active_sess_1/partials/history/past_sess_42/resume"'
    assert_includes persisted_button, 'data-confirm-switch="true"'

    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/partials/history/#{parked.id}/activate", {}, json_headers(csrf)
    assert_equal 200, last_response.status
    assert_equal "/sessions/#{parked.id}", last_response.headers["hx-redirect"]
    assert_same parked, @session_manager.default_session
    assert_equal 1, parked.conversation_history.size
    refute_predicate @session, :disposed?

    post "/sessions/#{parked.id}/partials/history/past_sess_42/resume", {}, json_headers(csrf)
    assert_equal 200, last_response.status
    redirect = last_response.headers["hx-redirect"]
    assert_match %r{\A/sessions/[a-zA-Z0-9_-]+\z}, redirect
    refute_equal "/sessions/past_sess_42", redirect
    assert_equal redirect, "/sessions/#{@session_manager.default_session.id}"
    assert_equal 2, @session_manager.default_session.conversation_history.size
  end

  def test_partial_activate_reports_csrf_conflict_and_not_found
    parked = @session_manager.create(id: "parked_partial_err")
    post "/sessions/#{@session.id}/partials/history/#{parked.id}/activate", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 403, last_response.status

    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/partials/history/past_sess_42/activate", {}, json_headers(csrf)
    assert_equal 404, last_response.status
    assert_same @session, @session_manager.default_session

    post "/sessions/#{@session.id}/partials/history/ghost_partial_id/activate", {}, json_headers(csrf)
    assert_equal 404, last_response.status
    assert_equal "error", JSON.parse(last_response.headers["hx-trigger"]).dig("rubik:toast", "kind")

    @session.instance_variable_set(:@turn_active, true)
    post "/sessions/#{@session.id}/partials/history/#{parked.id}/activate", {}, json_headers(csrf)
    assert_equal 409, last_response.status
    assert_same @session, @session_manager.default_session
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  private

  def resume_button_for(body, session_id)
    tail = body.split("data-session-id=\"#{session_id}\"", 2).last
    tail&.[](%r{<button[^>]*history-resume[^>]*>Resume</button>}m)
  end

  def write_session_file(dir, session_id, prompt)
    path = File.join(dir, "#{session_id}.jsonl")
    File.open(path, "w") do |f|
      f.puts(JSON.generate(
               { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => prompt } }
             ))
    end
  end

  def json_headers(csrf)
    { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf }
  end

  def write_persisted_session(session_id, events)
    path = File.join(@sessions_dir, "#{session_id}.jsonl")
    File.open(path, "w") do |f|
      events.each { |ev| f.puts(JSON.generate(ev)) }
    end
  end

  def create_outside_transcript(secret)
    outside_dir = Dir.mktmpdir("rubik_web_outside_")
    @outside_dirs ||= []
    @outside_dirs << outside_dir
    path = File.join(outside_dir, "outside_secret.jsonl")
    File.open(path, "w") do |f|
      f.puts(JSON.generate(
               { "ts" => "2026-01-01T10:00:00Z", "type" => "user_turn", "payload" => { "role" => "user", "content" => secret } }
             ))
    end
    path
  end
end
