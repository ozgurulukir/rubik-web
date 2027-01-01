# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/mock"
require "tmpdir"
require_relative "test_helper"

# Issue #74: upstream error messages and hx-trigger toasts must not disclose
# absolute workspace roots, allowed external directories, or home paths.
class TestErrorPathDisclosure < Minitest::Test
  include Rack::Test::Methods

  SECRET = "sk-ant-secretvalue1234567890"

  def setup
    @workspace = Dir.mktmpdir("rubik-web-disclosure-ws")
    @snapshot_dir = Dir.mktmpdir("rubik-web-disclosure-snap")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace)
    @session = @session_manager.create(id: "disclosure-session", root_dir: @workspace, snapshot_dir: @snapshot_dir)
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace)
    FileUtils.rm_rf(@snapshot_dir)
  end

  def app
    @app_class
  end

  def post_json(path, body = {})
    post path, JSON.generate(body), {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => fetch_csrf_token
    }
  end

  def assert_no_path_disclosure(text)
    refute_includes text, @workspace
    refute_includes text, @snapshot_dir
    refute_includes text, ENV.fetch("HOME", "/nonexistent-home")
    refute_match(%r{/tmp/}, text)
  end

  def test_redact_error_message_scrubs_absolute_paths_and_preserves_relative_paths
    sanitizer = Rubik::Web::PayloadSanitizer
    raw = "Cannot read /tmp/d2027-abc/ws, #{Dir.home}/.rubik/config, " \
          "C:\\Users\\dev\\ws\\file.txt, or ~/.rubik/config; relative a/b.txt and " \
          "https://example.com/api/v1 are fine\nSECOND LINE Bearer #{SECRET}"

    result = sanitizer.redact_error_message(RuntimeError.new(raw))

    assert_includes result, "[path], [path], [path], or [path]"
    assert_includes result, "relative a/b.txt"
    assert_includes result, "https://example.com/api/v1"
    refute_includes result, "SECOND LINE"
    refute_includes result, SECRET
    assert_no_path_disclosure(result)
    assert_operator result.length, :<=, 300
  end

  def test_error_message_for_genericizes_path_errors
    sanitizer = Rubik::Web::PayloadSanitizer
    upstream = Rubik::Buffer::InvalidPathError.new(
      "Path traversal attempt blocked: '../../etc/passwd'. Not within primary root, " \
      "or external allowed dirs: #{@workspace}"
    )

    assert_equal "Invalid path", sanitizer.error_message_for(upstream)
    assert_equal "Invalid path", sanitizer.error_message_for(ArgumentError.new("Invalid path '#{@workspace}/a'"))
    assert_equal "Invalid path", sanitizer.error_message_for(ArgumentError.new("Invalid path")) # idempotent

    plain = sanitizer.error_message_for(ArgumentError.new("Cannot read #{@workspace}/models.yml"))
    assert_includes plain, "[path]"
    assert_no_path_disclosure(plain)
  end

  def test_buffer_apply_traversal_genericizes_json_error_and_partial_toast
    post_json "/sessions/#{@session.id}/buffer/apply", { paths: ["../../etc/passwd"] }

    assert_equal 422, last_response.status
    assert_equal "Invalid path", JSON.parse(last_response.body)["error"]
    assert_no_path_disclosure(last_response.body)

    post_json "/sessions/#{@session.id}/partials/buffer/apply", { paths: ["../../etc/passwd"] }

    assert_equal 422, last_response.status
    toast = JSON.parse(last_response.headers["hx-trigger"]).fetch("rubik:toast")
    assert_equal "error", toast["kind"]
    assert_equal "Invalid path", toast["message"]
    assert_no_path_disclosure(last_response.headers["hx-trigger"])
  end

  def test_non_path_error_with_absolute_path_is_scrubbed_in_json_and_partial_toast
    leaky_service = Rubik::Web::ModelService.new(@session)
    leaky_service.define_singleton_method(:switch_model) do |**_kwargs|
      raise ArgumentError, "Cannot read model config at #{@workspace}/models.yml Bearer #{SECRET}"
    end

    Rubik::Web::ModelService.stub(:new, leaky_service) do
      post_json "/sessions/#{@session.id}/model", { model: "test-model" }
      assert_equal 400, last_response.status
      error = JSON.parse(last_response.body)["error"]
      assert_includes error, "[path]"
      assert_includes error, Rubik::Redactor::MASK_STRING
      assert_no_path_disclosure(last_response.body)
      refute_includes last_response.body, SECRET

      post_json "/sessions/#{@session.id}/partials/model", { model: "test-model" }
      assert_equal 422, last_response.status
      toast = JSON.parse(last_response.headers["hx-trigger"]).fetch("rubik:toast")
      assert_includes toast["message"], "[path]"
      assert_includes toast["message"], Rubik::Redactor::MASK_STRING
      assert_no_path_disclosure(last_response.headers["hx-trigger"])
      refute_includes last_response.headers["hx-trigger"], SECRET
    end
  end

  def test_file_uris_are_scrubbed_as_whole_tokens
    sanitizer = Rubik::Web::PayloadSanitizer
    raw = "Cannot open file:///tmp/x/report.txt, file:/tmp/y, or file://localhost/tmp/z; " \
          "https://example.com/api/v1 and relative a/b.txt are fine"

    result = sanitizer.redact_paths(raw)

    assert_equal "Cannot open [path], [path], or [path]; " \
                 "https://example.com/api/v1 and relative a/b.txt are fine", result
    assert_no_path_disclosure(result)
    assert_equal "Cannot open [path]", sanitizer.redact_error_message(RuntimeError.new("Cannot open file:///tmp/x/report.txt"))
  end

  def test_goal_failure_scrubs_paths_in_sse_reason_and_transcript
    leaky_reason = "Cannot read #{@workspace}/models.yml Bearer #{SECRET}"
    @session.define_singleton_method(:execute_goal_loop) do |*_args, **_kwargs|
      { ok: false, error: leaky_reason }
    end
    queue = @session.broadcaster.subscribe
    worker = @session.start_goal("Inspect config")
    assert worker.join(5)

    events = []
    loop do
      event = queue.pop(true)
      break if event == Rubik::Web::Broadcaster::CLOSE_SENTINEL

      events << event
    rescue ThreadError
      break
    end

    failed = events.find { |ev| ev[:event] == "goal_failed" }
    turn_error = events.find { |ev| ev[:event] == "turn_error" }
    refute_nil failed
    refute_nil turn_error
    assert_includes failed[:data][:reason], "[path]"
    assert_includes turn_error[:data][:message], "[path]"
    [failed[:data][:reason], turn_error[:data][:message], JSON.generate(@session.conversation_history)].each do |text|
      assert_no_path_disclosure(text)
      refute_includes text, SECRET
    end
    assert_includes @session.conversation_history.last[:content], "[Goal failed:"
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_toast_payload_scrubs_paths_and_bounds_error_text
    helper = Object.new.extend(Rubik::Web::SessionPartialRoutes)
    payload = helper.send(
      :toast_payload,
      "Failed in #{@workspace}/a.txt\nsecond line #{'x' * 400}",
      "error"
    )

    assert_equal "error", payload[:kind]
    assert_includes payload[:message], "[path]"
    refute_includes payload[:message], "second line"
    assert_operator payload[:message].length, :<=, 300
    assert_no_path_disclosure(payload[:message])
  end
end
