# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Lifecycle regressions for issue #69: bounded session growth with LRU
# eviction, snapshot retention tied to explicit deletion, and serialized
# disposal / shutdown races.
class TestSessionCapacityAndDisposal < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-cap-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-cap-home-")
    @custom_snapshots = Dir.mktmpdir("rubik-web-cap-snap-")
    @manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir)
  end

  def teardown
    @manager&.dispose_all!
    FileUtils.rm_rf(@workspace_dir) if @workspace_dir && Dir.exist?(@workspace_dir)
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

  def stub_running_work(session, **counts)
    counts.each do |kind, value|
      case kind
      when :running_subagents
        entry = Struct.new(:state).new("running")
        session.subagent_supervisor.define_singleton_method(:list) { Array.new(value) { entry } }
      when :running_tasks
        task = Struct.new(:status).new("running")
        session.task_manager.define_singleton_method(:list) { Array.new(value) { task } }
      when :pending_approvals
        session.approval_broker.define_singleton_method(:pending) { Array.new(value) { { id: "approval" } } }
      end
    end
  end

  def test_create_evicts_least_recently_used_idle_session_at_cap
    with_cap(3) do
      first = @manager.create(id: "sess_1")
      @manager.create(id: "sess_2")
      @manager.create(id: "sess_3")
      first.buffer_manager.write("staged.txt", "keep staged buffer\n")
      snapshot_dir = default_snapshot_dir_for("sess_1")

      @manager.activate("sess_2")
      fourth = @manager.create(id: "sess_4")

      assert_equal "sess_4", fourth.id
      assert_equal ["sess_2", "sess_3", "sess_4"], @manager.ids.sort
      assert_predicate first, :disposed?
      assert_equal "sess_2", @manager.default_session.id
      assert Dir.exist?(snapshot_dir), "Eviction must not delete crash-durable snapshots"
      refute_empty Dir.glob(File.join(snapshot_dir, "*.zdeflate"))

      resumed, fresh = @manager.activate("sess_1")
      assert_equal true, fresh
      assert_equal "sess_1", resumed.id
      assert_equal snapshot_dir, resumed.snapshot_dir
    end
  end

  def test_cap_never_evicts_default_or_active_turn_session
    with_cap(2) do
      first = @manager.create(id: "sess_1")
      second = @manager.create(id: "sess_2")
      second.instance_variable_set(:@turn_active, true)

      assert_raises(Rubik::Web::SessionManager::SessionLimitError) { @manager.create(id: "sess_3") }
      assert_equal ["sess_1", "sess_2"], @manager.ids.sort
      refute_predicate first, :disposed?
      refute_predicate second, :disposed?

      second.instance_variable_set(:@turn_active, false)
      @manager.create(id: "sess_3")

      assert_equal ["sess_1", "sess_3"], @manager.ids.sort
      assert_predicate second, :disposed?
      refute_predicate first, :disposed?
      assert_equal "sess_1", @manager.default_session.id
    end
  end

  # Issue #93: a parked session with in-flight subagents/tasks/approvals
  # must never be silently reaped while an unprotected candidate exists.
  def test_cap_skips_busy_parked_session_when_unprotected_candidate_exists
    with_cap(3) do
      @manager.create(id: "sess_1")
      busy = @manager.create(id: "sess_2")
      idle = @manager.create(id: "sess_3")
      stub_running_work(busy, running_subagents: 1, running_tasks: 1, pending_approvals: 1)

      fourth = @manager.create(id: "sess_4")

      assert_equal "sess_4", fourth.id
      assert_equal ["sess_1", "sess_2", "sess_4"], @manager.ids.sort
      assert_predicate idle, :disposed?
      refute_predicate busy, :disposed?
      assert_equal "sess_1", @manager.default_session.id
    end
  end

  def test_cap_raises_limit_error_when_each_running_work_kind_protects_parked_session
    [:running_subagents, :running_tasks, :pending_approvals].each do |kind|
      manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir)
      with_cap(2) do
        manager.create(id: "sess_1")
        busy = manager.create(id: "sess_2")
        stub_running_work(busy, kind => 1)

        assert_raises(Rubik::Web::SessionManager::SessionLimitError) { manager.create(id: "sess_3") }
        assert_equal ["sess_1", "sess_2"], manager.ids.sort
        refute_predicate busy, :disposed?
      end
    ensure
      manager&.dispose_all!
    end
  end

  def test_cap_restores_selected_victim_if_work_starts_before_disposal
    with_cap(2) do
      @manager.create(id: "sess_1")
      victim = @manager.create(id: "sess_2")
      calls = 0
      real_status = victim.method(:status)
      victim.define_singleton_method(:status) do
        calls += 1
        calls == 1 ? real_status.call : real_status.call.merge(running_tasks: 1)
      end

      assert_raises(Rubik::Web::SessionManager::SessionLimitError) { @manager.create(id: "sess_3") }
      assert_equal ["sess_1", "sess_2"], @manager.ids.sort
      refute_predicate victim, :disposed?
    end
  end

  def test_cap_prunes_disposed_registrations_before_evicting_live_sessions
    with_cap(3) do
      @manager.create(id: "sess_1")
      dead = @manager.create(id: "sess_2")
      live = @manager.create(id: "sess_3")
      dead.dispose!

      @manager.create(id: "sess_4")

      assert_equal ["sess_1", "sess_3", "sess_4"], @manager.ids.sort
      refute_predicate live, :disposed?
    end
  end

  def test_post_sessions_returns_429_when_no_idle_session_can_be_evicted
    with_cap(2) do
      @manager.create(id: "sess_1")
      busy = @manager.create(id: "sess_2")
      busy.instance_variable_set(:@turn_active, true)
      csrf = fetch_csrf_token

      post "/sessions", JSON.generate({}), json_headers(csrf)

      assert_equal 429, last_response.status
      assert_equal "Too many sessions", JSON.parse(last_response.body)["error"]
      assert_equal 2, @manager.size
    ensure
      busy.instance_variable_set(:@turn_active, false)
    end
  end

  def test_post_sessions_returns_429_when_all_candidates_have_running_work
    with_cap(2) do
      default = @manager.create(id: "sess_1")
      busy = @manager.create(id: "sess_2")
      stub_running_work(busy, running_subagents: 1, running_tasks: 1, pending_approvals: 1)
      csrf = fetch_csrf_token

      post "/sessions", JSON.generate({}), json_headers(csrf)

      assert_equal 429, last_response.status
      assert_equal "Too many sessions", JSON.parse(last_response.body)["error"]
      assert_equal 2, @manager.size
      refute_predicate default, :disposed?
      refute_predicate busy, :disposed?
    end
  end

  def test_explicit_delete_removes_default_snapshot_dir
    with_cap(16) do
      @manager.create(id: "snap_del_1").buffer_manager.write("staged.rb", "edit\n")
      @manager.create(id: "snap_del_2").buffer_manager.write("staged.rb", "edit\n")
      first_dir = default_snapshot_dir_for("snap_del_1")
      second_dir = default_snapshot_dir_for("snap_del_2")
      assert Dir.exist?(first_dir)
      assert Dir.exist?(second_dir)

      deleted = @manager.delete("snap_del_1")
      refute_nil deleted
      refute Dir.exist?(first_dir), "Explicit deletion must remove the default snapshot directory"

      csrf = fetch_csrf_token
      delete "/sessions/snap_del_2", {}, json_headers(csrf)
      assert_equal 200, last_response.status
      refute Dir.exist?(second_dir), "HTTP DELETE must remove the default snapshot directory"
    end
  end

  def test_dispose_and_dispose_all_retain_default_snapshot_dirs
    with_cap(16) do
      first = @manager.create(id: "snap_keep_1")
      first.buffer_manager.write("staged.rb", "edit\n")
      dir = default_snapshot_dir_for("snap_keep_1")
      snapshots = Dir.glob(File.join(dir, "*.zdeflate"))
      refute_empty snapshots

      first.dispose!
      assert Dir.exist?(dir), "dispose! alone must keep snapshots for crash-durable resume"
      assert_equal snapshots, Dir.glob(File.join(dir, "*.zdeflate"))

      @manager.create(id: "snap_keep_2")
      @manager.dispose_all!
      assert Dir.exist?(dir), "shutdown disposal must keep snapshots"
    end
  end

  def test_custom_snapshot_dir_is_never_removed_on_explicit_delete
    manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
    with_cap(16) do
      session = manager.create(id: "custom_snap_1")
      session.buffer_manager.write("staged.rb", "embedder managed\n")
      assert_equal @custom_snapshots, session.snapshot_dir
      refute_predicate session, :default_snapshot_dir?
      refute_empty Dir.glob(File.join(@custom_snapshots, "*.zdeflate"))

      manager.delete("custom_snap_1")
      assert Dir.exist?(@custom_snapshots), "Embedder-supplied snapshot directory must be preserved"
      refute_empty Dir.glob(File.join(@custom_snapshots, "*.zdeflate"))
    ensure
      manager.dispose_all!
    end
  end

  def test_http_delete_of_custom_snapshot_session_keeps_default_dir_with_same_id
    manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
    with_cap(16) do
      session = manager.create(id: "shared_id")
      unrelated_default = default_snapshot_dir_for("shared_id")
      FileUtils.mkdir_p(unrelated_default)
      sentinel = File.join(unrelated_default, "keep.txt")
      File.write(sentinel, "default root sentinel\n")

      @app = Rubik::Web::App.build(session_manager: manager).freeze.app
      csrf = fetch_csrf_token
      delete "/sessions/shared_id", {}, json_headers(csrf)

      assert_equal 200, last_response.status
      assert_predicate session, :disposed?
      assert_equal "default root sentinel\n", File.read(sentinel)
    ensure
      manager.dispose_all!
    end
  end

  def test_partial_new_session_returns_429_when_no_idle_session_can_be_evicted
    with_cap(2) do
      @manager.create(id: "sess_1")
      busy = @manager.create(id: "sess_2")
      busy.instance_variable_set(:@turn_active, true)
      csrf = fetch_csrf_token

      post "/sessions/#{busy.id}/partials/sessions/new", {}, json_headers(csrf)

      assert_equal 429, last_response.status
      assert_equal 2, @manager.size
    ensure
      busy.instance_variable_set(:@turn_active, false)
    end
  end

  def test_delete_snapshot_dir_refuses_symlinks_and_invalid_ids
    outside = Dir.mktmpdir("rubik-web-cap-outside-")
    sentinel = File.join(outside, "sentinel.txt")
    File.write(sentinel, "untouched\n")
    link = default_snapshot_dir_for("snap_escape")
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(outside, link)

    with_cap(16) do
      assert_equal false, @manager.delete_snapshot_dir("snap_escape")
      assert File.symlink?(link)
      assert_equal "untouched\n", File.read(sentinel)
      assert_equal false, @manager.delete_snapshot_dir("../evil")
    end
  ensure
    FileUtils.rm_rf(outside) if outside && Dir.exist?(outside)
  end

  def test_concurrent_dispose_waiters_block_until_teardown_completes
    entered = Queue.new
    release = Queue.new
    teardown_count = 0
    session = Rubik::Web::Session.new(root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
    session.context.on_dispose do
      teardown_count += 1
      entered << true
      release.pop(timeout: 5)
    end

    disposers = 3.times.map { Thread.new { session.dispose! } }
    assert_equal true, entered.pop(timeout: 3)
    assert_predicate session, :disposed?, "disposed? must be visible while teardown is still running"
    refute_predicate session.runtime_manager, :disposed?, "Teardown is still blocked before runtime disposal"
    sleep 0.05
    assert disposers.all?(&:alive?), "Second and third dispose! calls returned before teardown completed"

    release << true
    assert disposers.all? { |thread| thread.join(5) }, "Concurrent dispose! waiters did not finish"
    assert_equal 1, teardown_count
  ensure
    release << true if release && release.empty?
    disposers&.each { |thread| join_or_kill(thread) }
    session&.dispose!
  end

  def test_dispose_all_drains_sessions_inserted_after_shutdown_began
    entered = Queue.new
    release = Queue.new
    inserted = nil
    first = Rubik::Web::Session.new(root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
    first.context.on_dispose do
      entered << true
      release.pop(timeout: 5)
      # Simulate an in-flight create finishing registration after dispose_all!
      # took its first snapshot of the sessions map.
      unless inserted
        inserted = Rubik::Web::Session.new(root_dir: @workspace_dir, snapshot_dir: @custom_snapshots)
        @manager.instance_variable_get(:@sessions)[inserted.id] = inserted
      end
    end
    @manager.instance_variable_get(:@sessions)[first.id] = first

    disposer = Thread.new { @manager.dispose_all! }
    assert_equal true, entered.pop(timeout: 3)
    assert_raises(Rubik::Web::SessionManager::ShutdownError) { @manager.create(id: "late_create") }

    release << true
    assert disposer.join(5), "dispose_all! did not finish"
    assert_empty @manager.ids
    assert_predicate first, :disposed?
    refute_nil inserted
    assert_predicate inserted, :disposed?
  ensure
    release << true if release && release.empty?
    join_or_kill(disposer)
    inserted&.dispose!
  end
end
