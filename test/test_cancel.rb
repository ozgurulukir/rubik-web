# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

class TestTurnCancellation < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-cancel-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["Follow-up ok"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_cancel")
    @rack_app = Rubik::Web::App.build(
      session_manager: @session_manager,
      sse_keepalive_interval: 0.1
    ).freeze.app
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @rack_app
  end

  def fetch_csrf_token
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    match = last_response.body.match(/<meta name="csrf-token" content="([^"]+)">/)
    refute_nil match
    match[1]
  end

  def test_cancel_requires_csrf
    post "/sessions/sess_cancel/cancel",
         "{}",
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }

    assert_equal 403, last_response.status
  end

  def test_cancel_returns_404_for_unknown_session
    token = fetch_csrf_token

    post "/sessions/unknown/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 404, last_response.status
  end

  def test_cancel_when_idle_is_idempotent
    token = fetch_csrf_token

    post "/sessions/sess_cancel/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_cancel", body["session_id"]
    assert_equal false, body["cancelled"]
  end

  def test_cancel_active_turn_emits_turn_cancelled_and_allows_next_turn
    started = Queue.new
    gate = Queue.new
    blocking_provider = ScriptedProvider.new([
                                               lambda do |_messages, _opts|
                                                 started.push(true)
                                                 gate.pop
                                                 "should not finish"
                                               end,
                                               "Recovered cleanly"
                                             ])
    session = @session_manager.create(id: "sess_blocking", provider: blocking_provider)
    token = fetch_csrf_token

    queue = session.broadcaster.subscribe

    post "/sessions/sess_blocking/turns",
         JSON.generate(prompt: "long running task"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }
    assert_equal 202, last_response.status

    started.pop
    assert_predicate session, :turn_active?

    post "/sessions/sess_blocking/cancel",
         "{}",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "sess_blocking", body["session_id"]
    assert_equal true, body["cancelled"]

    deadline = Time.now + 3
    sleep 0.01 while session.turn_active? && Time.now < deadline
    refute_predicate session, :turn_active?

    events = []
    events << queue.pop(true) until queue.empty?
    event_names = events.map { |ev| ev[:event] }

    assert_includes event_names, "turn_started"
    assert_includes event_names, "turn_cancelled"
    refute_includes event_names, "turn_completed"
    refute_includes event_names, "turn_error"

    # Subsequent turn should execute cleanly
    worker = session.start_turn("second task")
    worker.join(5)
    refute_predicate session, :turn_active?

    next_events = []
    next_events << queue.pop(true) until queue.empty?
    assert_includes next_events.map { |ev| ev[:event] }, "turn_completed"
  ensure
    session&.broadcaster&.unsubscribe(queue) if defined?(queue) && queue
  end

  def test_index_renders_stop_button
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="btn-stop"'
  end

  def test_run_turn_resets_cancel_requested_on_completion
    entered = Queue.new
    release = Queue.new
    provider = ScriptedProvider.new([
                                      lambda do |_messages, _opts|
                                        entered.push(true)
                                        release.pop
                                        "done"
                                      end
                                    ])
    session = @session_manager.create(id: "sess_sync_cancel", provider: provider)

    worker = Thread.new { session.run_turn("sync task") }
    entered.pop
    assert_equal true, session.cancel_turn
    assert_predicate session, :cancel_requested?

    release.push(true)
    worker.join(3)
    refute_predicate session, :turn_active?
    refute_predicate session, :cancel_requested?
  end
end
