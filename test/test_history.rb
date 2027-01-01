# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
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

  def test_activate_resume_makes_persisted_session_the_default
    csrf = fetch_csrf_token
    post "/sessions/past_sess_42/resume", JSON.generate(activate: true), json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["activated"]
    assert_equal "past_sess_42", body["session_id"]
    assert_equal "past_sess_42", @session_manager.default_session.id
    assert_equal 2, @session_manager.default_session.conversation_history.size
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

  private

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
