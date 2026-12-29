# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "json"

class TestPayloadSanitizer < Minitest::Test
  SECRET = "sk-ant-secretvalue1234567890"

  def test_masks_sensitive_keys_with_string_and_symbol_keys
    payload = {
      "apiKey" => SECRET,
      "api-key" => SECRET,
      "X-API-KEY" => SECRET,
      "credential" => SECRET,
      "private_key" => SECRET,
      "access_key" => SECRET,
      "session_key" => SECRET,
      "cookie" => SECRET,
      "auth" => SECRET,
      "authorization" => SECRET,
      apiKey: SECRET,
      :"api-key" => SECRET,
      credential: SECRET,
      private_key: SECRET,
      access_key: SECRET,
      cookie: SECRET,
      session_key: SECRET,
      auth_token: SECRET
    }

    sanitized = Rubik::Web::PayloadSanitizer.sanitize(payload)

    assert_empty sanitized
    refute_includes JSON.generate(sanitized), SECRET
  end

  def test_masks_sensitive_keys_in_nested_hashes_and_arrays
    payload = {
      "meta" => [{ "nested" => { "apiKey" => SECRET, "ok" => "visible" } }, { credential: SECRET }],
      items: [{ "privateKey" => SECRET, label: "safe" }]
    }

    sanitized = Rubik::Web::PayloadSanitizer.sanitize(payload)
    serialized = JSON.generate(sanitized)

    refute_includes serialized, SECRET
    assert_includes serialized, "visible"
    assert_includes serialized, "safe"
  end

  def test_redacts_secret_shaped_string_values
    payload = { "message" => "Authorization: Bearer #{SECRET}", details: ["apiKey=#{SECRET}"] }

    serialized = JSON.generate(Rubik::Web::PayloadSanitizer.sanitize(payload))

    refute_includes serialized, SECRET
    assert_includes serialized, Rubik::Redactor::MASK_STRING
  end

  def test_preserves_non_sensitive_keys_and_primitives
    payload = { "author" => "Ada", id: 7, active: true, note: nil, "max_steps" => 8 }

    assert_equal payload, Rubik::Web::PayloadSanitizer.sanitize(payload)
  end

  def test_session_events_sanitize_payload_strips_sensitive_keys
    helper = Object.new.extend(Rubik::Web::SessionEvents)
    payload = { "apiKey" => SECRET, "private_key" => SECRET, "message" => "ok" }

    sanitized = helper.send(:sanitize_payload, payload)

    refute_includes JSON.generate(sanitized), SECRET
    assert_equal "ok", sanitized["message"]
  end

  def test_subagent_tracker_record_strips_sensitive_keys
    tracker = Rubik::Web::SubagentTracker.new
    entry = tracker.record(:subagent_completed, { "apiKey" => SECRET, "cookie" => SECRET, message: "done" })

    serialized = JSON.generate(entry)

    refute_includes serialized, SECRET
    assert_includes serialized, "done"
  end

  def test_live_snapshot_truncates_string_keyed_prompt_and_result_and_masks_secrets
    inst = Object.new
    inst.define_singleton_method(:to_h) do
      {
        "id" => 42,
        "prompt" => "P" * (Rubik::Web::SubagentTracker::PROMPT_LIMIT + 100),
        "result" => "R" * (Rubik::Web::SubagentTracker::RESULT_LIMIT + 100),
        "apiKey" => SECRET,
        "credential" => SECRET
      }
    end
    supervisor = Struct.new(:list).new([inst])
    tracker = Rubik::Web::SubagentTracker.new

    live = tracker.live_snapshot(supervisor)
    serialized = JSON.generate(live)

    assert_equal 1, live.size
    assert_equal "42", live[0][:id]
    assert_equal Rubik::Web::SubagentTracker::PROMPT_LIMIT, live[0][:prompt].length
    assert_equal Rubik::Web::SubagentTracker::RESULT_LIMIT, live[0][:result].length
    refute_includes serialized, SECRET
  end

  def test_notice_router_warn_failure_redacts_and_bounds_error_message
    router = Rubik::Web::SubagentNoticeRouter.new(nil)
    padding = "x" * 400
    error = RuntimeError.new("Authorization: Bearer #{SECRET}\nsecond line #{padding}")
    captured = []

    Rubik::Log.stub(:warn, ->(subsystem, message) { captured << [subsystem, message] }) do
      router.send(:warn_failure, "event routing", error)
    end

    assert_equal 1, captured.size
    assert_equal :web, captured[0][0]
    message = captured[0][1]
    refute_includes message, SECRET
    refute_includes message, "second line"
    assert_operator message.length, :<=, "[SubagentNoticeRouter] event routing failed: RuntimeError: ".length + 300
  end

  def test_notice_router_warn_failure_handles_blank_error_message
    router = Rubik::Web::SubagentNoticeRouter.new(nil)
    captured = []

    Rubik::Log.stub(:warn, ->(_subsystem, message) { captured << message }) do
      router.send(:warn_failure, "event routing", RuntimeError.new("\n  "))
    end

    assert_includes captured[0], "RuntimeError: RuntimeError"
  end
end
