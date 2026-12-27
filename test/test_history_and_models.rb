# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "tmpdir"

class TestHistoryAndModels < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik_web_history_")
    @sessions_dir = File.join(@tmpdir, "sessions")
    FileUtils.mkdir_p(@sessions_dir)

    @config = Rubik::Config.new(root_dir: @tmpdir)
    @config.set("models.default", {
                  "provider" => "openai",
                  "name" => "gpt-4o",
                  "api_key" => "sk-super-secret-default-key",
                  "token" => "tok-secret-123"
                })
    @config.set("models.fast", {
                  "provider" => "anthropic",
                  "name" => "claude-haiku",
                  "secret" => "sec-fast-secret"
                })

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

  def test_rejects_path_traversal_and_missing_transcript
    get "/sessions/..%2Fetc%2Fpasswd/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 400, last_response.status

    get "/sessions/nonexistent_sess/transcript", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_resumes_persisted_session_into_active_session
    csrf = fetch_csrf_token
    post "/sessions/past_sess_42/resume",
         JSON.generate(target_session_id: @session.id),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => csrf
         }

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

  def json_headers(csrf)
    { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf }
  end

  def test_lists_models_with_allowlist_and_never_leaks_secrets
    get "/sessions/#{@session.id}/models", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    raw = last_response.body
    refute_includes raw, "sk-super-secret-default-key"
    refute_includes raw, "tok-secret-123"
    refute_includes raw, "sec-fast-secret"
    refute_includes raw, "api_key"

    body = JSON.parse(raw)
    assert_equal "default", body["active_role"]
    assert_equal "gpt-4o", body["active_model"]

    default_entry = body["models"].find { |m| m["role"] == "default" }
    assert_equal ["name", "provider", "role"], default_entry.keys.sort
    assert_equal "openai", default_entry["provider"]
    assert_equal "gpt-4o", default_entry["name"]
  end

  def test_switches_model_and_role
    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/model",
         JSON.generate(role: "fast", model: "claude-haiku"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => csrf
         }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "fast", body["active_role"]
    assert_equal "claude-haiku", body["active_model"]
    assert_equal "fast", @session.active_role
    assert_equal "claude-haiku", @session.active_model
  end

  def test_model_switch_validation_not_found_and_csrf
    csrf = fetch_csrf_token

    post "/sessions/#{@session.id}/model",
         JSON.generate({}),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => csrf
         }
    assert_equal 400, last_response.status

    post "/sessions/unknown_sess/model",
         JSON.generate(model: "gpt-4o"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => csrf
         }
    assert_equal 404, last_response.status

    post "/sessions/#{@session.id}/model",
         JSON.generate(model: "gpt-4o"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json"
         }
    assert_equal 403, last_response.status
  end

  def test_model_switch_rejects_unknown_role_with_actionable_error
    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/model",
         JSON.generate(role: "nonexistent"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => csrf
         }
    assert_equal 400, last_response.status
    error_msg = JSON.parse(last_response.body)["error"]
    assert_includes error_msg, "nonexistent"
    assert_includes error_msg, "default"
    assert_includes error_msg, "fast"
  end

  private

  def write_persisted_session(session_id, events)
    path = File.join(@sessions_dir, "#{session_id}.jsonl")
    File.open(path, "w") do |f|
      events.each { |ev| f.puts(JSON.generate(ev)) }
    end
  end

  def fetch_csrf_token
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    match = last_response.body.match(/<meta name="csrf-token" content="([^"]+)"/)
    raise "CSRF token meta tag not found" unless match

    match[1]
  end
end
