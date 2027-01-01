# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require_relative "test_helper"
require_relative "support/scripted_provider"

class TestSession < Minitest::Test
  def setup
    @workspace_dir = Dir.mktmpdir("rubik-web-workspace-")
    @snapshot_dir = Dir.mktmpdir("rubik-web-snapshots-")
  end

  def teardown
    FileUtils.rm_rf(@workspace_dir) if @workspace_dir && Dir.exist?(@workspace_dir)
    FileUtils.rm_rf(@snapshot_dir) if @snapshot_dir && Dir.exist?(@snapshot_dir)
  end

  def test_session_boots_with_snapshot_store_and_does_not_touch_ambient_globals
    prev_shell = Rubik.current_shell
    prev_runtime = Rubik.runtime_manager

    provider = ScriptedProvider.new(["hello"])
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    assert_equal File.expand_path(@workspace_dir), session.root_dir
    assert_instance_of Rubik::Buffer::Manager, session.buffer_manager
    assert_instance_of Rubik::Buffer::SnapshotStore, session.buffer_manager.snapshot_store
    assert_same session.snapshot_store, session.buffer_manager.snapshot_store
    assert_instance_of Rubik::Context::Index, session.context_index
    assert_instance_of Rubik::Tools::Registry, session.tool_registry
    assert_instance_of Rubik::Runtime::Manager, session.runtime_manager
    if prev_shell.nil?
      assert_nil Rubik.current_shell
    else
      assert_same prev_shell, Rubik.current_shell
    end
    if prev_runtime.nil?
      assert_nil Rubik.runtime_manager
    else
      assert_same prev_runtime, Rubik.runtime_manager
    end
  ensure
    session&.dispose!
  end

  def test_runtime_context_binds_session_shell_coeffect
    provider = ScriptedProvider.new(["ok"])
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    shell = Rubik::Coeffects.get(session.runtime_manager.context, Rubik::Coeffects::SHELL)
    assert_same session.shell, shell
    assert_equal session.id, shell.recorder.session_id
  ensure
    session&.dispose!
  end

  def test_run_turn_streams_steps_and_preserves_history_across_turns
    provider = ScriptedProvider.new(["First reply", "Second reply"])
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    steps = []
    first = session.run_turn("Hello", on_step: ->(ev) { steps << ev })
    second = session.run_turn("Follow up")

    assert_kind_of Hash, first
    assert_kind_of Hash, second
    refute_empty steps
    assert_equal 2, provider.calls.size

    history = session.conversation_history
    assert_equal 4, history.size
    assert_equal "Hello", history[0][:content]
    assert_equal "First reply", history[1][:content]
    assert_equal "Follow up", history[2][:content]
    assert_equal "Second reply", history[3][:content]

    second_call_messages = provider.calls[1][:messages]
    assert(second_call_messages.any? { |m| m[:role] == "assistant" && m[:content].to_s.include?("First reply") })
  ensure
    session&.dispose!
  end

  def test_user_prompt_is_recorded_before_the_turn_finishes
    session = Rubik::Web::Session.new(root_dir: @workspace_dir, provider: ScriptedProvider.new([]), snapshot_dir: @snapshot_dir)
    seen = nil
    session.define_singleton_method(:run_loop_with_cleanup) do |*_args, **_kw|
      seen = conversation_history
      raise "provider failed"
    end

    assert_raises(RuntimeError) { session.run_turn("Still here after refresh") }

    assert_equal [{ role: "user", content: "Still here after refresh" }], seen
    assert_equal [{ role: "user", content: "Still here after refresh" }], session.conversation_history
  ensure
    session&.dispose!
  end

  def test_conversation_history_is_isolated_from_external_mutation
    session = Rubik::Web::Session.new(root_dir: @workspace_dir, provider: ScriptedProvider.new(["Reply"]), snapshot_dir: @snapshot_dir)
    loaded = +"Loaded content"
    session.load_history!([{ role: "user", content: loaded }])
    loaded << " mutated at insert"

    assert_equal [{ role: "user", content: "Loaded content" }], session.conversation_history

    external = session.conversation_history
    external[0][:content] << " mutated at read"
    external[0][:content].replace("replaced")

    assert_equal "Loaded content", session.conversation_history.first[:content]

    prompt = +"Prompt content"
    session.run_turn(prompt)
    prompt << " mutated after turn"

    assert_equal "Prompt content", session.conversation_history[1][:content]
    assert_equal "Reply", session.conversation_history[2][:content]
  ensure
    session&.dispose!
  end

  def test_concurrent_turn_raises_turn_in_progress_error
    entered = Queue.new
    release = Queue.new

    slow_provider = ScriptedProvider.new(
      [
        lambda { |_messages, _opts|
          entered << true
          release.pop
          "Slow done"
        }
      ]
    )

    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: slow_provider,
      snapshot_dir: @snapshot_dir
    )

    worker = Thread.new { session.run_turn("First turn") }
    entered.pop

    assert_predicate session, :turn_active?
    assert_raises(Rubik::Web::Session::TurnInProgressError) do
      session.run_turn("Concurrent turn")
    end

    release << true
    worker.join
    refute_predicate session, :turn_active?
  ensure
    release << true if release.empty?
    worker&.join(2)
    session&.dispose!
  end

  def test_dispose_is_idempotent_and_cleans_up_resources
    disposed_hooks = []
    provider = ScriptedProvider.new(["ok"])
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )
    session.context.on_dispose { disposed_hooks << :cleaned }

    assert_nil session.dispose!
    assert_predicate session, :disposed?
    assert_predicate session.runtime_manager, :disposed?
    assert_equal [:cleaned], disposed_hooks

    assert_nil session.dispose!
    assert_equal [:cleaned], disposed_hooks

    assert_raises(Rubik::Web::Session::DisposedError) do
      session.run_turn("After dispose")
    end
  end

  def test_session_manager_lifecycle_and_dispose_all
    provider = ScriptedProvider.new(["ok"])
    manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    s1 = manager.default_session
    assert_same s1, manager.default_session
    assert_same s1, manager[s1.id]
    assert_same s1, manager.fetch(s1.id)

    s2 = manager.create(root_dir: @workspace_dir, id: "custom-2")
    assert_equal 2, manager.size
    assert_same s2, manager["custom-2"]

    deleted = manager.delete("custom-2")
    assert_same s2, deleted
    assert_predicate s2, :disposed?
    assert_nil manager["custom-2"]
    assert_equal 1, manager.size

    assert_equal 1, manager.dispose_all!
    assert_predicate s1, :disposed?
    assert_equal 0, manager.size
    assert_equal 0, manager.dispose_all!
  end

  def test_status_reports_atomic_session_metadata
    provider = ScriptedProvider.new(["Reply"])
    session = Rubik::Web::Session.new(
      id: "status-sess",
      root_dir: @workspace_dir,
      provider: provider,
      model: "test-model",
      role: "coder",
      snapshot_dir: @snapshot_dir
    )

    initial = session.status
    assert_equal "status-sess", initial[:id]
    assert_equal File.expand_path(@workspace_dir), initial[:root_dir]
    assert_equal "test-model", initial[:model]
    assert_equal "coder", initial[:role]
    assert_equal false, initial[:turn_active]
    assert_equal false, initial[:cancel_requested]
    assert_equal false, initial[:disposed]
    assert_equal 0, initial[:history_size]

    session.run_turn("Hello")
    after_turn = session.status
    assert_equal 2, after_turn[:history_size]
    assert_equal false, after_turn[:turn_active]

    session.dispose!
    assert_equal true, session.status[:disposed]
  ensure
    session&.dispose!
  end

  def test_session_manager_create_duplicate_id_disposes_replaced_session
    provider = ScriptedProvider.new(["ok"])
    manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    first = manager.create(id: "dup-id")
    second = manager.create(id: "dup-id")

    refute_same first, second
    assert_predicate first, :disposed?
    refute_predicate second, :disposed?
    assert_same second, manager["dup-id"]
    assert_equal 1, manager.size
  ensure
    manager&.dispose_all!
  end

  def test_session_manager_default_session_is_thread_safe
    provider = ScriptedProvider.new(["ok"])
    manager = Rubik::Web::SessionManager.new(
      default_root_dir: @workspace_dir,
      provider: provider,
      snapshot_dir: @snapshot_dir
    )

    results = Array.new(6) do
      Thread.new { manager.default_session }
    end.map(&:value)

    assert_equal 1, results.uniq.size
    assert_equal 1, manager.size
    refute_predicate results.first, :disposed?
  ensure
    manager&.dispose_all!
  end

  def test_turns_persist_to_session_file_and_resume_appends_to_it
    sessions_dir = File.join(@workspace_dir, "sessions")
    first = Rubik::Web::Session.new(root_dir: @workspace_dir, id: "persist_1", provider: ScriptedProvider.new(["hi back"]),
                                    snapshot_dir: @snapshot_dir, sessions_dir: sessions_dir)
    first.run_turn("Hello")
    first.dispose!

    file = File.join(sessions_dir, "persist_1.jsonl")
    assert_includes File.read(file), "Hello"

    resumed = Rubik::Web::Session.new(root_dir: @workspace_dir, id: "persist_1", provider: ScriptedProvider.new(["again"]),
                                      snapshot_dir: @snapshot_dir, sessions_dir: sessions_dir)
    resumed.run_turn("Second")
    resumed.dispose!

    contents = File.read(file)
    assert_includes contents, "Hello"
    assert_includes contents, "Second"
    assert_includes contents, "again"
  ensure
    first&.dispose!
    resumed&.dispose!
  end

  def test_shell_facade_syncs_context_and_ast_for_auto_apply
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: ScriptedProvider.new(["ok"]),
      snapshot_dir: @snapshot_dir
    )

    session.buffer_manager.write("hello.rb", "def greet\n  :hi\nend\n")
    applied = Rubik::Orchestrator::AutoApply.apply_and_sync(session.buffer_manager, session.shell)

    assert_equal ["hello.rb"], applied
    assert_equal "def greet\n  :hi\nend\n", File.read(File.join(@workspace_dir, "hello.rb"))
    assert session.context_index.files.key?("hello.rb")
    assert session.ast_graph.indexed?(File.join(@workspace_dir, "hello.rb"))
    assert_includes session.ast_graph.symbols.keys, "greet"
    assert File.exist?(session.cache_store.cache_path)
    assert_includes session.cache_store.load.keys, File.join(@workspace_dir, "hello.rb")
  ensure
    session&.dispose!
  end

  def test_shell_facade_sync_context_and_ast_notifies_enabled_lsp_manager
    File.write(File.join(@workspace_dir, "existing.rb"), "puts 1\n")
    events = []
    lsp = Object.new
    lsp.define_singleton_method(:enabled?) { true }
    lsp.define_singleton_method(:sync_buffer_file) { |rel, content| events << [:sync, rel, content] }
    lsp.define_singleton_method(:did_save_file) { |rel, content| events << [:save, rel, content] }
    lsp.define_singleton_method(:did_close_file) { |rel| events << [:close, rel] }

    buffer_manager = Rubik::Buffer::Manager.new(root_dir: @workspace_dir)
    context_index = Rubik::Context::Index.new(root_dir: @workspace_dir)
    shell = Rubik::Web::Session::ShellFacade.new(
      buffer_manager: buffer_manager,
      context_index: context_index,
      lsp_manager: lsp
    )

    shell.sync_context_and_ast(nil)
    shell.sync_context_and_ast([])
    assert_empty events

    shell.sync_context_and_ast(["existing.rb", "deleted.rb"])
    assert_equal [
      [:sync, "existing.rb", "puts 1\n"],
      [:save, "existing.rb", "puts 1\n"],
      [:close, "deleted.rb"]
    ], events
  end

  def test_shell_facade_sync_context_and_ast_skips_disabled_lsp_manager
    FileUtils.mkdir_p(File.join(@workspace_dir, ".rubik"))
    File.write(File.join(@workspace_dir, "existing.rb"), "def greet; end\n")
    called = []
    lsp = Object.new
    lsp.define_singleton_method(:enabled?) { false }
    lsp.define_singleton_method(:sync_buffer_file) { |*args| called << args }
    lsp.define_singleton_method(:did_save_file) { |*args| called << args }
    lsp.define_singleton_method(:did_close_file) { |*args| called << args }

    buffer_manager = Rubik::Buffer::Manager.new(root_dir: @workspace_dir)
    context_index = Rubik::Context::Index.new(root_dir: @workspace_dir)
    ast_graph = Rubik::AST::Graph.new
    cache_store = Rubik::AST::CacheStore.new(root_dir: @workspace_dir, home_dir: @workspace_dir)
    shell = Rubik::Web::Session::ShellFacade.new(
      buffer_manager: buffer_manager,
      context_index: context_index,
      ast_graph: ast_graph,
      cache_store: cache_store,
      lsp_manager: lsp
    )

    shell.sync_context_and_ast(["existing.rb"])
    assert_empty called
    assert ast_graph.indexed?(File.join(@workspace_dir, "existing.rb"))
    assert context_index.files.key?("existing.rb")
    assert_includes cache_store.load.keys, File.join(@workspace_dir, "existing.rb")
  end

  def test_shell_facade_sync_context_and_ast_indexes_existing_and_removes_deleted_files
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: ScriptedProvider.new(["ok"]),
      snapshot_dir: @snapshot_dir
    )
    full_path = File.join(@workspace_dir, "sample.rb")
    File.write(full_path, "class Sample; end\n")

    assert_nil session.shell.sync_context_and_ast(nil)
    assert_nil session.shell.sync_context_and_ast([])
    refute session.ast_graph.indexed?(full_path)

    session.shell.sync_context_and_ast(["sample.rb"])
    assert session.ast_graph.indexed?(full_path)
    assert_includes session.ast_graph.symbols.keys, "Sample"
    assert_includes session.cache_store.load.keys, full_path

    File.delete(full_path)
    session.shell.sync_context_and_ast(["sample.rb"])
    refute session.ast_graph.indexed?(full_path)
    refute session.context_index.files.key?("sample.rb")
    assert_empty session.cache_store.load
  ensure
    session&.dispose!
  end

  def test_explicit_buffer_apply_syncs_context_and_ast
    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: ScriptedProvider.new(["ok"]),
      snapshot_dir: @snapshot_dir
    )
    session.buffer_manager.write("applied.rb", "def applied_method; end\n")

    result = Rubik::Web::BufferService.new(session).apply

    assert_equal ["applied.rb"], result[:applied]
    assert_equal "def applied_method; end\n", File.read(File.join(@workspace_dir, "applied.rb"))
    assert session.context_index.files.key?("applied.rb")
    assert session.ast_graph.indexed?(File.join(@workspace_dir, "applied.rb"))
    assert_includes session.ast_graph.symbols.keys, "applied_method"
    assert_includes session.cache_store.load.keys, File.join(@workspace_dir, "applied.rb")
  ensure
    session&.dispose!
  end

  def test_session_boots_when_ast_cache_is_corrupt
    cache_dir = File.join(@workspace_dir, ".rubik", "cache")
    FileUtils.mkdir_p(cache_dir)
    File.write(File.join(cache_dir, "ast_index.json"), "{corrupt json")

    session = Rubik::Web::Session.new(
      root_dir: @workspace_dir,
      provider: ScriptedProvider.new(["ok"]),
      snapshot_dir: @snapshot_dir
    )

    refute session.disposed?
    assert_equal 0, session.ast_graph.symbol_count
    assert_empty session.cache_store.load
  ensure
    session&.dispose!
  end
end
