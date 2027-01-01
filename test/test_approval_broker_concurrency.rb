# frozen_string_literal: true

require_relative "test_helper"

# Concurrency, event-ordering, eviction, and disposal invariants of ApprovalBroker.
class TestApprovalBrokerConcurrency < Minitest::Test
  def test_requested_event_precedes_resolved_when_callback_reenters_broker
    events = []
    broker = nil
    broker = Rubik::Web::ApprovalBroker.new(
      on_event: lambda do |event, payload|
        broker.resolve(payload[:id], decision: "approve") if event == "approval_requested"
        events << event
      end
    )

    result = broker.request(kind: "approval", title: "Re-entrant resolve", timeout: 5)

    assert_equal "approve", result[:decision]
    assert_equal ["approval_requested", "approval_resolved"], events
  ensure
    broker&.dispose!
  end

  def test_requested_event_always_precedes_resolved_under_concurrent_resolve
    events = []
    event_mutex = Mutex.new
    broker = Rubik::Web::ApprovalBroker.new(
      on_event: ->(event, _payload) { event_mutex.synchronize { events << event } }
    )

    50.times do |i|
      events.clear
      worker = Thread.new { broker.request(kind: "approval", title: "Race #{i}", timeout: 5) }
      resolver = Thread.new do
        wait_until(timeout: 2.0, message: "Timed out waiting for pending approval") { broker.pending.any? }
        broker.resolve(broker.pending.first[:id], decision: "approve")
      end

      assert_equal "approve", worker.value[:decision], "Iteration #{i}"
      assert resolver.join(2), "Resolver did not finish on iteration #{i}"
      assert_equal ["approval_requested", "approval_resolved"], event_mutex.synchronize { events.dup }, "Iteration #{i}"
    ensure
      join_or_kill(worker)
      join_or_kill(resolver)
    end
  ensure
    broker&.dispose!
  end

  def test_evicted_resolved_id_returns_already_resolved_error
    broker = Rubik::Web::ApprovalBroker.new
    ids = []

    (Rubik::Web::ApprovalBroker::MAX_RESOLVED_ENTRIES + 5).times do |i|
      worker = Thread.new { broker.request(kind: "approval", title: "Approval #{i}", timeout: 5) }
      id = wait_until(timeout: 2.0, message: "Timed out waiting for pending approval") { broker.pending.first&.fetch(:id) }
      ids << id
      broker.resolve(id, decision: "approve")
      assert_equal "approve", worker.value[:decision]
      join_or_kill(worker)
    end

    assert_empty broker.pending
    assert_raises(Rubik::Web::ApprovalBroker::AlreadyResolvedError) do
      broker.resolve(ids.first, decision: "deny")
    end
    assert_raises(Rubik::Web::ApprovalBroker::NotFoundError) do
      broker.resolve("never_existed", decision: "deny")
    end
  ensure
    broker&.dispose!
  end

  def test_cancel_all_keeps_broker_usable_until_dispose
    events = []
    broker = Rubik::Web::ApprovalBroker.new(on_event: ->(event, _payload) { events << event })
    error = nil
    worker = Thread.new do
      broker.request(kind: "approval", title: "Before cancel", timeout: 5)
    rescue Rubik::Web::ApprovalBroker::CancelledError => e
      error = e
    end
    wait_until(timeout: 2.0, message: "Timed out waiting for pending approval") { broker.pending.any? }

    assert_equal 1, broker.cancel_all!
    assert worker.join(2), "Worker did not exit after cancel_all!"
    assert_instance_of Rubik::Web::ApprovalBroker::CancelledError, error
    refute_predicate broker, :disposed?
    assert_empty broker.pending

    worker2 = Thread.new { broker.request(kind: "approval", title: "After cancel", timeout: 5) }
    second = wait_until(timeout: 2.0, message: "Timed out waiting for second approval") { broker.pending.first }
    broker.resolve(second[:id], decision: "approve")
    assert_equal "approve", worker2.value[:decision]
    assert_equal ["approval_requested", "approval_resolved", "approval_requested", "approval_resolved"], events
  ensure
    broker&.dispose!
    join_or_kill(worker)
    join_or_kill(worker2)
  end

  def test_dispose_is_idempotent_and_blocks_racing_requests
    events = []
    broker = Rubik::Web::ApprovalBroker.new(on_event: ->(event, _payload) { events << event })

    assert_equal 0, broker.dispose!
    assert_predicate broker, :disposed?
    assert_equal 0, broker.dispose!
    assert_empty events
    assert_raises(Rubik::Web::ApprovalBroker::CancelledError) do
      broker.request(kind: "approval", title: "After dispose", timeout: 5)
    end
    assert_empty broker.pending
    assert_empty events
  end

  # Regression: a raising on_event callback used to abort #request before
  # wait_for_resolution, leaking the pending entry forever and stranding the
  # rest of @event_queue because drain_events' ensure only reset the flag.
  def test_raising_on_event_does_not_abort_request_or_strand_events
    events = []
    events_mutex = Mutex.new
    callback_entered = Queue.new
    release_callback = Queue.new
    broker = Rubik::Web::ApprovalBroker.new(
      on_event: lambda do |event, payload|
        events_mutex.synchronize { events << [event, payload[:id]] }
        if payload[:title] == "Raising callback"
          callback_entered << true
          release_callback.pop
          raise "callback exploded"
        end
      end
    )

    worker = Thread.new { broker.request(kind: "approval", title: "Raising callback", timeout: 5) }
    assert callback_entered.pop(timeout: 2), "on_event did not fire"

    # Queue a second approval_requested behind the parked callback.
    worker2 = Thread.new { broker.request(kind: "approval", title: "Second", timeout: 5) }
    wait_until(timeout: 2.0, message: "Second approval never registered") { broker.pending.size == 2 }
    emitted_count = events_mutex.synchronize { events.size }
    assert_equal 1, emitted_count

    release_callback << true

    first_id = events_mutex.synchronize { events.first[1] }
    second_id = broker.pending.find { |entry| entry[:title] == "Second" }[:id]
    broker.resolve(first_id, decision: "approve")
    broker.resolve(second_id, decision: "approve")

    assert worker.join(3), "First request never returned after raising on_event"
    assert worker2.join(3), "Second request never returned"
    assert_equal "approve", worker.value[:decision]
    assert_equal "approve", worker2.value[:decision]
    assert_empty broker.pending
    refute broker.instance_variable_get(:@draining_events)
    emitted_events = events_mutex.synchronize { events.map(&:first) }
    assert_equal ["approval_requested", "approval_requested", "approval_resolved", "approval_resolved"],
                 emitted_events
  ensure
    release_callback << true
    broker&.dispose!
    join_or_kill(worker)
    join_or_kill(worker2)
  end

  # Regression: the drainer used to shift nil, then break and clear
  # @draining_events in an ensure without rechecking the queue. A producer
  # that queued an event in that window saw @draining_events still set, so
  # its own drain no-opped and the event was stranded until unrelated
  # broker activity. Park the drainer at the nil-shift exit with a
  # TracePoint and prove the producer's events are delivered by its own
  # drain, without a later unrelated drain/dispose.
  def test_event_queued_during_nil_shift_window_is_delivered_without_later_drain
    events = []
    events_mutex = Mutex.new
    broker = Rubik::Web::ApprovalBroker.new(
      on_event: ->(event, payload) { events_mutex.synchronize { events << [event, payload] } }
    )
    parked = Queue.new
    release = Queue.new
    parked_once = false

    worker_a = Thread.new { broker.request(kind: "approval", title: "First", timeout: 5) }
    id_a = wait_until(timeout: 2.0, message: "Timed out waiting for first approval") { broker.pending.first&.fetch(:id) }

    drainer = Thread.new do
      trace = TracePoint.new(:line) do |tp|
        next unless tp.method_id == :drain_events && tp.self.equal?(broker)
        next if parked_once

        source_line = File.readlines(tp.path)[tp.lineno - 1].to_s
        next unless source_line.include?("break")

        event = begin
          tp.binding.local_variable_get(:event)
        rescue StandardError
          :unavailable
        end
        next unless event.nil?

        parked_once = true
        parked << true
        release.pop
      end
      trace.enable(target_thread: Thread.current)
      begin
        broker.resolve(id_a, decision: "approve")
      ensure
        trace.disable
      end
    end

    wait_until(timeout: 2.0, message: "Drainer never parked at the nil-shift window") { !parked.empty? }
    parked.pop

    worker_b = Thread.new { broker.request(kind: "approval", title: "Second", timeout: 5) }
    id_b = wait_until(timeout: 2.0, message: "Timed out waiting for second approval") do
      broker.pending.find { |entry| entry[:title] == "Second" }&.fetch(:id)
    end
    broker.resolve(id_b, decision: "approve")

    delivered = events_mutex.synchronize { events.dup }
    assert delivered.any? { |event, payload| event == "approval_requested" && payload[:id] == id_b },
           "approval_requested queued during the nil-shift window was stranded"
    assert delivered.any? { |event, payload| event == "approval_resolved" && payload[:id] == id_b },
           "approval_resolved queued during the nil-shift window was stranded"

    release << true
    assert drainer.join(2), "Drainer did not exit after release"
    assert_equal "approve", worker_a.value[:decision]
    assert_equal "approve", worker_b.value[:decision]
  ensure
    broker&.dispose!
    release << true
    join_or_kill(worker_a)
    join_or_kill(drainer)
    join_or_kill(worker_b)
  end
end
