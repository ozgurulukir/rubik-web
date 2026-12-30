# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class TestFrontendInteractions < Minitest::Test
  include Rack::Test::Methods

  def setup
    @tmpdir = Dir.mktmpdir("rubik-web-frontend-")
    @session_manager = Rubik::Web::SessionManager.new(default_root_dir: @tmpdir)
    @app_class = Rubik::Web::App.build(session_manager: @session_manager)
  end

  def teardown
    @session_manager.dispose_all!
    FileUtils.rm_rf(@tmpdir)
  end

  def app
    @app_class.app
  end

  def test_diff_viewer_contains_line_numbers_and_scrolls_internally
    diff_css = File.read(File.expand_path("../public/css/diff.css", __dir__))
    relative_rules = diff_css.scan(/([^{}]*)\{[^}]*position:\s*relative;[^}]*\}/m).flatten.join("\n")
    assert_includes relative_rules, ".diff-viewer .d2h-file-diff",
                    "Expected .d2h-file-diff to establish a positioning context"
    assert_includes relative_rules, ".diff-viewer .d2h-file-side-diff",
                    "Expected .d2h-file-side-diff to establish a positioning context"

    buffer_js = File.read(File.expand_path("../public/js/buffer.js", __dir__))
    assert_includes buffer_js, "viewer.getClientRects().length === 0"
    assert_includes buffer_js, "viewer.clientTop"
    assert_includes buffer_js, "viewer.scrollTo("
    assert_includes buffer_js, 'openPaneTab("changes")'
    assert_includes buffer_js, "closeMobileSidebar();"
    refute_includes buffer_js, "scrollIntoView("
  end

  def test_focus_and_scroll_helpers_avoid_ancestor_scrolling
    public_root = File.expand_path("../public/js", __dir__)

    composer_js = File.read(File.join(public_root, "composer.js"))
    refute_includes composer_js, "scrollIntoView("
    assert_includes composer_js, "menu.getClientRects().length === 0"
    assert_includes composer_js, "menu.scrollTop"

    palette_js = File.read(File.join(public_root, "palette.js"))
    assert_includes palette_js, "els.historySearch.focus({ preventScroll: true })"
    assert_includes palette_js, "scroller.scrollTop = 0"

    sidebar_js = File.read(File.join(public_root, "sidebar.js"))
    assert_includes sidebar_js, "els.btnNewSession.focus({ preventScroll: true })"
  end

  def test_diff_file_lookup_handles_renames_and_exact_priority
    buffer_js = File.read(File.expand_path("../public/js/buffer.js", __dir__))
    assert_includes buffer_js, 'const RENAME_ARROW = " → ";'
    assert_includes buffer_js, "function findEnclosingBracePair("
    assert_includes buffer_js, "function expandRenameHeader("

    fn_body = buffer_js[/export function findDiffFileIndex\([^)]*\)\s*\{(.*?)\n\}/m, 1]
    refute_nil fn_body, "Expected findDiffFileIndex function body in buffer.js"
    assert_includes fn_body, "if (!relPath) return -1;"

    exact_pos = fn_body.index("t === relPath")
    rename_pos = fn_body.index("expandRenameHeader(t).includes(relPath)")
    suffix_pos = fn_body.index("t.endsWith(`/${relPath}`)")
    rename_suffix_pos = fn_body.index("expandRenameHeader(t).some(")
    substr_pos = fn_body.index("t.includes(relPath)")
    [exact_pos, rename_pos, suffix_pos, rename_suffix_pos, substr_pos].each { |pos| refute_nil pos }
    assert exact_pos < rename_pos && rename_pos < suffix_pos &&
           suffix_pos < rename_suffix_pos && rename_suffix_pos < substr_pos,
           "Expected findDiffFileIndex priority: exact < rename < suffix < rename-suffix < substring"
  end

  # Issue #51: a target=_blank preserved by the inline-HTML sanitizer must
  # always carry rel="noopener noreferrer" (tabnabbing defense-in-depth),
  # matching the outer link renderer. Scoped to sanitizeInlineHtml so the
  # renderer's pre-existing forced rel cannot satisfy this accidentally.
  def test_markdown_sanitizer_forces_noopener_noreferrer_for_blank_targets
    markdown_js = File.read(File.expand_path("../public/js/markdown.js", __dir__))

    sanitizer = markdown_js[/^function sanitizeInlineHtml\(html\) \{.*?^\}/m]
    refute_nil sanitizer, "Expected sanitizeInlineHtml in markdown.js"

    assert_match(/attrName === "target" && value\.trim\(\)\.toLowerCase\(\) === "_blank"/, sanitizer)
    # Anchor-scoped: target is only meaningful on <a>, and the forced rel
    # replaces any author-supplied rel so it cannot weaken the guard.
    assert_includes sanitizer, 'if (safe && name === "a" && opensBlank)'
    assert_includes sanitizer, "safeAttrs.splice(i, 1)"
    assert_includes sanitizer, 'rel="noopener noreferrer"'

    # Existing sanitizer guards stay intact: the URL scheme check and the
    # allowed tag/attr sets are unchanged by the rel forcing.
    assert_includes sanitizer, "!sanitizeUrl(value)"
    assert_includes markdown_js, 'const LABEL_ALLOWED_TAGS = new Set(["strong", "em", "del", "code", "br", "a", "img"]);'
    assert_includes markdown_js, 'const LABEL_ALLOWED_ATTRS = new Set(["href", "src", "rel", "target", "alt", "loading"]);'

    # The outer link renderer already forces the same rel on its own
    # target=_blank anchors; keep that behavior pinned too.
    assert_includes markdown_js, '<a href="${escapeHtml(href)}" rel="noopener noreferrer" target="_blank">${label}</a>'
  end

  # Issue #53: dead-state hygiene bundle — resolveApprovalCard must drop the
  # approvalCards entry, pagehide must disconnect like beforeunload, the
  # palette must focus its input exactly once per open, and the transcript
  # must render tool cards through the shared _tool_card partial.
  def test_dead_state_hygiene_for_approvals_events_and_palette
    public_root = File.expand_path("../public/js", __dir__)

    approvals_js = File.read(File.join(public_root, "approvals.js"))
    resolver = approvals_js[/export function resolveApprovalCard\(data\) \{.*?\n\}/m]
    refute_nil resolver, "Expected resolveApprovalCard in approvals.js"
    assert_includes resolver, "state.approvalCards.delete(id)"

    main_js = File.read(File.join(public_root, "main.js"))
    assert_includes main_js, 'window.addEventListener("beforeunload", disconnectEvents)'
    assert_includes main_js, 'window.addEventListener("pagehide", disconnectEvents)'

    palette_js = File.read(File.join(public_root, "palette.js"))
    opener = palette_js[/export function openPalette\(\) \{.*?\n\}/m]
    refute_nil opener, "Expected openPalette in palette.js"
    assert_equal 1, opener.scan("focusPaletteInput()").length,
                 "Expected openPalette to focus the palette input exactly once"
    refute_includes opener, "els.paletteInput.focus()"
    assert_equal 1, palette_js.scan("els.paletteInput.focus()").length,
                 "Expected a single paletteInput.focus() call site (the guarded helper)"
    assert_includes palette_js, "if (document.activeElement === els.paletteInput) return;"

    context_js = File.read(File.join(public_root, "context.js"))
    refute_includes context_js, "eventSource"
    refute_includes context_js, "subagentsAbort"
    refute_includes context_js, "subagentsRequestSeq"

    Dir.glob(File.join(public_root, "*.js")).each do |path|
      source = File.read(path)
      refute_includes source, "state.eventSource", "#{File.basename(path)} must not reference dead state.eventSource"
      refute_includes source, "state.subagentsAbort", "#{File.basename(path)} must not reference dead state.subagentsAbort"
    end
  end

  # Issue #53: _transcript.erb must not duplicate _tool_card markup inline;
  # it delegates to the shared partial, and transcript output is unchanged
  # (no data-hydrated on transcript cards, escaped paired output present).
  def test_transcript_renders_tool_cards_via_shared_partial_unchanged
    views_root = File.expand_path("../views", __dir__)
    transcript_erb = File.read(File.join(views_root, "partials", "_transcript.erb"))
    refute_includes transcript_erb, "tool-card-inner"
    refute_includes transcript_erb, 'id="tool-card-'
    assert_includes transcript_erb, 'partial("tool_card", item[:locals])'

    renderer = Rubik::Web::ViewRenderer.new
    session = Struct.new(:id, :root_dir).new("sess_hygiene_53", "/tmp/rubik-web-hygiene-53")
    messages = [
      { "role" => "user", "content" => "Inspect <b>app.rb</b> please" },
      { "role" => "tool_call", "tool" => "read_file", "call_id" => "c53", "args" => { "path" => "app.rb" } },
      { "role" => "tool_result", "tool" => "read_file", "call_id" => "c53", "status" => "ok",
        "output" => "puts :hi <script>x()</script>" }
    ]
    locals = Rubik::Web::PartialPresenters::Timeline.transcript_locals(session, messages)
    # Route adds preview flags (see SessionPartialTimelineRoutes).
    locals[:is_preview] = false
    locals[:preview_session_id] = session.id
    html = renderer.render_partial("transcript", locals)

    assert_equal 1, html.scan('class="tool-card"').length
    refute_includes html, "data-hydrated"
    assert_includes html, "puts :hi"
    refute_includes html, "<script>"
    assert_includes html, "&lt;script&gt;"
    assert_includes html, "is-done"

    # The standalone tool_card partial keeps its hydrated marker for the
    # JS morph path (tools.js checks dataset.hydrated).
    standalone_locals = Rubik::Web::PartialPresenters::Timeline.tool_card_locals(messages[2], is_result: true)
    standalone = renderer.render_partial("tool_card", standalone_locals)
    assert_includes standalone, 'data-hydrated="true"'
    assert_includes standalone, "puts :hi <script>x()</script>".gsub("<script>", "&lt;script&gt;").gsub("</script>", "&lt;/script&gt;")
  end
end
