# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"
require_relative "support/scripted_provider"

# Integration coverage for the shared Storage plane (#17): Storage::Service,
# Vakanuvis chronicler, TURN_FINISHED emission, and Storage::Layout alignment.
class TestStoragePlane < Minitest::Test
  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-storage-ws-")
    @home_dir = Dir.mktmpdir("rubik-web-storage-home-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-storage-snap-")
    @storage_root = File.join(@home_dir, "rubikstorage")
    @sessions = []
  end

  def teardown
    @sessions.each(&:dispose!)
    [@workspace_dir, @home_dir, @snapshot_dir].each do |dir|
      FileUtils.rm_rf(dir) if dir && Dir.exist?(dir)
    end
  end

  def test_storage_and_show_file_tools_resolve_rubik_storage_uris
    session = build_session
    names = session.tool_registry.schemas.map { |schema| schema[:name] }

    assert_includes names, "storage"
    assert_includes names, "show_file"
    assert_same session.storage_store, session.context.get(Rubik::Coeffects::STORAGE_STORE)

    put = session.tool_registry.get("storage").execute(
      { "action" => "put", "type" => "note", "title" => "Integration note", "body" => "Durable body text" }
    )
    assert_ok put
    uri = put[%r{URI: (rubik://storage/\S+)}, 1]
    refute_nil uri

    index = session.tool_registry.get("read_file").execute({ "path" => "rubik://storage/index" })
    assert_ok index
    assert_includes index, "note"

    record = session.tool_registry.get("read_file").execute({ "path" => uri })
    assert_ok record
    assert_includes record, "Durable body text"

    shown = session.tool_registry.get("show_file").execute({ "path" => uri })
    assert_ok shown
  end

  def test_vakanuvis_binds_records_recalls_and_chronicles_root_turns
    with_env("RUBIK_VAKANUIS_FORCE" => "1") do
      config = build_config("subagents.vakanuvis.distiller" => false, "subagents.vakanuvis.auto_digest" => false)
      session = build_session(config: config)
      harness = session.vakanuvis_harness

      refute_nil harness
      assert_same harness, session.context.get(Rubik::Coeffects::VAKANUIS)
      assert_same session.subagent_supervisor, harness.supervisor
      assert_includes session.tool_registry.schemas.map { |s| s[:name] }, "vakanuvis"

      tool = session.tool_registry.get("vakanuvis")
      recorded = tool.execute({ "action" => "record", "topic" => "Web storage", "body" => "Web sessions share the storage plane." })
      assert_ok recorded
      recalled = tool.execute({ "action" => "recall", "query" => "Web storage" })
      assert_ok recalled
      assert_includes recalled, "Web sessions share the storage plane."

      secret = "sk-ant-#{'a' * 24}"
      session.run_turn("api_key=#{secret} please help")
      session.event_bus.drain!
      annal = wait_until(timeout: 3.0, message: "Vakanuvis did not chronicle the root turn") do
        text = Dir.glob(File.join(@storage_root, "*", "store", "note.jsonl")).flat_map { |f| File.readlines(f) }.join
        text if text.include?("turn 1")
      end
      refute_includes annal, secret

      worker = harness.instance_variable_get(:@worker)
      session.dispose!
      assert_predicate harness, :stopped?
      refute_predicate worker, :alive?
    end
  end

  def test_vakanuvis_armor_keeps_tool_hidden_under_rubik_test
    session = build_session

    assert_nil session.vakanuvis_harness
    assert_nil session.context.get(Rubik::Coeffects::VAKANUIS)
    refute_includes session.tool_registry.schemas.map { |s| s[:name] }, "vakanuvis"
  end

  def test_root_turn_emits_single_turn_finished_payload
    session = build_session
    events = []
    session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| events << payload }

    session.run_turn("Summarize the plan")
    session.event_bus.drain!

    assert_equal 1, events.size
    payload = events.first
    assert_equal [:kind, :prompt, :outcome, :tools, :tokens].sort, payload.keys.sort
    assert_equal "success", payload[:kind]
    assert_equal "Summarize the plan", payload[:prompt]
    assert_equal "OK", payload[:outcome]
    assert_kind_of Integer, payload[:tokens]
  end

  def test_turn_finished_redacts_secrets_before_chronicling
    session = build_session
    events = []
    session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| events << payload }
    secret = "sk-ant-#{'b' * 24}"

    session.run_turn("Use api_key=#{secret}")
    session.event_bus.drain!

    assert_equal 1, events.size
    refute_includes events.first[:prompt], secret
  end

  def test_default_recorder_dir_aligns_with_sessions_dir_for_and_history_service
    config = build_config("storage.absorb_artifacts" => true, "storage.project" => "web-alignment")
    expected_dir = Rubik::Storage::Layout.sessions_dir_for(@workspace_dir, config)
    manager = Rubik::Web::SessionManager.new(default_root_dir: @workspace_dir, config: config, snapshot_dir: @snapshot_dir)
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir, id: "align_sess_1", config: config,
      snapshot_dir: @snapshot_dir, provider: ScriptedProvider.new(["Aligned reply"])
    )
    @sessions << session

    assert_equal File.expand_path(expected_dir), File.expand_path(File.dirname(session.recorder.session_file))
    session.run_turn("Alignment check")

    history = Rubik::Web::HistoryService.new(session_manager: manager, config: config)
    assert_includes history.list_sessions.map { |s| s[:id] }, "align_sess_1"
    transcript = history.read_transcript("align_sess_1")
    assert_equal "persisted", transcript[:source]
    roles = transcript[:messages].map { |m| m[:role] }
    assert_equal ["user", "assistant"], roles
    assert_equal "Alignment check", transcript[:messages].first[:content]
    assert_equal "Aligned reply", transcript[:messages].last[:content]
    assert File.exist?(File.join(expected_dir, "align_sess_1.jsonl"))
  end

  def test_explicit_sessions_dir_overrides_layout_default
    custom_dir = File.join(@home_dir, "custom-sessions")
    config = build_config("storage.absorb_artifacts" => true)
    session = build_session(config: config, sessions_dir: custom_dir)

    assert_equal custom_dir, File.dirname(session.recorder.session_file)
  end

  def test_storage_disabled_keeps_storage_tools_hidden
    session = build_session(config: build_config("storage.enabled" => false))
    names = session.tool_registry.schemas.map { |s| s[:name] }

    assert_nil session.storage_store
    assert_nil session.context.get(Rubik::Coeffects::STORAGE_STORE)
    refute_includes names, "storage"
    refute_includes names, "show_file"
    refute_includes names, "vakanuvis"
  end

  def test_turn_finished_survives_nil_loop_activity
    session = build_session
    events = []
    session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| events << payload }
    fake_loop = Object.new
    fake_loop.define_singleton_method(:activity) { nil }
    session.define_singleton_method(:run_loop_with_cleanup) do |*_args, **_kw|
      { output: "OK", loop_instance: fake_loop, tokens: { input: 5, output: 3 } }
    end

    session.run_turn("Still recorded")
    session.event_bus.drain!

    assert_equal 1, events.size
    assert_equal "success", events.first[:kind]
    assert_equal "Still recorded", events.first[:prompt]
    assert_equal "OK", events.first[:outcome]
    assert_equal "", events.first[:tools]
    assert_equal 8, events.first[:tokens]
  end

  def test_cancelled_turn_does_not_emit_turn_finished
    session = build_session
    events = []
    session.event_bus.subscribe(Rubik::Events::TURN_FINISHED) { |payload| events << payload }
    session.define_singleton_method(:record_assistant_reply!) do |result|
      cancel_turn
      super(result)
    end

    assert_raises(Rubik::Web::Session::TurnCancelledError) { session.run_turn("Cancel me") }
    session.event_bus.drain!

    assert_empty events
  end

  private

  def assert_ok(output)
    refute(output.is_a?(Rubik::ToolOutput) && output.error?, output)
  end

  def with_env(vars)
    previous = vars.transform_values { |key| ENV.fetch(key, nil) }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def build_config(overrides = {})
    config = Rubik::Config.new(root_dir: @workspace_dir, home_dir: @home_dir)
    config.set("storage.root", @storage_root)
    overrides.each { |key, value| config.set(key, value) }
    config
  end

  def build_session(config: nil, sessions_dir: nil)
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      config: config || build_config,
      sessions_dir: sessions_dir,
      snapshot_dir: @snapshot_dir,
      provider: ScriptedProvider.new(["OK"])
    )
    @sessions << session
    session
  end
end
