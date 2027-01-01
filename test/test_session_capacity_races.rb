# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require_relative "test_helper"

# Regression tests for issue #69 review findings: root-route error mapping,
# worker self-disposal race, cross-root snapshot retention, LRU reads,
# eviction/reservation races, and shutdown-safe activation.
class TestSessionCapacityRaces < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-race-ws-")
    @other_root = Dir.mktmpdir("rubik-web-race-other-")
    @home_dir = Dir.mktmpdir("rubik-web-race-home-")
    @custom_snapshots = Dir.mktmpdir("rubik-web-race-snap-")
    @manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir)
  end

  def teardown
    @manager&.dispose_all!
    FileUtils.rm_rf(@workspace_dir) if @workspace_dir && Dir.exist?(@workspace_dir)
    FileUtils.rm_rf(@other_root) if @other_root && Dir.exist?(@other_root)
    FileUtils.rm_rf(@home_dir) if @home_dir && Dir.exist?(@home_dir)
    FileUtils.rm_rf(@custom_snapshots) if @custom_snapshots && Dir.exist?(@custom_snapshots)
  end

  def app
    @app ||= Rubik::Web::App.build(session_manager: @manager).freeze.app
  end

  def json_headers(csrf)
    { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => csrf, "CONTENT_TYPE" => "application/json" }
  end

  def fetch_csrf_token
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    last_response.body[/<meta name="csrf-token" content="([^"]+)"/, 1]
  end

  def default_snapshot_dir_for(id)
    File.join(@home_dir, ".rubik", "snapshots", "web-#{id}")
  end

  def with_cap(limit, &)
    original = Rubik::Web::SessionManager::MAX_SESSIONS
    Rubik::Web::SessionManager.send(:remove_const, :MAX_SESSIONS)
    Rubik::Web::SessionManager.const_set(:MAX_SESSIONS, limit)
    Rubik::Platform.stub(:home_dir, @home_dir, &)
  ensure
    Rubik::Web::SessionManager.send(:remove_const, :MAX_SESSIONS)
    Rubik::Web::SessionManager.const_set(:MAX_SESSIONS, original)
  end

  def pending_creates
    @manager.instance_variable_get(:@pending_creates)
  end

  def test_root_returns_503_after_shutdown_instead_of_500
    @manager.dispose_all!

    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 503, last_response.status
    assert_equal "Server shutting down", JSON.parse(last_response.body)["error"]
  end

  def test_root_returns_429_when_at_cap_without_evictable_session
    with_cap(1) do
      busy = @manager.create(id: "root_busy")
      busy.instance_variable_set(:@turn_active, true)
      @manager.instance_variable_set(:@default_id, nil)

      get "/", {}, { "HTTP_HOST" => "127.0.0.1" }

      assert_equal 429, last_response.status
      assert_equal "Too many sessions", JSON.parse(last_response.body)["error"]
      assert_equal 0, pending_creates
    ensure
      busy.instance_variable_set(:@turn_active, false)
    end
  end

  def test_create_route_returns_503_after_shutdown
    csrf = fetch_csrf_token
    @manager.dispose_all!

    post "/sessions", JSON.generate({}), json_headers(csrf)

    assert_equal 503, last_response.status
    assert_equal 0, pending_creates
  end

  def test_worker_self_dispose_during_owner_window_does_not_deadlock
    entered = Queue.new
    release = Queue.new
    worker_result = Queue.new
    teardown_count = 0
    session = Rubik::Web::Session.new(root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
    session.context.on_dispose do
      teardown_count += 1
      entered << true
      release.pop(timeout: 5)
    end

    outer = Thread.new { session.dispose! }
    assert_equal true, entered.pop(timeout: 3), "Outer disposer never entered teardown"

    worker = Thread.new do
      session.instance_variable_set(:@worker_thread, Thread.current)
      # Simulate the window where @dispose_owner is set but @disposed is false.
      session.define_singleton_method(:disposed?) { false }
      worker_result << session.dispose!
    end
    assert worker.join(2), "Worker self-dispose deadlocked while an outer disposer held @dispose_mutex"
    session.singleton_class.send(:remove_method, :disposed?)
    assert_nil worker_result.pop(timeout: 1)
    assert_predicate session, :disposed?
    assert_equal 1, teardown_count

    release << true
    assert outer.join(5), "Outer dispose! did not complete"
    assert_equal 1, teardown_count
  ensure
    release << true if release && release.empty?
    join_or_kill(worker)
    join_or_kill(outer)
    session&.dispose!
  end

  def test_cross_root_delete_preserves_live_session_snapshot
    with_cap(16) do
      live = @manager.create(id: "shared_id", root_dir: @workspace_dir)
      live.buffer_manager.write("staged.rb", "other root edit\n")
      snapshot_dir = default_snapshot_dir_for("shared_id")
      snapshots = Dir.glob(File.join(snapshot_dir, "*.zdeflate"))
      refute_empty snapshots

      other_sessions_dir = File.join(@other_root, ".rubik", "sessions")
      FileUtils.mkdir_p(other_sessions_dir)
      foreign_transcript = File.join(other_sessions_dir, "shared_id.jsonl")
      File.write(foreign_transcript, "{}\n")

      history = Rubik::Web::HistoryService.new(
        session_manager: @manager, root_dir: @other_root, sessions_dir: other_sessions_dir
      )
      result = history.delete_session("shared_id")

      assert_equal({ deleted: true, session_id: "shared_id" }, result)
      refute_predicate live, :disposed?
      assert_equal snapshots, Dir.glob(File.join(snapshot_dir, "*.zdeflate")),
                   "Deleting a foreign-root transcript must not remove another root's snapshots"
      refute File.exist?(foreign_transcript)
    end
  end

  def test_reads_refresh_lru_order_for_index_and_fetch
    with_cap(3) do
      first = @manager.create(id: "lru_1")
      @manager.create(id: "lru_2")
      @manager.create(id: "lru_3")
      @manager.activate("lru_2")

      assert_same first, @manager["lru_1"]
      assert_same first, @manager.fetch("lru_1")

      @manager.create(id: "lru_4")

      assert_equal ["lru_1", "lru_2", "lru_4"], @manager.ids.sort
      refute_predicate first, :disposed?
      assert_predicate @manager["lru_3"], :nil?
    end
  end

  def test_eviction_restores_victim_that_became_active_after_selection
    with_cap(3) do
      @manager.create(id: "race_1")
      victim = @manager.create(id: "race_2")
      @manager.create(id: "race_3")
      calls = 0
      victim.define_singleton_method(:turn_active?) do
        calls += 1
        calls >= 2 ? true : @turn_active
      end

      @manager.create(id: "race_4")

      assert_equal ["race_1", "race_2", "race_4"], @manager.ids.sort
      assert_same victim, @manager["race_2"]
      refute_predicate victim, :disposed?
      assert_equal 0, pending_creates

      # The restored victim is MRU, so the next eviction picks race_4 instead.
      @manager.create(id: "race_5")
      assert_equal ["race_1", "race_2", "race_5"], @manager.ids.sort
    end
  end

  def test_eviction_raises_limit_without_leaking_slot_when_all_victims_become_active
    with_cap(2) do
      @manager.create(id: "limit_1")
      victim = @manager.create(id: "limit_2")
      calls = 0
      victim.define_singleton_method(:turn_active?) do
        calls += 1
        calls >= 2 ? true : @turn_active
      end

      assert_raises(Rubik::Web::SessionManager::SessionLimitError) { @manager.create(id: "limit_3") }
      assert_equal ["limit_1", "limit_2"], @manager.ids.sort
      assert_same victim, @manager["limit_2"]
      assert_equal 0, pending_creates

      victim.singleton_class.send(:remove_method, :turn_active?)
      @manager.create(id: "limit_3")
      assert_equal ["limit_1", "limit_3"], @manager.ids.sort
      assert_equal 0, pending_creates
    end
  end

  def test_eviction_disposal_failure_does_not_leak_reservation
    with_cap(3) do
      @manager.create(id: "fail_1")
      broken = @manager.create(id: "fail_2")
      @manager.create(id: "fail_3")
      broken.define_singleton_method(:dispose!) { raise "boom" }

      @manager.create(id: "fail_4")

      assert_equal ["fail_1", "fail_2", "fail_4"], @manager.ids.sort
      assert_equal 0, pending_creates
      assert_equal 3, @manager.size
      refute_predicate broken, :disposed?
    ensure
      broken&.singleton_class&.send(:remove_method, :dispose!) if broken&.singleton_class&.method_defined?(:dispose!, false)
    end
  end

  def test_eviction_handles_shutdown_before_victim_restoration
    with_cap(2) do
      @manager.create(id: "shut_1")
      victim = @manager.create(id: "shut_2")
      calls = 0
      manager = @manager
      victim.define_singleton_method(:turn_active?) do
        calls += 1
        if calls >= 2
          manager.dispose_all!
          true
        else
          @turn_active
        end
      end

      assert_raises(Rubik::Web::SessionManager::ShutdownError) { @manager.create(id: "shut_3") }
      assert_equal 0, pending_creates
      assert_predicate victim, :disposed?
      assert_empty @manager.ids
    end
  end

  def test_concurrent_creators_never_overshoot_cap_or_leak_reservations
    with_cap(4) do
      created = []
      lock = Mutex.new
      statuses = 12.times.map do |n|
        Thread.new do
          session = @manager.create(id: "conc_#{n}")
          lock.synchronize { created << session }
          :ok
        rescue Rubik::Web::SessionManager::SessionLimitError
          :limit
        end
      end
      assert statuses.all? { |thread| thread.join(15) }, "Concurrent creators did not finish"

      results = statuses.map(&:value)
      assert_equal 12, results.count(:ok) + results.count(:limit)
      assert_operator results.count(:ok), :>, 0
      assert_operator @manager.size, :<=, 4
      assert_equal 0, pending_creates
      live = @manager.ids.map { |id| @manager[id] }
      (created - live).each { |session| assert_predicate session, :disposed? }
    end
  end
end
