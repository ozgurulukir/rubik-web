# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

# Chunk-streaming provider for cooperative cancellation coverage: the
# first stream_chat call yields many slow chunks (the loop observes the
# cancellation token between chunks), later calls answer instantly so a
# follow-up turn can prove the session recovered.
class SlowStreamProvider < Rubik::LLM::BaseProvider
  def initialize(started:, chunks: 500, delay: 0.01)
    super()
    @started = started
    @chunks = chunks
    @delay = delay
    @calls = 0
    @mutex = Mutex.new
  end

  def stream_chat(messages, opts = {}, &block)
    return enum_for(:stream_chat, messages, opts) unless block

    call_number = @mutex.synchronize { @calls += 1 }
    if call_number > 1
      block.call(Rubik::LLM::Chunk.new(text_delta: "Recovered cleanly", done: false))
      block.call(Rubik::LLM::Chunk.new(done: true))
      return Rubik::LLM::Response.new(text: "Recovered cleanly", streamed: true)
    end

    signalled = false
    @chunks.times do |i|
      unless signalled
        signalled = true
        @started.push(true)
      end
      sleep @delay
      block.call(Rubik::LLM::Chunk.new(text_delta: "word#{i} ", done: false))
    end
    Rubik::LLM::Response.new(text: "finished", streamed: true)
  end
end

# Recording stand-in for the session subagent supervisor: cancel_turn only
# touches #cancel_owned on it, and session disposal calls #shutdown_all via
# the on_dispose hook registered at boot.
class RecordingSubagentSupervisor
  attr_reader :cancel_owned_calls

  def initialize
    @cancel_owned_calls = []
    @mutex = Mutex.new
  end

  def cancel_owned(token, timeout:)
    @mutex.synchronize { @cancel_owned_calls << { token: token, timeout: timeout } }
    nil
  end

  def shutdown_all
    nil
  end
end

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
    slow_provider = SlowStreamProvider.new(started: started)
    session = @session_manager.create(id: "sess_blocking", provider: slow_provider)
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

    assert_equal true, started.pop(timeout: 2)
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
    assert_equal 1, event_names.count("turn_cancelled")
    refute_includes event_names, "turn_completed"
    refute_includes event_names, "turn_error"

    cancelled_event = events.find { |ev| ev[:event] == "turn_cancelled" }
    assert_equal "Turn cancelled by user", cancelled_event[:data][:reason]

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

  def test_cancel_turn_stops_owned_subagents_through_supervisor
    started = Queue.new
    slow_provider = SlowStreamProvider.new(started: started)
    session = @session_manager.create(id: "sess_cancel_owned", provider: slow_provider)
    supervisor = RecordingSubagentSupervisor.new
    session.instance_variable_set(:@subagent_supervisor, supervisor)

    worker = session.start_turn("long running task")
    assert_equal true, started.pop(timeout: 2)

    assert_equal true, session.cancel_turn

    worker.join(5)
    refute_predicate worker, :alive?
    assert_equal 1, supervisor.cancel_owned_calls.size

    call = supervisor.cancel_owned_calls.first
    assert_predicate call[:token], :cancelled?
    assert_operator call[:timeout], :>=, 0.05
    assert_operator call[:timeout], :<=, 30.0
  end

  def test_index_renders_stop_button
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="btn-stop"'
  end

  def test_run_turn_resets_cancel_requested_on_cancellation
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

    outcome = Queue.new
    worker = Thread.new do
      session.run_turn("sync task")
      outcome.push(:completed)
    rescue StandardError => e
      outcome.push(e.class)
    end
    assert_equal true, entered.pop(timeout: 2)
    assert_equal true, session.cancel_turn
    assert_predicate session, :cancel_requested?

    release.push(true)
    worker.join(3)
    refute_predicate session, :turn_active?
    refute_predicate session, :cancel_requested?
    assert_equal Rubik::Web::Session::TurnCancelledError, outcome.pop(true)
  end
end
