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

  # Issue #86 (1): an approval_resolved SSE event arriving while the partial
  # GET is in flight must not let pre-resolution HTML append live controls.
  # Tombstones are checked both before reserving and after res.text().
  def test_approval_render_resolve_race_uses_bounded_tombstones
    public_root = File.expand_path("../public/js", __dir__)
    approvals_js = File.read(File.join(public_root, "approvals.js"))
    context_js = File.read(File.join(public_root, "context.js"))

    assert_includes context_js, "resolvedApprovalCards: new Set(),"
    assert_includes approvals_js, "const MAX_RESOLVED_TOMBSTONES = 200;"
    assert_includes approvals_js, "function markResolvedApproval(id)"
    assert_includes approvals_js, "while (tombstones.size > MAX_RESOLVED_TOMBSTONES)"
    assert_includes approvals_js, "tombstones.delete(tombstones.values().next().value);"

    renderer = approvals_js[/export async function renderApprovalCard\(data\) \{.*?\n\}/m]
    resolver = approvals_js[/export function resolveApprovalCard\(data\) \{.*?\n\}/m]
    refute_nil renderer, "Expected renderApprovalCard in approvals.js"
    refute_nil resolver, "Expected resolveApprovalCard in approvals.js"

    assert_includes renderer, "state.resolvedApprovalCards.has(id)"
    assert_includes renderer, "state.approvalCards.set(id, true);"
    assert_includes renderer, "const html = await res.text();"
    assert_includes renderer, "if (state.resolvedApprovalCards.has(id)) {\n      state.approvalCards.delete(id);\n      return;\n    }"
    assert_operator renderer.index("state.resolvedApprovalCards.has(id)"), :<, renderer.index("state.approvalCards.set(id, true);")
    assert_operator renderer.index("const html = await res.text();"), :<, renderer.rindex("if (state.resolvedApprovalCards.has(id))")
    assert_operator renderer.rindex("if (state.resolvedApprovalCards.has(id))"), :<, renderer.index("els.timeline.appendChild(card);")

    # Pin the #53 dead-state hygiene contract while adding tombstones before
    # the early return for in-flight placeholder reservations.
    assert_includes resolver, "state.approvalCards.delete(id)"
    assert_operator resolver.index("state.approvalCards.delete(id)"), :<, resolver.index("markResolvedApproval(id)")
    assert_operator resolver.index("markResolvedApproval(id)"), :<, resolver.index('if (!card || typeof card.querySelectorAll !== "function") {')
  end

  # Issue #86 (2): resolving an approval disables the triggered control and
  # htmx outerHTML swaps drop focus to <body>; move focus to the resolved
  # status badge (or next pending card) and announce via #confirm-live-region.
  def test_approval_resolution_restores_focus_and_announces
    public_root = File.expand_path("../public/js", __dir__)
    approvals_js = File.read(File.join(public_root, "approvals.js"))
    toast_js = File.read(File.join(public_root, "toast.js"))
    sessions_js = File.read(File.join(public_root, "sessions.js"))
    main_js = File.read(File.join(public_root, "main.js"))
    card_erb = File.read(File.expand_path("../views/partials/_approval_card.erb", __dir__))

    assert_includes card_erb, 'id="approval-status-<%= h(id) %>"'
    assert_includes card_erb, 'class="badge <%= h(status_badge_class) %> approval-status" tabindex="-1"'

    assert_includes approvals_js, 'import { announceConfirmation } from "./toast.js";'
    assert_includes approvals_js, "function focusResolvedApproval(card)"
    assert_includes approvals_js, "function announceApprovalResolution(label)"
    assert_includes approvals_js, "statusBadge.focus({ preventScroll: true });"
    assert_includes approvals_js, "focusTarget.focus({ preventScroll: true });"
    assert_includes approvals_js, 'announceConfirmation(label ? `Approval resolved: ${label}` : "Approval resolved");'
    assert_includes approvals_js, "export function bindApprovals()"
    assert_includes approvals_js, 'document.addEventListener("htmx:after:swap", (ev) => {'

    resolver = approvals_js[/export function resolveApprovalCard\(data\) \{.*?\n\}/m]
    swap_handler = approvals_js[/export function bindApprovals\(\) \{.*?\n\}/m]
    refute_nil resolver, "Expected resolveApprovalCard in approvals.js"
    refute_nil swap_handler, "Expected bindApprovals in approvals.js"
    assert_includes resolver, "focusResolvedApproval(card);"
    assert_includes resolver, "announceApprovalResolution(statusBadge.textContent);"
    assert_includes swap_handler, "focusResolvedApproval(card);"
    assert_includes swap_handler, "announceApprovalResolution(statusBadge ? statusBadge.textContent : \"\");"
    assert_includes swap_handler, "if (!firstResolve) return;"

    assert_includes main_js, 'import { bindApprovals } from "./approvals.js";'
    assert_includes main_js, "bindApprovals();"

    assert_includes toast_js, "export function announceConfirmation(message)"
    assert_includes toast_js, 'els.confirmLiveRegion || document.getElementById("confirm-live-region")'
    assert_includes toast_js, 'liveRegion.textContent = "";'
    assert_includes toast_js, "export function resetConfirmAnnouncement()"
    assert_includes sessions_js, "announceConfirmation, resetConfirmAnnouncement"
    refute_includes sessions_js, "let confirmAnnounceTimer = null;"
    assert_includes sessions_js, "function resetDeleteConfirm(btn)"
    assert_includes sessions_js, "export function resetNewSessionConfirm()"
  end

  # Issue #86 (LOW F1): when approval_resolved arrives while the partial GET is
  # still in flight, resolveApprovalCard has only the placeholder `true` entry
  # (no DOM card to focus/update). Announce the decision once before returning;
  # the tombstone suppresses a duplicate announcement on the later swap.
  def test_approval_race_early_return_announces_without_focus
    approvals_js = File.read(File.expand_path("../public/js/approvals.js", __dir__))
    resolver = approvals_js[/export function resolveApprovalCard\(data\) \{.*?\n\}/m]
    refute_nil resolver, "Expected resolveApprovalCard in approvals.js"

    assert_includes resolver, "const firstResolve = Boolean(id && !state.resolvedApprovalCards.has(id));"
    assert_operator resolver.index("const firstResolve ="), :<, resolver.index("markResolvedApproval(id)")
    assert_operator resolver.index("markResolvedApproval(id)"), :<, resolver.index('if (!card || typeof card.querySelectorAll !== "function")')

    early_return = resolver[/if \(!card \|\| typeof card\.querySelectorAll !== "function"\) \{.*?\n  \}/m]
    refute_nil early_return, "Expected placeholder early-return branch in resolveApprovalCard"
    assert_includes early_return, 'if (firstResolve) announceApprovalResolution(data.decision || "resolved");'
    assert_operator early_return.index("announceApprovalResolution("), :<, early_return.index("return;")
    refute_includes early_return, "focusResolvedApproval("
  end

  # Issue #86 (LOW F3): rapid announceConfirmation calls must combine pending
  # messages instead of dropping the first, and the resolved status badge inside
  # the timeline live region must not cause a second (double) speech.
  def test_confirm_announcement_combines_pending_messages_and_suppresses_badge_speech
    toast_js = File.read(File.expand_path("../public/js/toast.js", __dir__))
    card_erb = File.read(File.expand_path("../views/partials/_approval_card.erb", __dir__))

    announcer = toast_js[/export function announceConfirmation\(message\) \{.*?\n\}/m]
    reset_fn = toast_js[/export function resetConfirmAnnouncement\(\) \{.*?\n\}/m]
    refute_nil announcer, "Expected announceConfirmation in toast.js"
    refute_nil reset_fn, "Expected resetConfirmAnnouncement in toast.js"

    assert_includes toast_js, 'let pendingConfirmMessage = "";'
    assert_includes announcer, "if (confirmAnnounceTimer !== null) {"
    assert_includes announcer, 'const separator = pendingConfirmMessage ? " " : "";'
    assert_includes announcer, "pendingConfirmMessage = `${pendingConfirmMessage}${separator}${message}`;"
    assert_includes announcer, "const toAnnounce = pendingConfirmMessage;"
    assert_includes announcer, 'pendingConfirmMessage = "";'
    assert_includes announcer, "liveRegion.textContent = toAnnounce;"
    assert_operator announcer.index("pendingConfirmMessage = `${pendingConfirmMessage}${separator}${message}`;"), :<,
                    announcer.index("liveRegion.textContent = toAnnounce;")
    assert_includes reset_fn, 'pendingConfirmMessage = "";'

    assert_includes card_erb, '<%= resolved ? \' aria-live="off"\' : "" %>'
    assert_includes card_erb, 'class="badge <%= h(status_badge_class) %> approval-status" tabindex="-1"'
  end

  # Issue #86 (LOW F2): aria-live / role=alert OOB targets must keep their
  # container node across swaps (innerHTML) instead of being replaced wholesale.
  def test_history_and_conflict_live_regions_use_inner_html_oob
    views_root = File.expand_path("../views", __dir__)
    public_root = File.expand_path("../public/js", __dir__)
    sidebar_erb = File.read(File.join(views_root, "partials", "_sidebar.erb"))
    changes_panel_erb = File.read(File.join(views_root, "partials", "_changes_panel.erb"))
    history_erb = File.read(File.join(views_root, "partials", "_history.erb"))
    buffer_erb = File.read(File.join(views_root, "partials", "_buffer_panel.erb"))
    buffer_js = File.read(File.join(public_root, "buffer.js"))
    main_js = File.read(File.join(public_root, "main.js"))

    assert_includes sidebar_erb, '<span id="history-results-live" class="sr-only" aria-live="polite"></span>'
    assert_includes history_erb,
                    '<span id="history-results-live" class="sr-only" aria-live="polite" hx-swap-oob="innerHTML"><span><%= h(announcement) %></span></span>'
    refute_includes history_erb, 'hx-swap-oob="true"'

    assert_includes changes_panel_erb, '<div id="conflict-banner" role="alert">'
    assert_includes changes_panel_erb, '<div class="conflict-banner hidden">'
    conflict_oob = buffer_erb.lines.find { |line| line.include?('id="conflict-banner"') }
    assert_includes conflict_oob, 'hx-swap-oob="innerHTML"'
    refute_includes conflict_oob, 'hx-swap-oob="true"'
    assert_includes buffer_erb, '<div class="conflict-banner<%= has_conflicts ? "" : " hidden" %>">'
    assert_includes buffer_js, 'document.querySelector("#conflict-banner .conflict-banner")'
    assert_includes main_js, 'document.querySelector("#conflict-banner .conflict-banner")'

    session = @session_manager.default_session
    get "/sessions/#{session.id}/partials/history", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="history-results-live" class="sr-only" aria-live="polite" hx-swap-oob="innerHTML"><span>'

    get "/", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, '<div id="conflict-banner" role="alert">'
    assert_includes last_response.body, '<div class="conflict-banner hidden">'
  end

  # Issue #86 (3): #goal-banner and #quality-status are aria-live regions,
  # so their nodes must persist across updates (innerHTML / OOB innerHTML
  # swaps) instead of being replaced by outerHTML.
  def test_live_region_containers_persist_across_goal_and_quality_updates
    views_root = File.expand_path("../views", __dir__)
    stream_pane_erb = File.read(File.join(views_root, "partials", "_stream_pane.erb"))
    changes_panel_erb = File.read(File.join(views_root, "partials", "_changes_panel.erb"))
    goal_erb = File.read(File.join(views_root, "partials", "_goal_banner.erb"))
    quality_erb = File.read(File.join(views_root, "partials", "_quality_actions.erb"))

    goal_tag = stream_pane_erb.lines.drop_while { |line| !line.include?('<div id="goal-banner"') }.take_while { |line| !line.include?("hx-trigger=") }.join
    refute_empty goal_tag, "Expected #goal-banner container in _stream_pane.erb"
    assert_includes goal_tag, 'role="status" aria-live="polite"'
    assert_includes goal_tag, 'hx-target="this"'
    assert_includes goal_tag, 'hx-swap="innerHTML"'
    refute_includes goal_tag, 'hx-swap="outerHTML"'

    cancel_tag = stream_pane_erb.lines.grep(/id="btn-goal-cancel"/).join +
                 stream_pane_erb.lines.drop_while { |line| !line.include?('id="btn-goal-cancel"') }.take(4).join
    refute_empty cancel_tag
    assert_includes cancel_tag, 'hx-target="#goal-banner"'
    assert_includes cancel_tag, 'hx-swap="innerHTML"'

    refute_includes goal_erb, 'id="goal-banner"'
    refute_includes goal_erb, 'hx-swap="outerHTML"'
    assert_match(/<div class="goal-banner<%= active \? "" : " hidden" %>">/, goal_erb)
    assert_includes goal_erb, 'hx-swap="innerHTML"'

    quality_lines = changes_panel_erb.lines.each_with_index.select { |line, _| line.include?('id="btn-quality-') }
                                     .flat_map { |(_, idx)| changes_panel_erb.lines[idx, 6] }.join
    assert_equal 3, quality_lines.scan('id="btn-quality-').length
    assert_equal 3, quality_lines.scan('hx-swap="none"').length
    refute_includes quality_lines, 'hx-swap="outerHTML"'
    assert_includes changes_panel_erb, '<span id="quality-status" class="buffer-control-hint" aria-live="polite"></span>'
    assert_includes quality_erb, 'id="quality-status" class="buffer-control-hint" aria-live="polite" hx-swap-oob="innerHTML"'

    get "/", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_match(/<div id="goal-banner" role="status" aria-live="polite"[^>]*hx-swap="innerHTML"/, last_response.body)
    assert_includes last_response.body, '<div class="goal-banner hidden">'

    get "/sessions/#{@session_manager.default_session.id}/partials/quality_actions", {}, { "HTTP_HOST" => "localhost:4567" }
    assert_equal 200, last_response.status
    assert_includes last_response.body, 'id="quality-status" class="buffer-control-hint" aria-live="polite" hx-swap-oob="innerHTML"'
  end
end
