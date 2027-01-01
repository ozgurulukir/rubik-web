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

  def test_masks_bearer_and_session_id_keys_by_default
    payload = {
      "bearer" => SECRET,
      bearer: SECRET,
      "session_id" => "sess_routing",
      "sessionId" => "sess_camel",
      "session-id" => "sess_dashed",
      session_id: SECRET,
      :sessionId => SECRET,
      :"session-id" => SECRET,
      "SESSION_ID" => "sess_upper",
      "session_label" => "visible"
    }

    sanitized = Rubik::Web::PayloadSanitizer.sanitize(payload)
    assert_equal({ "session_label" => "visible" }, sanitized)
    refute_includes JSON.generate(sanitized), SECRET

    assert Rubik::Web::PayloadSanitizer.sensitive_key?("session_id")
    assert Rubik::Web::PayloadSanitizer.sensitive_key?("sessionId")
    assert Rubik::Web::PayloadSanitizer.sensitive_key?("session-id")
    assert Rubik::Web::PayloadSanitizer.sensitive_key?("SESSION_ID")
    refute Rubik::Web::PayloadSanitizer.sensitive_key?("session_label")
    assert Rubik::Web::PayloadSanitizer.sensitive_key?("bearer")
  end

  def test_session_events_normalize_step_event_strips_nested_session_id_canary
    helper = Object.new
    helper.instance_variable_set(:@id, "own-routing-id")
    helper.extend(Rubik::Web::SessionEvents)
    event = {
      type: "tool_call",
      tool: "http",
      args: { "session_id" => "CANARY_SESSION_ID_71", "sessionId" => "CANARY_CAMEL_71", "ok" => "visible" }
    }

    step = helper.send(:normalize_step_event, event)

    assert_equal "tool_call", step[:event]
    assert_equal "own-routing-id", step[:data][:session_id]
    serialized = JSON.generate(step)
    refute_includes serialized, "CANARY_SESSION_ID_71"
    refute_includes serialized, "CANARY_CAMEL_71"
    assert_includes serialized, "visible"
  end

  def test_approval_entry_summary_and_tool_card_strip_session_id_canary
    broker = Rubik::Web::ApprovalBroker.new
    entry = Rubik::Web::ApprovalBroker::Entry.new(
      id: "a1", kind: "approval", title: "Allow tool",
      details: { "session_id" => "CANARY_APPROVAL_71", "ok" => "visible" },
      options: ["yes"]
    )
    summary = broker.send(:entry_summary, entry)
    refute_includes JSON.generate(summary), "CANARY_APPROVAL_71"
    assert_equal({ "ok" => "visible" }, summary[:details])

    locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(
      { type: "tool_call", name: "http",
        args: { "session_id" => "CANARY_TOOL_CARD_71", "session-id" => "CANARY_DASH_71", "path" => "a.txt" } }
    )
    serialized = JSON.generate(locals)
    refute_includes serialized, "CANARY_TOOL_CARD_71"
    refute_includes serialized, "CANARY_DASH_71"
    assert_includes serialized, "a.txt"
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
