# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require_relative "test_helper"

# Lifecycle regressions for issue #89: bounded retention of orphan default
# snapshot dirs without touching registered or embedder-managed snapshots.
class TestSnapshotRetention < Minitest::Test
  TTL = Rubik::Web::SessionManager::SNAPSHOT_RETENTION_TTL

  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-ret-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-ret-home-")
    @custom_snapshots = Dir.mktmpdir("rubik-web-ret-custom-")
    @outside = Dir.mktmpdir("rubik-web-ret-outside-")
    @manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir)
  end

  def teardown
    @manager&.dispose_all!
    [@workspace_dir, @home_dir, @custom_snapshots, @outside].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def snapshots_root
    File.join(@home_dir, ".rubik", "snapshots")
  end

  def web_dir(id, root: snapshots_root)
    File.join(root, "web-#{id}")
  end

  def make_orphan(id, age_seconds:, root: snapshots_root)
    dir = web_dir(id, root: root)
    FileUtils.mkdir_p(dir)
    snapshot = File.join(dir, "abcdef123456.zdeflate")
    File.write(snapshot, "stale staged buffer\n")
    timestamp = Time.now - age_seconds
    File.utime(timestamp, timestamp, snapshot)
    File.utime(timestamp, timestamp, dir)
    dir
  end

  def prune(except_ids: [], ttl: TTL, max_dirs: Rubik::Web::SessionManager::MAX_SNAPSHOT_DIRS)
    Rubik::Platform.stub(:home_dir, @home_dir) do
      Rubik::Web::SessionBoot.prune_default_snapshot_dirs(except_ids: except_ids, ttl: ttl, max_dirs: max_dirs)
    end
  end

  def with_home(&)
    Rubik::Platform.stub(:home_dir, @home_dir, &)
  end

  def test_orphan_dirs_older_than_ttl_are_pruned_on_session_create
    old_dir = make_orphan("old_orphan", age_seconds: TTL + 3600)
    fresh_dir = make_orphan("fresh_orphan", age_seconds: 60)
    refute_empty Dir.glob(File.join(old_dir, "*.zdeflate"))

    session = with_home { @manager.create(id: "new_session") }

    refute Dir.exist?(old_dir), "TTL-expired orphan snapshot dir must be pruned"
    assert Dir.exist?(fresh_dir), "Fresh orphan snapshot dir must survive"
    assert Dir.exist?(session.snapshot_dir)
  end

  def test_registered_session_dirs_are_never_pruned_even_when_old
    registered = with_home do
      session = @manager.create(id: "registered_old")
      session.buffer_manager.write("staged.txt", "keep for resume\n")
      session
    end
    dir = registered.snapshot_dir
    refute_empty Dir.glob(File.join(dir, "*.zdeflate"))
    timestamp = Time.now - (TTL * 3)
    Dir.glob(File.join(dir, "*.zdeflate")).each { |file| File.utime(timestamp, timestamp, file) }
    File.utime(timestamp, timestamp, dir)
    make_orphan("expired_orphan", age_seconds: TTL * 3)

    assert_equal 1, prune(except_ids: @manager.ids, max_dirs: 1)
    assert Dir.exist?(dir), "Registered session snapshots must survive retention"
    refute Dir.exist?(web_dir("expired_orphan"))
  end

  def test_default_session_creation_prunes_expired_orphans
    old_dir = make_orphan("old_before_default", age_seconds: TTL * 2)
    with_home { @manager.default_session }

    refute Dir.exist?(old_dir)
  end

  def test_count_cap_prunes_oldest_orphans_first_without_touching_registered
    registered = with_home do
      session = @manager.create(id: "keep_live")
      session.buffer_manager.write("live.txt", "live\n")
      session
    end
    oldest = make_orphan("orphan_1", age_seconds: 3600)
    middle = make_orphan("orphan_2", age_seconds: 1800)
    newest = make_orphan("orphan_3", age_seconds: 600)

    # 4 confined dirs (1 registered + 3 orphans), cap of 2 => prune 2 oldest orphans.
    assert_equal 2, prune(except_ids: @manager.ids, ttl: TTL, max_dirs: 2)
    assert Dir.exist?(registered.snapshot_dir)
    assert Dir.exist?(newest)
    refute Dir.exist?(oldest)
    refute Dir.exist?(middle)

    # Re-activating the id still reuses its retained snapshot dir.
    resumed, fresh = with_home { @manager.activate("orphan_3") }
    assert_equal true, fresh
    assert_equal newest, resumed.snapshot_dir
  end

  def test_custom_and_non_web_snapshot_dirs_are_never_pruned
    custom_old = make_orphan("custom_old", age_seconds: TTL * 3, root: @custom_snapshots)
    non_web_dir = File.join(snapshots_root, "default")
    FileUtils.mkdir_p(non_web_dir)
    File.utime(Time.now - (TTL * 3), Time.now - (TTL * 3), non_web_dir)
    invalid_id_dir = File.join(snapshots_root, "web-a.b")
    FileUtils.mkdir_p(invalid_id_dir)
    File.utime(Time.now - (TTL * 3), Time.now - (TTL * 3), invalid_id_dir)
    plain_file = web_dir("plain_file")
    File.write(plain_file, "not a dir\n")
    File.utime(Time.now - (TTL * 3), Time.now - (TTL * 3), plain_file)
    make_orphan("expired_orphan", age_seconds: TTL * 3)

    assert_equal 1, prune(except_ids: [], max_dirs: 1)

    assert Dir.exist?(custom_old)
    assert Dir.exist?(non_web_dir)
    assert Dir.exist?(invalid_id_dir)
    assert File.exist?(plain_file)
    refute Dir.exist?(web_dir("expired_orphan"))
  end

  def test_symlink_escape_is_skipped_and_outside_sentinel_intact
    sentinel = File.join(@outside, "sentinel.txt")
    File.write(sentinel, "untouched\n")
    File.utime(Time.now - (TTL * 3), Time.now - (TTL * 3), sentinel)
    link = web_dir("escape")
    FileUtils.mkdir_p(snapshots_root)
    File.symlink(@outside, link)

    assert_equal 0, prune(ttl: TTL, max_dirs: 0)
    assert File.symlink?(link)
    assert_equal "untouched\n", File.read(sentinel)
  end

  def test_symlinked_root_still_confines_prune_to_web_dirs
    target = File.join(@outside, "snapshots_target")
    FileUtils.mkdir_p(target)
    stale = make_orphan("old_via_link", age_seconds: TTL * 3, root: target)
    sentinel = File.join(target, "unrelated.txt")
    File.write(sentinel, "keep\n")
    FileUtils.mkdir_p(File.dirname(snapshots_root))
    File.symlink(target, snapshots_root)

    assert_equal 1, prune
    refute Dir.exist?(stale)
    assert_equal "keep\n", File.read(sentinel)
  end

  def test_prune_failure_does_not_break_session_creation
    old_dir = make_orphan("old_fail_soft", age_seconds: TTL * 3)
    Rubik::Web::SessionBoot.stub(:prune_default_snapshot_dirs, ->(*) { raise IOError, "disk busy" }) do
      session = with_home { @manager.create(id: "fail_soft_session") }
      assert_equal "fail_soft_session", session.id
    end
    assert Dir.exist?(old_dir)
  end

  def test_expired_orphan_resume_before_prune_still_works
    dir = make_orphan("revivable", age_seconds: TTL * 3)
    File.write(File.join(dir, "note.txt"), "staged\n")

    session, fresh = with_home { @manager.activate("revivable") }

    assert_equal true, fresh
    assert_equal dir, session.snapshot_dir
    assert Dir.exist?(dir)
  end

  def test_create_reservation_window_protects_staged_snapshot_from_concurrent_prune
    staged = make_orphan("resume_race", age_seconds: TTL * 3)
    paused = Queue.new
    release = Queue.new
    armed = true
    original_reserve = @manager.method(:reserve_session_slot!)
    @manager.define_singleton_method(:reserve_session_slot!) do
      if armed
        armed = false
        paused << true
        release.pop(timeout: 5)
      end
      original_reserve.call
    end

    creator = nil
    with_home do
      creator = Thread.new { @manager.create(id: "resume_race") }
      assert_equal true, paused.pop(timeout: 3), "Target create never reached slot reservation"

      # Second create prunes expired orphans while the first is still inside
      # reserve_session_slot!, before Session.new has registered the target.
      @manager.create(id: "trigger_prune")

      release << true
      session = creator.value
      assert_equal staged, session.snapshot_dir
      assert Dir.exist?(staged), "Staged snapshot must survive a concurrent prune during slot reservation"
      refute_empty Dir.glob(File.join(staged, "*.zdeflate"))
    end
  ensure
    release << true if release && release.empty?
    @manager.singleton_class.send(:remove_method, :reserve_session_slot!) if
      @manager.singleton_class.method_defined?(:reserve_session_slot!, false)
    join_or_kill(creator) if creator&.alive?
  end

  def test_delete_snapshot_dir_refuses_in_flight_create_id
    staged = make_orphan("in_flight", age_seconds: 60)
    @manager.send(:mark_creating!, "in_flight")

    assert_equal false, @manager.delete_snapshot_dir("in_flight")
    assert Dir.exist?(staged)
  ensure
    @manager.send(:unmark_creating!, "in_flight")
  end
end
