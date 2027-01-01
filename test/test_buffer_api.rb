# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"

class TestBufferAPI < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace = Dir.mktmpdir("rubik-web-buffer-ws")
    @snapshot_dir = Dir.mktmpdir("rubik-web-buffer-snap")
    @file_path = File.join(@workspace, "hello.txt")
    File.write(@file_path, "original\n")

    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace)
    @session = @session_manager.create(
      id: "buf-session",
      root_dir: @workspace,
      snapshot_dir: @snapshot_dir
    )
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace)
    FileUtils.rm_rf(@snapshot_dir)
  end

  def app
    @app_class
  end

  def post_json(path, body = {}, csrf: true)
    headers = {
      "HTTP_HOST" => "127.0.0.1",
      "CONTENT_TYPE" => "application/json"
    }
    headers["HTTP_X_CSRF_TOKEN"] = fetch_csrf_token if csrf
    post path, JSON.generate(body), headers
  end

  def test_buffer_snapshot_returns_dirty_files_and_unified_diff_without_touching_disk
    @session.buffer_manager.write("hello.txt", "updated\n")

    assert_equal "original\n", File.read(@file_path)

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    assert_equal "buf-session", body["session_id"]
    assert_equal ["hello.txt"], body["dirty_files"]
    assert_includes body["diff"], "-original"
    assert_includes body["diff"], "+updated"
    assert_equal({ "files" => 1, "additions" => 1, "deletions" => 1 }, body["stats"])
  end

  def test_buffer_snapshot_returns_strong_etag_header
    @session.buffer_manager.write("hello.txt", "updated\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    etag = last_response.headers["ETag"]
    refute_nil etag
    assert_match(/\A"[0-9a-f]{64}"\z/, etag)
  end

  def test_buffer_snapshot_returns_304_when_if_none_match_matches_etag
    @session.buffer_manager.write("hello.txt", "updated\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }
    etag = last_response.headers["ETag"]
    refute_nil etag

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1", "HTTP_IF_NONE_MATCH" => etag }
    assert_equal 304, last_response.status
    assert_empty last_response.body
    assert_equal etag, last_response.headers["ETag"]
  end

  def test_buffer_snapshot_accepts_weak_etag_etag_lists_and_wildcard
    @session.buffer_manager.write("hello.txt", "updated\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }
    etag = last_response.headers["ETag"]
    refute_nil etag

    ["W/#{etag}", %("other", #{etag}), %("other", W/#{etag}), "*"].each do |header|
      get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1", "HTTP_IF_NONE_MATCH" => header }
      assert_equal 304, last_response.status, "Expected 304 for If-None-Match: #{header}"
      assert_empty last_response.body
    end

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1", "HTTP_IF_NONE_MATCH" => %("unrelated", W/"deadbeef") }
    assert_equal 200, last_response.status
  end

  def test_buffer_snapshot_returns_200_with_new_etag_after_buffer_changes
    @session.buffer_manager.write("hello.txt", "updated\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }
    old_etag = last_response.headers["ETag"]
    refute_nil old_etag

    @session.buffer_manager.write("hello.txt", "changed again\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1", "HTTP_IF_NONE_MATCH" => old_etag }
    assert_equal 200, last_response.status
    new_etag = last_response.headers["ETag"]
    refute_nil new_etag
    refute_equal old_etag, new_etag
    assert_includes JSON.parse(last_response.body)["diff"], "+changed again"
  end

  def test_buffer_stats_count_plus_plus_and_minus_minus_content_lines
    @session.buffer_manager.write("hello.txt", "++added\n--removed\n")

    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal({ "files" => 1, "additions" => 2, "deletions" => 1 }, body["stats"])
  end

  def test_buffer_snapshot_reports_zero_stats_when_clean
    get "/sessions/buf-session/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }

    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal({ "files" => 0, "additions" => 0, "deletions" => 0 }, body["stats"])
  end

  def test_buffer_routes_return_404_for_unknown_session
    get "/sessions/missing/buffer", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 404, last_response.status

    post_json "/sessions/missing/buffer/apply", {}
    assert_equal 404, last_response.status

    post_json "/sessions/missing/buffer/discard", {}
    assert_equal 404, last_response.status
  end

  def test_apply_requires_csrf_and_writes_to_disk_when_authorized
    @session.buffer_manager.write("hello.txt", "applied content\n")

    post_json "/sessions/buf-session/buffer/apply", {}, csrf: false
    assert_equal 403, last_response.status
    assert_equal "original\n", File.read(@file_path)

    queue = @session.broadcaster.subscribe
    post_json "/sessions/buf-session/buffer/apply", {}, csrf: true
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    assert_equal ["hello.txt"], body["applied"]
    assert_empty body["conflicts"]
    assert_empty body["dirty_files"]
    assert_equal "applied content\n", File.read(@file_path)

    event = queue.pop(true)
    assert_equal "buffer_updated", event[:event]
    assert_equal "apply", event[:data][:action]
    assert_equal ["hello.txt"], event[:data][:applied]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_apply_surfaces_baseline_conflict_cleanly
    @session.buffer_manager.write("hello.txt", "staged edit\n")
    File.write(@file_path, "external edit\n")

    post_json "/sessions/buf-session/buffer/apply", {}, csrf: true
    assert_equal 409, last_response.status

    body = JSON.parse(last_response.body)
    assert_empty body["applied"]
    assert_equal [{ "path" => "hello.txt", "reason" => "modified_on_disk" }], body["conflicts"]
    assert_equal ["hello.txt"], body["dirty_files"]
    assert_equal "external edit\n", File.read(@file_path)

    post_json "/sessions/buf-session/buffer/apply", { force: true }, csrf: true
    assert_equal 200, last_response.status
    assert_equal "staged edit\n", File.read(@file_path)
  end

  def test_apply_force_accepts_form_encoded_true_over_baseline_conflict
    @session.buffer_manager.write("hello.txt", "staged edit\n")
    File.write(@file_path, "external edit\n")
    headers = { "HTTP_HOST" => "127.0.0.1", "HTTP_X_CSRF_TOKEN" => fetch_csrf_token }

    post "/sessions/buf-session/buffer/apply", { "force" => "false" }, headers
    assert_equal 409, last_response.status
    assert_equal "external edit\n", File.read(@file_path)

    post "/sessions/buf-session/buffer/apply", { "force" => "true" }, headers
    assert_equal 200, last_response.status
    assert_equal "staged edit\n", File.read(@file_path)
  end

  def test_discard_requires_csrf_and_clears_staged_edits_without_modifying_disk
    @session.buffer_manager.write("hello.txt", "discard me\n")

    post_json "/sessions/buf-session/buffer/discard", {}, csrf: false
    assert_equal 403, last_response.status
    assert_equal ["hello.txt"], @session.buffer_manager.dirty_files.keys

    queue = @session.broadcaster.subscribe
    post_json "/sessions/buf-session/buffer/discard", {}, csrf: true
    assert_equal 200, last_response.status

    body = JSON.parse(last_response.body)
    assert_equal ["hello.txt"], body["discarded"]
    assert_empty body["dirty_files"]
    assert_equal "original\n", File.read(@file_path)

    event = queue.pop(true)
    assert_equal "buffer_updated", event[:event]
    assert_equal "discard", event[:data][:action]
    assert_equal ["hello.txt"], event[:data][:discarded]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_path_traversal_is_rejected_on_apply_and_discard
    post_json "/sessions/buf-session/buffer/apply", { paths: ["../../etc/passwd"] }, csrf: true
    assert_equal 422, last_response.status
    assert_equal "Invalid path", JSON.parse(last_response.body)["error"]
    refute_includes last_response.body, @workspace

    post_json "/sessions/buf-session/buffer/discard", { paths: ["../../etc/passwd"] }, csrf: true
    assert_equal 422, last_response.status
  end

  def test_empty_paths_array_is_a_noop_for_apply_and_discard
    @session.buffer_manager.write("hello.txt", "staged\n")

    post_json "/sessions/buf-session/buffer/apply", { paths: [] }, csrf: true
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_empty body["applied"]
    assert_equal ["hello.txt"], body["dirty_files"]
    assert_equal "original\n", File.read(@file_path)

    post_json "/sessions/buf-session/buffer/discard", { paths: [] }, csrf: true
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_empty body["discarded"]
    assert_equal ["hello.txt"], body["dirty_files"]
  end

  def test_selective_apply_and_discard_with_duplicate_paths
    other_path = File.join(@workspace, "other.txt")
    File.write(other_path, "other original\n")
    @session.buffer_manager.write("hello.txt", "hello staged\n")
    @session.buffer_manager.write("other.txt", "other staged\n")

    post_json "/sessions/buf-session/buffer/apply", { paths: ["hello.txt", "./hello.txt"] }, csrf: true
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal ["hello.txt"], body["applied"]
    assert_equal ["other.txt"], body["dirty_files"]
    assert_equal "hello staged\n", File.read(@file_path)
    assert_equal "other original\n", File.read(other_path)

    post_json "/sessions/buf-session/buffer/discard", { paths: ["other.txt", "./other.txt"] }, csrf: true
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal ["other.txt"], body["discarded"]
    assert_empty body["dirty_files"]
  end

  def test_apply_writes_crash_durable_snapshot_to_snapshot_store
    @session.buffer_manager.write("hello.txt", "snapshotted content\n")

    post_json "/sessions/buf-session/buffer/apply", {}, csrf: true
    assert_equal 200, last_response.status
    assert_equal "snapshotted content\n", File.read(@file_path)

    snapshots = @session.snapshot_store.snapshots
    refute_empty snapshots, "Expected Buffer::SnapshotStore to record a snapshot on apply!"
  end
end
