# frozen_string_literal: true

require "fileutils"
require "minitest/mock"
require "json"
require "stringio"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Canary-secret regression tests for issue #46: secrets planted in assistant
# output, raised errors, and log paths must never surface unredacted in SSE
# payloads, JSON error responses, or captured logs.
class TestRedactionGaps < Minitest::Test
  include Rack::Test::Methods

  CANARY = "sk-ant-secretvalue1234567890"
  MASK = Rubik::Redactor::MASK_STRING

  def setup
    @workspace = Dir.mktmpdir("rubik-web-redact-ws")
    @snapshot_dir = Dir.mktmpdir("rubik-web-redact-snap")
    @file_path = File.join(@workspace, "hello.txt")
    File.write(@file_path, "original\n")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace)
    @session = @session_manager.create(id: "redact-session", root_dir: @workspace, snapshot_dir: @snapshot_dir)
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

  def drain_until(queue, event_name)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      flunk "Timed out waiting for #{event_name}" if remaining <= 0

      event = queue.pop(timeout: remaining)
      return event if event && event[:event] == event_name
    end
  end

  def test_redact_error_message_masks_canary_bounds_and_first_line_only
    error = RuntimeError.new("Authorization: Bearer #{CANARY}\nSECOND_LINE_MARKER_XYZ OPENAI_API_KEY=#{CANARY}")

    redacted = Rubik::Web::PayloadSanitizer.redact_error_message(error)

    refute_includes redacted, CANARY
    refute_includes redacted, "SECOND_LINE_MARKER_XYZ"
    assert_includes redacted, MASK
    assert_operator redacted.length, :<=, 300
  end

  def test_redact_error_message_handles_bad_limit_and_invalid_encoding
    long = Rubik::Web::PayloadSanitizer.redact_error_message(RuntimeError.new("x" * 400), limit: 9999)
    assert_operator long.length, :<=, 300

    assert_equal "abc", Rubik::Web::PayloadSanitizer.redact_error_message(RuntimeError.new("abc"), limit: nil)
    assert_equal "", Rubik::Web::PayloadSanitizer.redact_error_message(RuntimeError.new("abc"), limit: -5)

    invalid = "bad \xFF Bearer #{CANARY}".force_encoding(Encoding::ASCII_8BIT)
    redacted = Rubik::Web::PayloadSanitizer.redact_error_message(invalid)
    assert redacted.valid_encoding?
    refute_includes redacted, CANARY
    assert_includes redacted, MASK
  end

  def test_session_events_sanitize_error_message_redacts_canary
    helper = Object.new.extend(Rubik::Web::SessionEvents)
    error = RuntimeError.new("provider failed OPENAI_API_KEY=#{CANARY}")

    redacted = helper.send(:sanitize_error_message, error)

    refute_includes redacted, CANARY
    assert_includes redacted, MASK
    assert_equal "network down", helper.send(:sanitize_error_message, RuntimeError.new("network down"))
  end

  def test_turn_completed_and_turn_error_redact_canary_and_preserve_plain_text
    plain = @session_manager.create(
      id: "plain-turn", root_dir: @workspace, snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["plain hello world"])
    )
    queue = plain.broadcaster.subscribe
    worker = plain.start_turn("Say hello")
    completed = drain_until(queue, "turn_completed")
    worker.join(2.0)
    assert_equal "plain hello world", completed[:data][:output]
    plain.broadcaster.unsubscribe(queue)

    leaky = @session_manager.create(
      id: "leaky-turn", root_dir: @workspace, snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["result Bearer #{CANARY} done"])
    )
    queue = leaky.broadcaster.subscribe
    worker = leaky.start_turn("Say hello")
    completed = drain_until(queue, "turn_completed")
    worker.join(2.0)
    refute_includes completed[:data][:output], CANARY
    assert_includes completed[:data][:output], MASK
    assert_includes completed[:data][:output], "result"
    assert_includes completed[:data][:output], "done"
    leaky.broadcaster.unsubscribe(queue)

    queue = leaky.broadcaster.subscribe
    leaky.send(:publish_turn_failure, RuntimeError.new("provider failed Bearer #{CANARY}"))
    failed = drain_until(queue, "turn_error")
    refute_includes failed[:data][:message], CANARY
    assert_includes failed[:data][:message], MASK
    leaky.broadcaster.unsubscribe(queue)
  end

  def test_buffer_apply_failure_redacts_canary_in_json_and_sse
    @session.buffer_manager.write("hello.txt", "staged edit\n")
    @session.buffer_manager.define_singleton_method(:apply!) do |_paths, **_kwargs|
      raise Rubik::Buffer::ApplyFailedError.new(
        "Write failed OPENAI_API_KEY=#{CANARY}",
        kind: :io_error, applied: [], conflicts: [], skipped: [], failed: ["hello.txt"]
      )
    end

    queue = @session.broadcaster.subscribe
    post_json "/sessions/redact-session/buffer/apply", { paths: ["hello.txt"] }
    assert_equal 200, last_response.status
    refute_includes last_response.body, CANARY
    assert_includes JSON.parse(last_response.body)["error"], MASK

    event = drain_until(queue, "buffer_updated")
    refute_includes JSON.generate(event[:data]), CANARY
    assert_includes event[:data][:error], MASK
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_buffer_invalid_path_reraises_redacted_argument_error
    service = Rubik::Web::BufferService.new(@session)
    @session.buffer_manager.define_singleton_method(:sanitize_path) do |*_args, **_kwargs|
      raise Rubik::Buffer::InvalidPathError, "bad path Bearer #{CANARY}"
    end

    error = assert_raises(ArgumentError) { service.confine_target("hello.txt") }
    assert_equal "Invalid path", error.message
    refute_includes error.message, CANARY

    error = assert_raises(ArgumentError) { service.apply(paths: ["hello.txt"]) }
    assert_equal "Invalid path", error.message
    refute_includes error.message, CANARY

    error = assert_raises(ArgumentError) { service.discard(paths: ["hello.txt"]) }
    assert_equal "Invalid path", error.message
    refute_includes error.message, CANARY
  end

  def test_buffer_shell_sync_failure_log_redacts_canary
    service = Rubik::Web::BufferService.new(@session)
    captured = []
    Rubik::ShellSync.stub(:call, ->(_shell, _applied) { raise "sync failed Bearer #{CANARY}" }) do
      Rubik::Log.stub(:warn, ->(_subsystem, message) { captured << message }) do
        service.send(:sync_shell, ["hello.txt"])
      end
    end

    assert_equal 1, captured.size
    refute_includes captured[0], CANARY
    assert_includes captured[0], MASK
  end

  def test_app_error_handler_response_and_log_redact_canary
    @session_manager.define_singleton_method(:default_session) do
      raise "boom Bearer #{CANARY}"
    end

    original_stderr = $stderr
    $stderr = StringIO.new
    begin
      get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
      logged = $stderr.string
    ensure
      $stderr = original_stderr
    end

    assert_equal 500, last_response.status
    assert_equal "Internal Server Error", last_response.body
    refute_includes last_response.body, CANARY
    refute_includes logged, CANARY
    assert_includes logged, MASK
  end

  def test_buffer_apply_invalid_path_returns_422_without_canary
    @session.buffer_manager.define_singleton_method(:sanitize_path) do |*_args, **_kwargs|
      raise Rubik::Buffer::InvalidPathError, "bad path Bearer #{CANARY}"
    end

    post_json "/sessions/redact-session/buffer/apply", { paths: ["hello.txt"] }

    assert_equal 422, last_response.status
    refute_includes last_response.body, CANARY
    body = JSON.parse(last_response.body)
    assert_equal "Invalid path", body["error"]
  end

  def test_string_step_event_published_masked
    leaky = @session_manager.create(
      id: "leaky-step", root_dir: @workspace, snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["plain hello world"])
    )
    queue = leaky.broadcaster.subscribe
    worker = leaky.start_turn("Say hello")
    worker.join(2.0)
    leaky.broadcaster.publish(leaky.send(:normalize_step_event, "step Bearer #{CANARY} done"))
    event = drain_until(queue, "step")
    refute_includes event[:data][:value], CANARY
    assert_includes event[:data][:value], MASK
    assert_includes event[:data][:value], "step"
    assert_includes event[:data][:value], "done"
    leaky.broadcaster.unsubscribe(queue)
  end

  def test_normalize_step_and_bus_events_mask_string_values
    helper = Object.new
    helper.instance_variable_set(:@id, "redact-session")
    helper.extend(Rubik::Web::SessionEvents)

    step = helper.send(:normalize_step_event, "Bearer #{CANARY}")
    assert_equal "step", step[:event]
    assert_equal "redact-session", step[:data][:session_id]
    refute_includes step[:data][:value], CANARY
    assert_includes step[:data][:value], MASK

    bus = helper.send(:normalize_bus_event, :some_event, "Bearer #{CANARY}")
    assert_equal "some_event", bus[:event]
    refute_includes bus[:data][:value], CANARY
    assert_includes bus[:data][:value], MASK
  end
end
