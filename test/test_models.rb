# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "tmpdir"

class TestModels < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik_web_models_")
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
    @app = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager&.dispose_all!
    FileUtils.rm_rf(@tmpdir) if @tmpdir
  end

  attr_reader :app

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
         json_headers(csrf)

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "fast", body["active_role"]
    assert_equal "claude-haiku", body["active_model"]
    assert_equal "fast", @session.active_role
    assert_equal "claude-haiku", @session.active_model
  end

  def test_model_switch_validation_not_found_and_csrf
    csrf = fetch_csrf_token

    post "/sessions/#{@session.id}/model", JSON.generate({}), json_headers(csrf)
    assert_equal 400, last_response.status

    post "/sessions/unknown_sess/model", JSON.generate(model: "gpt-4o"), json_headers(csrf)
    assert_equal 404, last_response.status

    post "/sessions/#{@session.id}/model",
         JSON.generate(model: "gpt-4o"),
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }
    assert_equal 403, last_response.status
  end

  def test_model_switch_returns_400_for_malformed_json
    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/model", "{not valid json", json_headers(csrf)

    assert_equal 400, last_response.status
  end

  def test_model_switch_rejects_unknown_role_with_actionable_error
    csrf = fetch_csrf_token
    post "/sessions/#{@session.id}/model", JSON.generate(role: "nonexistent"), json_headers(csrf)

    assert_equal 400, last_response.status
    error_msg = JSON.parse(last_response.body)["error"]
    assert_includes error_msg, "nonexistent"
    assert_includes error_msg, "default"
    assert_includes error_msg, "fast"
  end

  def test_set_model_bang_accepts_allowlisted_models
    result = @session.set_model!(model: "gpt-4o")
    assert_equal({ model: "gpt-4o", role: "default" }, result)

    result = @session.set_model!(role: "fast")
    assert_equal({ model: "claude-haiku", role: "fast" }, result)

    result = @session.set_model!(model: "claude-haiku", role: "fast")
    assert_equal({ model: "claude-haiku", role: "fast" }, result)

    result = @session.set_model!(model: "openai/gpt-4o")
    assert_equal "openai/gpt-4o", result[:model]
    assert_equal "default", result[:role]
  end

  def test_set_model_bang_noop_without_arguments
    before_model = @session.active_model
    before_role = @session.active_role

    result = @session.set_model!
    if before_model.nil?
      assert_nil result[:model]
    else
      assert_equal before_model, result[:model]
    end
    assert_equal before_role, result[:role]
  end

  def test_set_model_bang_rejects_unknown_model
    error = assert_raises(ArgumentError) { @session.set_model!(model: "not-a-real-model") }
    assert_includes error.message, "not-a-real-model"
    assert_includes error.message, "gpt-4o"
    assert_nil @session.active_model
  end

  def test_set_model_bang_rejects_mismatched_role_model_pair
    error = assert_raises(ArgumentError) { @session.set_model!(model: "gpt-4o", role: "fast") }
    assert_includes error.message, "gpt-4o"
    assert_includes error.message, "fast"
    assert_nil @session.active_model
    assert_equal "default", @session.active_role
  end

  def test_set_model_bang_rejects_unknown_role
    assert_raises(ArgumentError) { @session.set_model!(role: "nonexistent") }
    assert_equal "default", @session.active_role
  end

  def test_set_model_bang_rejects_empty_model_and_role
    assert_raises(ArgumentError) { @session.set_model!(model: "") }
    assert_raises(ArgumentError) { @session.set_model!(model: "  ") }
    assert_raises(ArgumentError) { @session.set_model!(role: "") }
    assert_nil @session.active_model
    assert_equal "default", @session.active_role
  end

  def test_model_switch_endpoint_rejects_unknown_mismatched_and_empty
    csrf = fetch_csrf_token

    post "/sessions/#{@session.id}/model", JSON.generate(model: "xyz-unknown"), json_headers(csrf)
    assert_equal 400, last_response.status
    assert_includes JSON.parse(last_response.body)["error"], "xyz-unknown"

    post "/sessions/#{@session.id}/model", JSON.generate(role: "fast", model: "gpt-4o"), json_headers(csrf)
    assert_equal 400, last_response.status
    error_msg = JSON.parse(last_response.body)["error"]
    assert_includes error_msg, "gpt-4o"
    assert_includes error_msg, "fast"

    post "/sessions/#{@session.id}/model", JSON.generate(model: ""), json_headers(csrf)
    assert_equal 400, last_response.status

    assert_equal "default", @session.active_role
    assert_nil @session.active_model
  end

  private

  def json_headers(csrf)
    { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf }
  end
end
