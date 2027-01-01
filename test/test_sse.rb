# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/scripted_provider"
require "json"
require "tmpdir"

class TestBroadcaster < Minitest::Test
  def test_fan_out_to_multiple_subscribers
    broadcaster = Rubik::Web::Broadcaster.new(capacity: 8)
    q1 = broadcaster.subscribe
    q2 = broadcaster.subscribe

    delivered = broadcaster.publish(event: "chunk", data: { text: "hi" })

    assert_equal 2, delivered
    assert_equal({ event: "chunk", data: { text: "hi" } }, q1.pop(true))
    assert_equal({ event: "chunk", data: { text: "hi" } }, q2.pop(true))

    broadcaster.unsubscribe(q1)
    assert_equal 1, broadcaster.subscriber_count
  end

  def test_non_blocking_overflow_on_slow_subscriber
    broadcaster = Rubik::Web::Broadcaster.new(capacity: 2)
    slow = broadcaster.subscribe
    fast = broadcaster.subscribe

    3.times do |i|
      broadcaster.publish(event: "chunk", data: { idx: i })
      assert_equal i, fast.pop(true)[:data][:idx]
    end

    # Slow subscriber received first 2 events and dropped the 3rd without blocking.
    assert_equal 0, slow.pop(true)[:data][:idx]
    assert_equal 1, slow.pop(true)[:data][:idx]
    assert_empty slow
  end

  def test_close_sends_sentinel_and_clears_subscribers
    broadcaster = Rubik::Web::Broadcaster.new(capacity: 1)
    full_queue = broadcaster.subscribe
    broadcaster.publish(event: "chunk", data: { text: "fill" })

    broadcaster.close

    assert_predicate broadcaster, :closed?
    assert_equal 0, broadcaster.subscriber_count
    assert_equal Rubik::Web::Broadcaster::CLOSE_SENTINEL, full_queue.pop(true)

    late_queue = broadcaster.subscribe
    assert_equal Rubik::Web::Broadcaster::CLOSE_SENTINEL, late_queue.pop(true)
  end

  def test_format_sse_and_comment
    frame = Rubik::Web::Broadcaster.format_sse("chunk\r\n", { text: "hello" })
    assert_equal "event: chunk\ndata: {\"text\":\"hello\"}\n\n", frame

    comment = Rubik::Web::Broadcaster.format_comment("keepalive")
    assert_equal ": keepalive\n\n", comment
  end
end

class TestSseRoutes < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-sse-test")
    @snapshot_dir = File.join(@tmpdir, ".snapshots")
    @provider = ScriptedProvider.new(["Hello from SSE"])
    @session_manager = Rubik::Web::SessionManager.new(
      default_root_dir: @tmpdir,
      provider: @provider,
      model: "scripted-model",
      snapshot_dir: @snapshot_dir
    )
    @session = @session_manager.create(id: "sess_1")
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

  def test_session_rejects_invalid_id
    assert_raises(ArgumentError) do
      @session_manager.create(id: "../bad")
    end
  end

  def test_post_turns_requires_csrf
    post "/sessions/sess_1/turns",
         JSON.generate(prompt: "hello"),
         { "HTTP_HOST" => "127.0.0.1", "CONTENT_TYPE" => "application/json" }

    assert_equal 403, last_response.status
  end

  def test_post_turns_returns_404_for_unknown_session
    token = fetch_csrf_token

    post "/sessions/unknown/turns",
         JSON.generate(prompt: "hello"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 404, last_response.status
  end

  def test_post_turns_returns_422_for_blank_prompt
    token = fetch_csrf_token

    post "/sessions/sess_1/turns",
         JSON.generate(prompt: "   "),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 422, last_response.status
  end

  def test_post_turns_returns_400_for_malformed_json
    token = fetch_csrf_token

    post "/sessions/sess_1/turns",
         "{not valid json",
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 400, last_response.status
  end

  def test_post_turns_returns_202_and_409_when_turn_active
    gate = Queue.new
    started = Queue.new
    blocking_provider = ScriptedProvider.new([
                                               lambda do |_messages, _opts|
                                                 started.push(true)
                                                 gate.pop
                                                 "done"
                                               end
                                             ])
    blocking_session = @session_manager.create(id: "sess_busy", provider: blocking_provider)
    token = fetch_csrf_token

    post "/sessions/#{blocking_session.id}/turns",
         JSON.generate(prompt: "first"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 202, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "accepted", body["status"]
    assert_equal "sess_busy", body["session_id"]

    started.pop

    post "/sessions/#{blocking_session.id}/turns",
         JSON.generate(prompt: "second"),
         {
           "HTTP_HOST" => "127.0.0.1",
           "CONTENT_TYPE" => "application/json",
           "HTTP_X_CSRF_TOKEN" => token
         }

    assert_equal 409, last_response.status
  ensure
    gate&.push(true)
  end

  def test_post_turns_plan_only_true_from_form_and_json_stays_read_only
    cases = [
      [{ "prompt" => "Form plan", "plan_only" => "true" }, false, true],
      [{ prompt: "JSON plan", plan_only: true }, true, true],
      [{ "prompt" => "Form writable", "plan_only" => "false" }, false, false]
    ]
    cases.each_with_index do |(params, json, expect_plan_only), index|
      provider = ScriptedProvider.new(["Done"])
      session = @session_manager.create(id: "plan_#{index}", provider: provider)
      session.set_auto_apply_mode!("on_finish")
      File.write(File.join(@tmpdir, "hello.txt"), "original\n")
      session.buffer_manager.write("hello.txt", "staged\n")
      queue = session.broadcaster.subscribe
      begin
        headers = { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => fetch_csrf_token }
        if json
          headers["CONTENT_TYPE"] = "application/json"
          post "/sessions/#{session.id}/turns", JSON.generate(params), headers
        else
          post "/sessions/#{session.id}/turns", params, headers
        end

        assert_equal 202, last_response.status
        wait_until { !session.turn_active? }
        events = []
        events << queue.pop(true) until queue.empty?
        started = events.find { |event| event[:event] == "turn_started" }
        assert_equal expect_plan_only, started[:data][:plan_only]
        assert_equal !expect_plan_only, provider.calls.first[:opts].key?(:tools)
        assert_equal(expect_plan_only ? "original\n" : "staged\n", File.read(File.join(@tmpdir, "hello.txt")))
      ensure
        session.broadcaster.unsubscribe(queue)
      end
    end
  end

  def test_get_events_returns_404_for_unknown_session
    get "/sessions/missing/events", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status
  end

  def test_get_events_streams_turn_chunks_and_unsubscribes_on_close
    env = Rack::MockRequest.env_for(
      "/sessions/sess_1/events",
      "HTTP_HOST" => "127.0.0.1"
    )
    status, headers, body = @rack_app.call(env)

    assert_equal 200, status
    assert_equal "text/event-stream; charset=utf-8", headers["content-type"]
    assert_equal "no-cache", headers["cache-control"]
    assert_equal "no", headers["x-accel-buffering"]

    frames = []
    stream_thread = Thread.new do
      body.each do |chunk|
        frames << chunk
        @session.broadcaster.close if chunk.include?("event: turn_completed")
      end
    end

    wait_until(timeout: 2.0, message: "Timed out waiting for SSE subscriber") do
      @session.broadcaster.subscriber_count == 1
    end
    assert_equal 1, @session.broadcaster.subscriber_count

    worker = @session.start_turn("Say hello")
    worker.join(5)
    stream_thread.join(5)

    joined = frames.join
    assert_includes joined, ": connected\n\n"
    assert_includes joined, "event: turn_started"
    assert_includes joined, "Hello from SSE"
    assert_includes joined, "event: turn_completed"
    assert_equal 0, @session.broadcaster.subscriber_count
  ensure
    @session.broadcaster.close
    join_or_kill(worker)
    join_or_kill(stream_thread)
  end

  def test_get_events_emits_keepalive_and_cleans_up_on_disconnect
    env = Rack::MockRequest.env_for(
      "/sessions/sess_1/events",
      "HTTP_HOST" => "127.0.0.1"
    )
    status, _headers, body = @rack_app.call(env)
    assert_equal 200, status

    frames = []
    stream_thread = Thread.new do
      body.each do |chunk|
        frames << chunk
        raise IOError, "client disconnected" if chunk.include?(": keepalive")
      end
    end

    stream_thread.join(5)
    joined = frames.join
    assert_includes joined, ": connected\n\n"
    assert_includes joined, ": keepalive\n\n"
    assert_equal 0, @session.broadcaster.subscriber_count
  ensure
    @session.broadcaster.close
    join_or_kill(stream_thread)
  end
end
