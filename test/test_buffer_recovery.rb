# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

class TestBufferRecovery < Minitest::Test
  include Rack::Test::Methods

  def setup
    @workspace = Dir.mktmpdir("rubik-web-recovery-ws")
    @workspace_two = Dir.mktmpdir("rubik-web-recovery-ws2")
    @snapshot_dir = Dir.mktmpdir("rubik-web-recovery-snap")
    @file_path = File.join(@workspace, "hello.txt")
    File.write(@file_path, "original\n")

    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace)
    @session = @session_manager.create(
      id: "rec-session",
      root_dir: @workspace,
      snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["Done"])
    )
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@workspace)
    FileUtils.rm_rf(@workspace_two)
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

  def get_json(path)
    get path, {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status, "Expected 200 for #{path}: #{last_response.body}"
    JSON.parse(last_response.body)
  end

  def write_rakefile(dir, body)
    File.write(File.join(dir, "Rakefile"), <<~RUBY)
      task :test do
        #{body}
      end
    RUBY
  end

  def test_new_session_defaults_to_manual_auto_apply_and_never_mutates_config
    data = get_json("/sessions/rec-session/buffer/auto_apply")
    assert_equal "manual", data["mode"]
    assert_equal Rubik::Web::Session::AUTO_APPLY_MODES, data["allowed_modes"]
    assert_equal "manual", @session.auto_apply_mode
    assert_equal "manual", Rubik::Config.get(@session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(@session.config, "subagents.auto_apply_buffer")
    assert_equal false, Rubik::Config.get(@session.config, "buffer.model_can_apply")

    global_cfg = File.join(@session.config.home_dir, ".rubik", "config.yml")
    project_cfg = File.join(@workspace, ".rubik", "config.yml")
    global_snapshot = File.exist?(global_cfg) ? File.read(global_cfg) : nil
    project_snapshot = File.exist?(project_cfg) ? File.read(project_cfg) : nil
    before_global = Marshal.load(Marshal.dump(@session.config.global_layer))
    before_project = Marshal.load(Marshal.dump(@session.config.project_layer))

    post_json("/sessions/rec-session/buffer/auto_apply", { mode: "always" })
    assert_equal 200, last_response.status
    assert_equal "always", JSON.parse(last_response.body)["mode"]
    assert_equal "always", get_json("/sessions/rec-session/buffer/auto_apply")["mode"]
    assert_equal before_global, @session.config.global_layer
    assert_equal before_project, @session.config.project_layer
    global_after = File.exist?(global_cfg) ? File.read(global_cfg) : nil
    project_after = File.exist?(project_cfg) ? File.read(project_cfg) : nil
    global_snapshot.nil? ? assert_nil(global_after) : assert_equal(global_snapshot, global_after)
    project_snapshot.nil? ? assert_nil(project_after) : assert_equal(project_snapshot, project_after)
    assert_equal "always", @session.config.session_layer.dig("buffer", "auto_apply")
    assert_equal false, @session.config.session_layer.dig("subagents", "auto_apply_buffer")
    assert_equal true, @session.config.session_layer.dig("buffer", "model_can_apply")
    assert_equal "always", Rubik::Config.get(@session.config, "buffer.auto_apply")
    assert_equal false, Rubik::Config.get(@session.config, "subagents.auto_apply_buffer")
    assert_equal true, Rubik::Config.get(@session.config, "buffer.model_can_apply")
  end

  def test_auto_apply_requires_csrf_and_rejects_invalid_modes
    post_json("/sessions/rec-session/buffer/auto_apply", { mode: "always" }, csrf: false)
    assert_equal 403, last_response.status
    assert_equal "manual", @session.auto_apply_mode

    ["on_test ", "auto", nil, "../../always"].each do |mode|
      post_json("/sessions/rec-session/buffer/auto_apply", { mode: mode })
      assert_equal 422, last_response.status, "Expected 422 for mode #{mode.inspect}"
      assert_equal "manual", @session.auto_apply_mode
    end

    ["on_test", "on_finish", "always", "manual"].each do |mode|
      post_json("/sessions/rec-session/buffer/auto_apply", { mode: mode })
      assert_equal 200, last_response.status
      assert_equal mode, @session.auto_apply_mode
    end
  end

  def test_snapshot_listing_returns_safe_metadata_only
    @session.buffer_manager.write("hello.txt", "first edit\n")
    @session.buffer_manager.write("hello.txt", "second edit\n")

    data = get_json("/sessions/rec-session/buffer/snapshots")
    assert_equal "rec-session", data["session_id"]
    assert_equal "manual", data["auto_apply"]
    snapshots = data["snapshots"]
    assert_equal 2, snapshots.size
    snapshots.each do |snap|
      assert_match(Rubik::Buffer::SnapshotStore::SNAPSHOT_ID_PATTERN, snap["id"])
      assert_equal ["hello.txt"], snap["files"]
      assert_equal 1, snap["file_count"]
      assert_kind_of Numeric, snap["created_at"]
      assert_kind_of Numeric, snap["timestamp"]
    end
    refute_includes last_response.body, "first edit"
    refute_includes last_response.body, "second edit"
  end

  def test_undo_requires_csrf_and_restores_previous_snapshot
    @session.buffer_manager.write("hello.txt", "first edit\n")
    @session.buffer_manager.write("hello.txt", "second edit\n")

    post_json("/sessions/rec-session/buffer/undo", {}, csrf: false)
    assert_equal 403, last_response.status
    assert_includes @session.buffer_manager.read("hello.txt"), "second edit"

    queue = @session.broadcaster.subscribe
    post_json("/sessions/rec-session/buffer/undo", {}, csrf: true)
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["restored"]
    assert_equal ["hello.txt"], body["dirty_files"]
    assert_includes body["diff"], "+first edit"
    refute_includes body["diff"], "+second edit"
    assert_equal "original\n", File.read(@file_path)

    event = queue.pop(true)
    assert_equal "buffer_updated", event[:event]
    assert_equal "undo", event[:data][:action]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_undo_without_snapshots_returns_restored_false
    post_json("/sessions/rec-session/buffer/undo", {})
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["restored"]
    assert_equal "original\n", File.read(@file_path)
  end

  def test_rollback_requires_csrf_restores_target_and_rejects_invalid_ids
    @session.buffer_manager.write("hello.txt", "v1\n")
    @session.buffer_manager.write("hello.txt", "v2\n")
    @session.buffer_manager.write("hello.txt", "v3\n")
    ids = @session.snapshot_store.snapshots.map(&:id)
    assert_equal 3, ids.size

    post_json("/sessions/rec-session/buffer/rollback", { snapshot_id: ids.first }, csrf: false)
    assert_equal 403, last_response.status
    assert_includes @session.buffer_manager.read("hello.txt"), "v3"

    ["../deadbeef", "../../etc/passwd", "ZZZZZZZZZZZZ", "#{ids.first}/extra", 12_345].each do |bad_id|
      post_json("/sessions/rec-session/buffer/rollback", { snapshot_id: bad_id })
      assert_equal 422, last_response.status, "Expected 422 for snapshot_id #{bad_id.inspect}"
    end

    post_json("/sessions/rec-session/buffer/rollback", { snapshot_id: "000000000000" })
    assert_equal 404, last_response.status

    queue = @session.broadcaster.subscribe
    post_json("/sessions/rec-session/buffer/rollback", { snapshot_id: ids.first })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["restored"]
    assert_includes body["diff"], "+v1"
    refute_includes body["diff"], "+v3"
    assert_equal "original\n", File.read(@file_path)

    event = queue.pop(true)
    assert_equal "buffer_updated", event[:event]
    assert_equal "rollback", event[:data][:action]
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_quality_action_requires_csrf_and_rejects_unknown_actions_and_paths
    write_rakefile(@workspace, 'puts "ok"')

    post_json("/sessions/rec-session/quality_actions", { action: "test" }, csrf: false)
    assert_equal 403, last_response.status

    post_json("/sessions/rec-session/quality_actions", { action: "sh" })
    assert_equal 422, last_response.status

    ["../../etc/passwd", "/etc/passwd", "rubik://virtual/path"].each do |bad_path|
      post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: [bad_path] })
      assert_equal 422, last_response.status, "Expected 422 for #{bad_path}"
      post_json("/sessions/rec-session/quality_actions", { action: "format", paths: [bad_path] })
      assert_equal 422, last_response.status, "Expected 422 for #{bad_path}"
    end
  end

  def test_quality_action_test_runs_in_session_root_and_streams_sanitized_output
    secret = "sk-live-secret-9876543210"
    write_rakefile(@workspace, "puts \"\\e[32mtests ok\\e[0m\"\nputs \"Authorization: Bearer #{secret}\"\nFile.write(\"cwd.txt\", Dir.pwd)")

    queue = @session.broadcaster.subscribe
    post_json("/sessions/rec-session/quality_actions", { action: "test" })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal "test", body["action"]
    assert_equal true, body["ok"]
    assert_equal 0, body["exit_code"]
    assert_equal [], body["auto_applied"]
    assert_includes body["output"], "tests ok"
    refute_includes body["output"], "\e[32m"
    refute_includes body["output"], secret
    assert_equal @workspace, File.read(File.join(@workspace, "cwd.txt"))
    assert_equal "original\n", File.read(@file_path)

    events = []
    events << queue.pop(true) until queue.empty?
    names = events.map { |e| e[:event] }
    assert_includes names, "quality_action_started"
    assert_includes names, "quality_action_output"
    assert_includes names, "quality_action_completed"
    streamed = events.select { |e| e[:event] == "quality_action_output" }.map { |e| e[:data][:text] }.join
    assert_includes streamed, "tests ok"
    refute_includes streamed, secret
    refute_includes streamed, "\e[32m"
    events.each { |e| refute_includes JSON.generate(e[:data]), secret }
  ensure
    @session.broadcaster.unsubscribe(queue) if queue
  end

  def test_auto_apply_on_test_flushes_buffer_only_after_explicit_opt_in
    write_rakefile(@workspace, 'puts "green"')
    @session.buffer_manager.write("hello.txt", "staged for tests\n")

    post_json("/sessions/rec-session/quality_actions", { action: "test" })
    assert_equal 200, last_response.status
    assert_equal [], JSON.parse(last_response.body)["auto_applied"]
    assert_equal "original\n", File.read(@file_path)

    post_json("/sessions/rec-session/buffer/auto_apply", { mode: "on_test" })
    assert_equal 200, last_response.status

    post_json("/sessions/rec-session/quality_actions", { action: "test" })
    assert_equal 200, last_response.status
    assert_equal ["hello.txt"], JSON.parse(last_response.body)["auto_applied"]
    assert_equal "staged for tests\n", File.read(@file_path)
  end

  def test_auto_apply_on_finish_flushes_buffer_only_after_explicit_opt_in
    @session.buffer_manager.write("hello.txt", "manual edit\n")
    @session.run_turn("Finish a turn")
    assert_equal "original\n", File.read(@file_path)

    post_json("/sessions/rec-session/buffer/auto_apply", { mode: "on_finish" })
    assert_equal 200, last_response.status
    @session.buffer_manager.write("hello.txt", "finish edit\n")
    @session.run_turn("Finish another turn")
    assert_equal "finish edit\n", File.read(@file_path)
  end

  def test_lint_checks_staged_content_without_touching_workspace_disk
    disk_path = File.join(@workspace, "sample.rb")
    File.write(disk_path, "def broken(\n")
    @session.buffer_manager.write("sample.rb", "puts 'valid'\n")

    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["sample.rb"] })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["ok"]
    assert_equal ["sample.rb"], body["checked"]
    assert_equal "def broken(\n", File.read(disk_path)

    @session.buffer_manager.write("sample.rb", "def broken(\n")
    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["sample.rb"] })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal false, body["ok"]
    assert_includes body["output"], "sample.rb"
    assert_equal "def broken(\n", File.read(disk_path)
  end

  def test_lint_uses_dispatch_time_snapshot_when_buffer_changes_concurrently
    disk_path = File.join(@workspace, "sample.rb")
    File.write(disk_path, "def broken(\n")
    @session.buffer_manager.write("sample.rb", "puts 'valid'\n")

    checked_contents = []
    adapter = Object.new
    adapter.define_singleton_method(:verifies_file_path?) { true }
    adapter.define_singleton_method(:check_syntax) do |file_path|
      checked_contents << File.read(file_path)
      { ok: true, exit_code: 0, output: "ok" }
    end
    @session.adapter_registry.register("ruby", adapter)

    # Simulate a turn mutating staged content right after the action releases
    # the buffer lock and publishes quality_action_started.
    session = @session
    broadcaster = session.broadcaster
    broadcaster.define_singleton_method(:publish) do |event|
      result = super(event)
      session.buffer_manager.write("sample.rb", "def broken(\n") if event[:event] == "quality_action_started"
      result
    end

    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["sample.rb"] })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["ok"]
    assert_equal ["puts 'valid'\n"], checked_contents
    assert_equal "def broken(\n", @session.buffer_manager.read("sample.rb")
    assert_equal "def broken(\n", File.read(disk_path)
  ensure
    @session.adapter_registry.unregister("ruby")
  end

  def test_lint_handles_non_file_targets_like_missing_files
    Dir.mkdir(File.join(@workspace, "directory.rb"))
    File.mkfifo(File.join(@workspace, "pipe.rb"))

    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["missing.rb"] })
    assert_equal 200, last_response.status
    missing = JSON.parse(last_response.body)
    assert_equal false, missing["ok"]
    assert_equal "missing.rb: file not found", missing["output"]

    ["directory.rb", "pipe.rb"].each do |path|
      post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: [path] })
      assert_equal 200, last_response.status, "Expected no 500 for #{path}: #{last_response.body}"
      body = JSON.parse(last_response.body)
      assert_equal false, body["ok"]
      assert_equal [path], body["checked"]
      assert_equal missing["exit_code"], body["exit_code"]
      assert_equal "#{path}: file not found", body["output"]
    end
  end

  def test_lint_reconfines_disk_target_before_reading_after_symlink_swap
    disk_path = File.join(@workspace, "sample.rb")
    File.write(disk_path, "puts 'safe'\n")
    outside = File.join(@workspace_two, "outside.rb")
    File.write(outside, "def broken(\n\e[32msecret\e[0m\n")

    checked_contents = []
    adapter = Object.new
    adapter.define_singleton_method(:verifies_file_path?) { true }
    adapter.define_singleton_method(:check_syntax) do |file_path|
      checked_contents << File.read(file_path)
      { ok: true, exit_code: 0, output: "ok" }
    end
    @session.adapter_registry.register("ruby", adapter)

    # Swap the captured disk target for an out-of-root symlink after the
    # buffer snapshot is taken but before dispatch reads the file.
    broadcaster = @session.broadcaster
    broadcaster.define_singleton_method(:publish) do |event|
      result = super(event)
      if event[:event] == "quality_action_started"
        File.delete(disk_path)
        File.symlink(outside, disk_path)
      end
      result
    end

    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["sample.rb"] })
    assert_equal 422, last_response.status
    assert_empty checked_contents, "Out-of-root symlink target must never be read by the syntax checker"
    refute_includes last_response.body, "secret"
    assert_equal "def broken(\n\e[32msecret\e[0m\n", File.read(outside)
  ensure
    @session.adapter_registry.unregister("ruby")
  end

  def test_format_reconfines_path_after_snapshot_capture
    disk_path = File.join(@workspace, "fmt.rb")
    File.write(disk_path, "original = 1\n")
    @session.buffer_manager.write("fmt.rb", "a=1\nputs a\n")
    outside = File.join(@workspace_two, "outside.rb")
    File.write(outside, "def broken(\n")

    broadcaster = @session.broadcaster
    broadcaster.define_singleton_method(:publish) do |event|
      result = super(event)
      if event[:event] == "quality_action_started"
        File.delete(disk_path)
        File.symlink(outside, disk_path)
      end
      result
    end

    post_json("/sessions/rec-session/quality_actions", { action: "format", paths: ["fmt.rb"] })
    assert_equal 422, last_response.status
    assert_equal "def broken(\n", File.read(outside)
  end

  def test_format_stages_ruby_autocorrect_in_memory_without_disk_write
    disk_path = File.join(@workspace, "fmt.rb")
    File.write(disk_path, "original = 1\n")
    @session.buffer_manager.write("fmt.rb", "a=1\nputs a\n")

    post_json("/sessions/rec-session/quality_actions", { action: "format", paths: ["fmt.rb"] })
    assert_equal 200, last_response.status
    body = JSON.parse(last_response.body)
    assert_equal true, body["ok"], "Unexpected format output: #{body['output']}"
    assert_equal ["fmt.rb"], body["formatted"]
    assert_equal "original = 1\n", File.read(disk_path)
    assert_equal "a = 1\nputs a\n", @session.buffer_manager.read("fmt.rb")
    refute_includes @session.buffer_manager.read("fmt.rb"), "===================="

    post_json("/sessions/rec-session/quality_actions", { action: "format", paths: ["hello.txt"] })
    assert_equal 200, last_response.status
    assert_equal false, JSON.parse(last_response.body)["ok"]
    assert_equal "original\n", File.read(@file_path)
  end

  def test_format_uses_snapshot_and_does_not_overwrite_concurrent_buffer_edit
    disk_path = File.join(@workspace, "fmt.rb")
    File.write(disk_path, "original = 1\n")
    @session.buffer_manager.write("fmt.rb", "a=1\nputs a\n")

    stdin_seen = nil
    service = Rubik::Web::QualityActionService.new(@session)
    service.define_singleton_method(:run_with_stdin) do |_argv, stdin_text|
      stdin_seen = stdin_text
      @session.buffer_manager.write("fmt.rb", "concurrent edit\n")
      marker = "\n#{Rubik::Web::QualityActionService::FORMAT_SEPARATOR}\n"
      { ok: true, exit_code: 0, stdout: "report#{marker}a = 1\nputs a\n", output: "report" }
    end

    result = service.run("format", paths: ["fmt.rb"])
    assert_equal "a=1\nputs a\n", stdin_seen
    assert_equal true, result[:ok]
    assert_equal [], result[:formatted]
    assert_includes result[:output], "Skipped: buffer changed concurrently"
    assert_equal "concurrent edit\n", @session.buffer_manager.read("fmt.rb")
    assert_equal "original = 1\n", File.read(disk_path)
  end

  def test_quality_actions_isolate_concurrent_workspaces_by_root_dir
    write_rakefile(@workspace, 'File.write("cwd.txt", Dir.pwd)')
    write_rakefile(@workspace_two, 'File.write("cwd.txt", Dir.pwd)')
    second = @session_manager.create(id: "rec-session-two", root_dir: @workspace_two)

    post_json("/sessions/rec-session/quality_actions", { action: "test" })
    assert_equal 200, last_response.status
    post_json("/sessions/rec-session-two/quality_actions", { action: "test" })
    assert_equal 200, last_response.status

    assert_equal @workspace, File.read(File.join(@workspace, "cwd.txt"))
    assert_equal @workspace_two, File.read(File.join(@workspace_two, "cwd.txt"))
    refute_equal second.root_dir, @session.root_dir
  end

  def test_snapshot_with_out_of_root_path_is_refused_by_listing_undo_and_rollback
    outside = File.join(@workspace_two, "sentinel.txt")
    File.write(outside, "untouched\n")
    @session.buffer_manager.write("hello.txt", "safe edit\n")
    safe_id = @session.snapshot_store.snapshots.first.id
    malicious = Rubik::Buffer::Snapshot.new(
      id: "abcdef123456",
      files: { "../#{File.basename(@workspace_two)}/sentinel.txt" => "pwned\n" }
    )
    @session.snapshot_store.snapshots << malicious

    get "/sessions/rec-session/buffer/snapshots", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 422, last_response.status

    post_json("/sessions/rec-session/buffer/undo", {})
    assert_equal 422, last_response.status
    assert_equal "safe edit\n", @session.buffer_manager.read("hello.txt")

    post_json("/sessions/rec-session/buffer/rollback", { snapshot_id: safe_id })
    assert_equal 422, last_response.status
    assert_equal "untouched\n", File.read(outside)
    assert_equal "safe edit\n", @session.buffer_manager.read("hello.txt")
  ensure
    @session.snapshot_store.snapshots.reject! { |snap| snap.id == "abcdef123456" }
  end

  def test_error_messages_redact_secret_shaped_text
    secret = "sk-live-secret-5555555555"
    post_json("/sessions/rec-session/quality_actions", { action: "lint", paths: ["../../#{secret}.rb"] })
    assert_equal 422, last_response.status
    refute_includes last_response.body, secret
  end

  def test_quality_actions_and_recovery_refuse_mutation_while_turn_active
    @session.instance_variable_set(:@turn_active, true)
    post_json("/sessions/rec-session/quality_actions", { action: "test" })
    assert_equal 409, last_response.status
    post_json("/sessions/rec-session/buffer/undo", {})
    assert_equal 409, last_response.status
    post_json("/sessions/rec-session/buffer/auto_apply", { mode: "always" })
    assert_equal 409, last_response.status
    assert_equal "manual", @session.auto_apply_mode
  ensure
    @session.instance_variable_set(:@turn_active, false)
  end

  def test_index_exposes_buffer_recovery_and_quality_controls
    get "/", {}, { "HTTP_HOST" => "127.0.0.1" }
    assert_equal 200, last_response.status
    body = last_response.body
    ["btn-buffer-undo", "btn-buffer-rollback", "buffer-snapshot-select", "buffer-auto-apply",
     "btn-quality-test", "btn-quality-lint", "btn-quality-format", "quality-output"].each do |id|
      assert_includes body, %(id="#{id}"), "Missing control #{id}"
    end
    assert_match(%r{<option value="manual" selected>Manual</option>}, body)
    refute_match(%r{(?:src|href)\s*=\s*["']https?://}i, body)
  end
end
