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
end
