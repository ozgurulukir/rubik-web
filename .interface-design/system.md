# Interface Design System — rubik-web

## Direction & Feel

- **Product:** Pure-Ruby, zero-build Web UI for the `rubik` AI coding agent runtime.
- **Feel:** Calm, focused reading environment for conversation (Claude/ChatGPT-grade clarity) paired with a crisp technical workbench for reviewing virtual-buffer diffs before anything touches disk (Linear/Zed-grade precision).
- **Palette strategy:** Warm graphite obsidian in dark mode (default) and warm alabaster paper in light mode — ~90% neutral structure, ~10% purposeful **Ruby** accent (`--ruby` / `--ruby-solid`), with desaturated semantic colors (`--sage`, `--amber`, `--crimson`) reserved strictly for status and actions. Solid fills behind label text use the darker `--sage-solid` / `--crimson-solid` tokens (and the `--amber-solid` / `--amber-solid-ink` pair) so the label clears 4.5:1 (white text on the lighter `--sage` fill would be only ~2.55:1).
- **Signature elements:**
  1. **Virtual Buffer Staging Pill & Drawer:** Live change counter in the top bar that opens a split/slide-in Changes drawer with per-file `Apply` / `Discard`, Unified/Split `diff2html` view, and conflict resolution.
  2. **Unified Composer Dock:** Single floating composer containing prompt input, inline model selector (`#model-select`), read-only `Plan` mode toggle (`#btn-plan-mode`), and circular Send / pill Stop actions.

## Tokens & Surfaces

- **Base spacing unit:** `4px` (`4, 8, 12, 16, 20, 24, 28, 32`).
- **Depth strategy:** Subtle low-opacity borders (`--line-subtle`, `--line`, `--line-strong`) for structural boundaries; elevation rings/shadows (`--ring-card`, `--shadow-composer`, `--shadow-float`) reserved for floating surfaces (composer dock, scroll-to-latest pill, toasts, active cards).
- **Surface elevation (dark):** `--inset` (`#100f0e`) → `--canvas` (`#141312`) → `--rail` (`#1a1817`) → `--surface` (`#211e1c`) → `--surface-raised` (`#2a2725`) → `--surface-hover` (`#332f2c`).
- **Surface elevation (light):** `--inset` (`#f4f1ed`) → `--rail` (`#f6f3f0`) → `--canvas` (`#fbfaf8`) → `--surface` (`#ffffff`) → `--surface-raised` (`#f1ede9`) → `--surface-hover` (`#e9e4de`).
- **Text hierarchy (4 levels):** `--ink` (primary), `--ink-secondary` (supporting), `--ink-tertiary` (metadata/labels), `--ink-muted` (hints/disabled). Contrast guidance: `--ink-tertiary` and `--ink-muted` must stay ≥4.5:1 on `--canvas` in both themes; do not lighten them for decoration.
- **Solid semantic fills:** `--sage-solid` (`#1e7d52` dark / `#18794e` light) and `--crimson-solid` (`#be2434` dark / `#ca2323` light) — darker than the `--sage` / `--crimson` text tokens, reserved for solid buttons/badges carrying white text (≥4.5:1). `--amber-solid` (`#f0b443` dark / `#9c4708` light) pairs with `--amber-solid-ink` (`#111113` dark / `#ffffff` light) for the warning button: dark-theme amber keeps a dark label (10.16:1), light-theme amber is dark enough for white label text (6.33:1) but not the dark label (2.98:1). Modal/drawer scrims use `--backdrop` (`rgba(0,0,0,0.45)`) / `--backdrop-strong` (`rgba(0,0,0,0.48)`).
- **Border radius scale:** `--radius-2xs: 5px` (kbd / inline code) · `--radius-xs: 8px` · `--radius-sm: 10px` (avatar tile) · `--radius-md: 16px` · `--radius-lg: 28px` (composer) · `--radius-pill: 999px` · `--radius-bubble: 20px 20px 6px 20px` (user message bubble).
- **Base type:** `15px` root font size (`html, body`); conversation prose inherits it.
- **Response headers:** A strict `Content-Security-Policy` (`default-src 'self'`, no inline scripts) is sent on every response, and static assets under `public/` are served with `Cache-Control: public, max-age=0, must-revalidate` (ES-module sub-imports and `@import`ed sheets cannot carry the entry `?v=` token, so they must revalidate instead of serving stale code).

## Hierarchy & Layout Proportions

- **Shell grid:** `272px` collapsible left rail · `minmax(0, 1fr)` primary conversation stream · `minmax(380px, 42%)` collapsible right Changes drawer.
- **Reading measure:** `768px` max-width centered column for messages, tool rows, and composer dock.
- **Type scale:** `10.5px` micro badges/chips (`tabular-nums`) · `11.5–12.5px` controls/metadata · `13.5px` pane titles · `15px` conversation prose (assistant `1.68` line-height, user `1.6` — looser than the generic `1.55` for long-form reading; code blocks stay at `1.55`) · `32px` (`-0.03em` tracking) hero title.
- **Motion:** `transform`/`opacity`-led, `120–200ms` duration, `cubic-bezier(0.23, 1, 0.32, 1)` ease-out (`--ease-out`), `:active` scale `0.97–0.985`, full `prefers-reduced-motion` fallback. Not transform/opacity-only in practice: interactive surfaces also transition `background`, `border-color`, `color`, and `box-shadow` (e.g. buttons, composer select, send/stop, palette hint) — keep those to the same duration/easing tokens. Streaming assistant text is throttled through `requestAnimationFrame` for short replies (≤4000 chars) and coalesced to `120ms` intervals (~8 renders/sec) for longer outputs instead of re-parsing Markdown on every chunk.
- **Touch targets:** Under `@media (pointer: coarse)`, interactive controls grow to `36–44px` (icon buttons `36–40px`, standard buttons `36–40px`, primary `btn-new-chat` `44px`); history delete/resume actions are always visible on coarse pointers.
- **Keyboard access:** A visually hidden `.skip-link` ("Skip to conversation") appears on `:focus-visible` and jumps to `#timeline`. The command palette (`role="dialog"`, `aria-modal="true"`) traps `Tab`/`Shift+Tab` within its focusable elements and restores focus to the element that opened it on close.

## Reusable Component Patterns

- **Primary action (`btn-new-chat`):** `40px` height · `0 14px` pad · `--radius-md` · `13.5px/500` · `--ruby-solid` fill with white text; the two-step delete-confirm state (`confirming`) switches to `--crimson-solid`.
- **Standard button (`btn` / `btn-sm` / `btn-xs`):** `32px / 28px / 24px` height · `0 12px / 0 10px / 0 8px` pad · `--radius-sm` / `--radius-xs` radius · `12.5px / 12px / 11px` weight `500`.
- **Icon button (`btn-icon` / `btn-icon-xs`):** `28×28px` / `22×22px` · `--radius-xs` radius · transparent default, `--surface-hover` on hover.
- **Mode pill (`mode-pill`):** `32px` height · `0 13px` pad · `--radius-pill` · active state uses `--ruby-soft` + `--ruby-ring` + `--ruby`.
- **Segmented control (`segmented-control`):** `2px` inset track (`--inset`) with `24px` height `seg-btn` items; active item uses `--surface-raised` + `--ring-card`.
- **Tool activity row (`tool-card`):** Indented `40px` to align with assistant prose; `9px 14px` summary row with chevron, monospace tool name, truncated argument preview, and semantic status badge.
- **Code block (`code-block`):** `--radius-md` radius · `--inset` body · `--surface` header bar with lowercase language label and one-click `Copy` button; explicit light-mode `hljs` token overrides so code stays readable over vendored `github-dark.min.css`.
- **Toast (`toast`):** Bottom-right stack · `10px 16px` pad · `--radius-md` radius · `--surface-raised` + `--shadow-float` + `3px` semantic left border.
