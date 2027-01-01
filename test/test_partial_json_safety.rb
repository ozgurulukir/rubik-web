# frozen_string_literal: true

require "cgi"
require "fileutils"
require "json"
require "minitest/mock"
require "tmpdir"
require_relative "test_helper"

# Regression coverage for untrusted upstream payloads reaching partial
# presenters: NUL bytes in tool paths, non-finite floats, and nesting beyond
# JSON's default 100-level generator limit must never turn into HTTP 500.
class TestPartialJsonSafety < Minitest::Test
  include Rack::Test::Methods

  HOST_ENV = { "HTTP_HOST" => "127.0.0.1" }.freeze

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-json-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-json-home-")
    @sessions_dir = Dir.mktmpdir("rubik-web-json-sessions-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-json-snap-")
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

  def test_tool_card_partial_scrubs_nul_bytes_in_path_argument
    headers = csrf_headers.merge("CONTENT_TYPE" => "application/json")

    post "/sessions/#{@session.id}/partials/tool_card", JSON.generate(
      tool_call_id: "call_nul",
      name: "read_file",
      arguments: { "path" => "lib/a\u0000b.rb" }
    ), headers

    assert_equal 200, last_response.status
    refute_includes last_response.body, "\0"
    assert_includes last_response.body, "ab.rb"
    assert_includes last_response.body, "Reading"

    post "/sessions/#{@session.id}/partials/tool_card", JSON.generate(
      tool_call_id: "call_nul_raw",
      name: "read_file",
      arguments: "lib/a\u0000b.rb"
    ), headers

    assert_equal 200, last_response.status
    refute_includes last_response.body, "\0"
    assert_includes last_response.body, "ab.rb"

    # Invalid UTF-8 bytes must not crash scrubbing or ERB rendering.
    bad_path = "lib/a\u0000b.rb".b.force_encoding(Encoding::UTF_8)
    assert_equal "ab.rb", File.basename(Rubik::Web::PartialPresenters::Timeline.extract_tool_preview("path" => bad_path))
  end

  # HTTP JSON bodies deeper than 100 levels are rejected by Roda's json_parser
  # with 400; upstream Ruby/tool payloads reach the presenter directly.
  def test_timeline_presenter_survives_deeply_nested_output
    deep = { "leaf" => "ok" }
    120.times { deep = { "nested" => deep } }

    locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(
      { name: "bash", is_result: true, output: deep }
    )

    parsed = JSON.parse(locals[:output_text])
    assert_kind_of Hash, parsed
    assert_includes parsed.to_s, Rubik::Web::PayloadSanitizer::DEPTH_MARKER
  end

  def test_timeline_presenter_replaces_non_finite_floats_in_json
    locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(
      {
        name: "read_file",
        is_result: true,
        output: {
          "score" => Float::NAN,
          "positive" => Float::INFINITY,
          "negative" => -Float::INFINITY,
          "valid" => 1.5,
          secret: "sk-ant-api03-#{'s' * 30}"
        }
      }
    )

    parsed = JSON.parse(locals[:output_text])
    assert_nil parsed["score"]
    assert_nil parsed["positive"]
    assert_nil parsed["negative"]
    assert_equal 1.5, parsed["valid"]
    refute_includes locals[:output_text], "sk-ant-api03-"
  end

  def test_subagents_partial_survives_deeply_nested_and_non_finite_payload
    deep = { "leaf" => "ok" }
    120.times { deep = { "nested" => deep } }
    @session.subagent_tracker.record(
      "unit_state_changed",
      {
        id: "agent_deep",
        status: "running",
        score: Float::NAN,
        payload: deep
      }
    )

    get "/sessions/#{@session.id}/partials/subagents?selected=agent_deep", {}, HOST_ENV

    assert_equal 200, last_response.status
    parsed = JSON.parse(unescape_pre(last_response.body, "tool-pre"))
    assert_kind_of Hash, parsed
    assert_nil parsed["score"]
    assert_includes parsed["payload"].to_s, Rubik::Web::PayloadSanitizer::DEPTH_MARKER
  end

  def test_subagents_format_operation_bounds_deep_hash_and_non_finite_values
    deep = { "score" => Float::INFINITY }
    120.times { deep = { "nested" => deep } }

    text = Rubik::Web::PartialPresenters::Subagents.format_operation(deep)

    assert_kind_of String, text
    assert_operator text.length, :<=, 120
    assert_includes text, '{"nested":'

    assert_equal '{"score":null}', Rubik::Web::PartialPresenters::Subagents.format_operation("score" => Float::NAN)
  end

  def test_approval_card_partial_survives_nan_and_deep_details
    deep = { "leaf" => "ok" }
    120.times { deep = { "nested" => deep } }
    details = { "score" => Float::NAN, "infinity" => -Float::INFINITY, "deep" => deep }
    thread = Thread.new do
      @session.approval_broker.request(kind: "approval", title: "Allow?", details: details, timeout: 5)
    end
    wait_until { @session.approval_broker.pending.any? }
    entry = @session.approval_broker.pending.first

    get "/sessions/#{@session.id}/partials/approvals/#{entry[:id]}", {}, HOST_ENV

    assert_equal 200, last_response.status
    parsed = JSON.parse(unescape_pre(last_response.body, "tool-pre approval-details"))
    assert_nil parsed["score"]
    assert_nil parsed["infinity"]
    assert_includes parsed["deep"].to_s, Rubik::Web::PayloadSanitizer::DEPTH_MARKER
  ensure
    thread&.kill
    thread&.join
  end

  def test_json_safe_breaks_cycles_and_generates_valid_json
    cyclic = { "ok" => "visible" }
    cyclic["self"] = cyclic

    parsed = JSON.parse(Rubik::Web::PayloadSanitizer.json_safe(cyclic, pretty: true))

    assert_equal "visible", parsed["ok"]
    assert_equal Rubik::Web::PayloadSanitizer::CYCLE_MARKER, parsed["self"]
  end

  def test_json_safe_handles_invalid_utf8_keys_and_values
    bad_key = "a\xFF".dup.force_encoding(Encoding::UTF_8)
    bad_secret_key = "apiKey\xFF".dup.force_encoding(Encoding::UTF_8)
    bad_value = "v\xFF".b

    parsed = JSON.parse(
      Rubik::Web::PayloadSanitizer.json_safe(
        { bad_key => 1, bad_secret_key => "hidden", "ok" => bad_value, "apiKey" => bad_value }
      )
    )

    assert_equal 1, parsed["a\uFFFD"]
    assert_equal "v\uFFFD", parsed["ok"]
    refute_includes parsed.keys, "apiKey\uFFFD"
    refute_includes parsed.keys, "apiKey"
  end

  def test_sanitize_handles_invalid_utf8_keys_and_cyclic_payloads
    bad_key = "a\xFF".dup.force_encoding(Encoding::UTF_8)
    cyclic = { bad_key => "visible", "nested" => [] }
    cyclic["nested"] << cyclic
    cyclic["self"] = cyclic

    sanitized = Rubik::Web::PayloadSanitizer.sanitize(cyclic)

    assert_equal "visible", sanitized["a\uFFFD"]
    assert_equal Rubik::Web::PayloadSanitizer::CYCLE_MARKER, sanitized["self"]
    assert_equal [Rubik::Web::PayloadSanitizer::CYCLE_MARKER], sanitized["nested"]

    locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(
      { name: "bash", is_result: true, output: cyclic }
    )
    assert_includes locals[:output_text], Rubik::Web::PayloadSanitizer::CYCLE_MARKER
  end

  def test_json_safe_bounds_shared_dag_with_node_budget
    shared = { "v" => 1 }
    20.times { shared = { "a" => shared, "b" => shared } }

    json = Rubik::Web::PayloadSanitizer.json_safe(shared)
    sanitized = Rubik::Web::PayloadSanitizer.sanitize(shared)

    assert_includes json, Rubik::Web::PayloadSanitizer::TRUNCATION_MARKER
    assert_operator json.bytesize, :<, 250_000
    assert_includes sanitized.to_s, Rubik::Web::PayloadSanitizer::TRUNCATION_MARKER
    parsed = JSON.parse(json)
    assert_kind_of Hash, parsed
  end

  def test_json_safe_fallback_preserves_top_level_shape
    original_generate = JSON.method(:generate)
    stub = lambda do |*args|
      raise JSON::GeneratorError, "injected failure" if args.first.to_s.include?("__inject__")

      original_generate.call(*args)
    end

    JSON.stub(:generate, stub) do
      assert_equal "[]", Rubik::Web::PayloadSanitizer.json_safe([1, "__inject__"])
      assert_equal "{}", Rubik::Web::PayloadSanitizer.json_safe({ "a" => 1, "__inject__" => true })
      assert_equal "null", Rubik::Web::PayloadSanitizer.json_safe("__inject__")
    end
  end

  def test_broadcaster_format_sse_handles_nan_deep_and_bad_encoding_payloads
    deep = { "score" => Float::NAN }
    120.times { deep = { "nested" => deep } }
    bad_event = "step\xFF\r\ninjected".dup.force_encoding(Encoding::UTF_8)

    sse = Rubik::Web::Broadcaster.format_sse(
      bad_event,
      { "payload" => deep, "ok" => "v\xFF".b, "apiKey" => "hidden" }
    )

    match = sse.match(/\Aevent: ([^\r\n]*)\ndata: (.*)\n\n\z/m)
    refute_nil match, "Expected well-formed SSE frame"
    assert_equal "step\uFFFDinjected", match[1]
    parsed = JSON.parse(match[2])
    assert_equal "v\uFFFD", parsed["ok"]
    refute parsed.key?("apiKey")
    assert_includes parsed["payload"].to_s, Rubik::Web::PayloadSanitizer::DEPTH_MARKER
  end

  private

  def csrf_headers
    HOST_ENV.merge("HTTP_X_CSRF_TOKEN" => fetch_csrf_token)
  end

  def unescape_pre(html, css_class)
    match = html.match(%r{<pre class="#{Regexp.escape(css_class)}">(.*?)</pre>}m)
    refute_nil match, "Expected <pre class=\"#{css_class}\"> in response body"
    CGI.unescapeHTML(match[1])
  end
end
