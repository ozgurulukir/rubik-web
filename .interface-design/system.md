# Interface Design System — rubik-web

## Direction & Feel

- **Product:** Pure-Ruby, zero-build Web UI for the `rubik` AI coding agent runtime.
- **Feel:** Calm, focused reading environment for conversation (Claude/ChatGPT-grade clarity) paired with a crisp technical workbench for reviewing virtual-buffer diffs before anything touches disk (Linear/Zed-grade precision).
- **Palette strategy:** Warm graphite obsidian in dark mode (default) and warm alabaster paper in light mode — ~90% neutral structure, ~10% purposeful **Ruby** accent (`--ruby` / `--ruby-solid`), with desaturated semantic colors (`--sage`, `--amber`, `--crimson`) reserved strictly for status and actions.
- **Signature elements:**
  1. **Virtual Buffer Staging Pill & Drawer:** Live change counter in the top bar that opens a split/slide-in Changes drawer with per-file `Apply` / `Discard`, Unified/Split `diff2html` view, and conflict resolution.
  2. **Unified Composer Dock:** Single floating composer containing prompt input, inline model selector (`#model-select`), read-only `Plan` mode toggle (`#btn-plan-mode`), and circular Send / pill Stop actions.

## Tokens & Surfaces

- **Base spacing unit:** `4px` (`4, 8, 12, 16, 20, 24, 28, 32`).
- **Depth strategy:** Subtle low-opacity borders (`--line-subtle`, `--line`, `--line-strong`) for structural boundaries; elevation rings/shadows (`--ring-card`, `--shadow-composer`, `--shadow-float`) reserved for floating surfaces (composer dock, scroll-to-latest pill, toasts, active cards).
- **Surface elevation (dark):** `--inset` (`#0c0c0e`) → `--canvas` (`#111113`) → `--rail` (`#151517`) → `--surface` (`#1b1b1e`) → `--surface-raised` (`#222226`) → `--surface-hover` (`#28282d`).
- **Surface elevation (light):** `--inset` (`#f4f4f0`) → `--rail` (`#f5f5f2`) → `--canvas` (`#fcfcfb`) → `--surface` (`#ffffff`) → `--surface-raised` (`#f0f0ec`) → `--surface-hover` (`#e8e8e3`).
- **Text hierarchy (4 levels):** `--ink` (primary), `--ink-secondary` (supporting), `--ink-tertiary` (metadata/labels), `--ink-muted` (hints/disabled).
- **Border radius scale:** `--radius-xs: 6px` · `--radius-sm: 8px` · `--radius-md: 12px` · `--radius-lg: 24px` (composer) · `--radius-pill: 999px`.

## Hierarchy & Layout Proportions

- **Shell grid:** `272px` collapsible left rail · `minmax(0, 1fr)` primary conversation stream · `minmax(380px, 42%)` collapsible right Changes drawer.
- **Reading measure:** `768px` max-width centered column for messages, tool rows, and composer dock.
- **Type scale:** `10.5px` micro badges/chips (`tabular-nums`) · `11.5–12.5px` controls/metadata · `13.5px` pane titles · `14.5–15px` (`1.68` line-height) conversation prose · `26px` (`-0.03em` tracking) hero title.
- **Motion:** GPU-composited `transform` and `opacity` only, `120–200ms` duration, `cubic-bezier(0.23, 1, 0.32, 1)` ease-out, `:active` scale `0.97–0.985`, full `prefers-reduced-motion` fallback.

## Reusable Component Patterns

- **Primary action (`btn-new-chat`):** `36px` height · `0 12px` pad · `8px` radius · `13px/500` · `--surface` with `--line` border.
- **Standard button (`btn` / `btn-sm` / `btn-xs`):** `32px / 28px / 24px` height · `0 12px / 0 10px / 0 8px` pad · `8px / 6px` radius · `12.5px / 12px / 11px` weight `500`.
- **Icon button (`btn-icon` / `btn-icon-xs`):** `28×28px` / `22×22px` · `6px` radius · transparent default, `--surface-hover` on hover.
- **Mode pill (`mode-pill`):** `28px` height · `0 10px` pad · `6px` radius · active state uses `--ruby-soft` + `--ruby-ring` + `--ruby`.
- **Segmented control (`segmented-control`):** `2px` inset track (`--inset`) with `24px` height `seg-btn` items; active item uses `--surface-raised` + `--ring-card`.
- **Tool activity row (`tool-card`):** Indented `40px` to align with assistant prose; `7px 11px` summary row with chevron, monospace tool name, truncated argument preview, and semantic status badge.
- **Code block (`code-block`):** `12px` radius · `--inset` body · `--surface` header bar (`6px 10px 6px 14px`) with lowercase language label and one-click `Copy` button; explicit light-mode `hljs` token overrides so code stays readable over vendored `github-dark.min.css`.
- **Toast (`toast`):** Bottom-right stack · `9px 14px` pad · `8px` radius · `--surface-raised` + `--shadow-float` + `3px` semantic left border.
