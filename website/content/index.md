---
title: "rubik-web"
description: "Zero-build, pure-Ruby Web UI for the Rubik AI coding agent runtime. Built on Roda 3, Puma 8, Rack 3 SSE and diff2html."
---

<section class="hero">
  <div class="hero-inner">
    <div class="hero-badges">
      <span class="badge badge-accent">v0.6.1</span>
      <span class="badge">Ruby &gt;= 3.4</span>
      <span class="badge">Zero build step</span>
      <span class="badge">MIT License</span>
    </div>

    <h1>A local Web UI for the <em>Rubik</em> AI coding agent</h1>

    <p class="hero-lead">
      <code>rubik-web</code> embeds the <code>rubik</code> runtime directly in-process through its public Ruby API.
      Stream assistant output and tool calls live over Rack 3 SSE, review staged edits with diff2html, and apply them
      only when you are ready — with no Node.js, no npm, no asset bundler and no runtime CDN calls.
    </p>

    <div class="hero-actions">
      <a class="btn btn-primary" href="docs/getting-started/">Get started →</a>
      <a class="btn btn-secondary" href="docs/api/">API Reference</a>
      <a class="btn btn-secondary" href="https://github.com/ozgurulukir/rubik-web" rel="noopener noreferrer" target="_blank">GitHub ↗</a>
    </div>

    <div class="quickstart">
      <div class="quickstart-bar">
        <span>Quickstart</span>
        <button class="copy-btn" type="button" data-copy-target="quickstart-code">Copy</button>
      </div>
      <pre id="quickstart-code"><code><span class="prompt">$</span> gem install rubik-web
<span class="prompt">$</span> rubik-web --root ~/Projects/my-app --port 4567
<span class="comment"># Open http://127.0.0.1:4567 in your browser</span></code></pre>
    </div>
  </div>
</section>

<section class="section">
  <div class="section-head">
    <p class="section-kicker">Features</p>
    <h2>Everything the agent does, visible and under your control</h2>
    <p>A three-pane workspace built from pinned, offline vendored assets — reactive without a JavaScript build chain.</p>
  </div>

  <div class="feature-grid">
    <div class="feature-card">
      <div class="feature-icon">RB</div>
      <h3>Pure-Ruby Embed</h3>
      <p>Uses <code>Rubik::Config</code>, <code>Buffer::Manager</code>, <code>Tools::Registry</code>, <code>LLM::Router</code>,
        <code>Orchestrator::Loop</code> and <code>EventBus</code> in-process. No CLI subprocesses or TTY scraping.</p>
    </div>
    <div class="feature-card">
      <div class="feature-icon">SSE</div>
      <h3>Real-Time Streaming</h3>
      <p>Assistant chunks, tool calls and results, LLM retries, approval prompts, buffer updates and subagent lifecycle
        events stream over a single Rack 3 <code>text/event-stream</code> connection via htmx 4 <code>hx-sse</code> with
        a minimal ES-module bridge for token streaming.</p>
    </div>
    <div class="feature-card">
      <div class="feature-icon">DIFF</div>
      <h3>Virtual Buffer Safety</h3>
      <p>Agent edits stage in <code>Rubik::Buffer::Manager</code> with unified and side-by-side diff2html previews,
        baseline conflict detection, ETag revalidation and crash-durable snapshots. Disk writes happen only on <strong>Apply</strong>.</p>
    </div>
    <div class="feature-card">
      <div class="feature-icon">CTL</div>
      <h3>Turn Control &amp; Approvals</h3>
      <p>Cancel in-flight turns cooperatively with the Stop button or <code>Esc</code>, and resolve interactive approvals
        or <code>ask_user</code> prompts inline without blocking on TTY stdin.</p>
    </div>
    <div class="feature-card">
      <div class="feature-icon">SES</div>
      <h3>History, Models &amp; Subagents</h3>
      <p>Browse persisted sessions and transcripts, resume work, switch configured models or roles, and follow delegated
        subagents in a live context-flow timeline.</p>
    </div>
    <div class="feature-card">
      <div class="feature-icon">A11Y</div>
      <h3>Offline &amp; Accessible</h3>
      <p>Persistent dark/light theme, keyboard shortcuts, <code>aria-live</code> status regions, visible focus rings,
        WCAG AA-oriented contrast and 36–44px touch targets — all from local files.</p>
    </div>
  </div>

  <div class="stack-list" aria-label="Technology stack">
    <span class="stack-pill"><strong>Ruby</strong> &gt;= 3.4</span>
    <span class="stack-pill"><strong>rubik</strong> &gt;= 0.26.0</span>
    <span class="stack-pill"><strong>Roda</strong> 3</span>
    <span class="stack-pill"><strong>Puma</strong> 8</span>
    <span class="stack-pill"><strong>Rack</strong> 3 SSE</span>
    <span class="stack-pill"><strong>htmx</strong> 4</span>
    <span class="stack-pill"><strong>diff2html</strong></span>
  </div>
</section>

<section class="section section-alt">
  <div class="section-inner">
    <div class="section-head">
      <p class="section-kicker">Preview</p>
      <h2>Inside the three-pane workspace</h2>
      <p>Stream Markdown replies and tool activity, inspect staged edits in diff2html, and switch cleanly between dark and light themes.</p>
    </div>

    <figure class="screenshot-frame screenshot-hero">
      <img src="assets/screenshots/rubik-web-diff.png" alt="rubik-web three-pane workspace showing a streamed conversation, tool card, and staged diff2html changes drawer" loading="lazy">
      <figcaption>Staged edits in <code>Rubik::Buffer::Manager</code> stay in memory with snapshot undo, allowlisted quality actions, and diff2html preview until applied.</figcaption>
    </figure>

    <div class="screenshot-grid">
      <figure class="screenshot-frame">
        <img src="assets/screenshots/rubik-web-ui.png" alt="rubik-web dark theme workspace start screen with model picker, Plan only, and Goal mode toggles" loading="lazy">
        <figcaption>Dark theme start screen with workspace identity, model picker, Plan only, and Goal mode controls.</figcaption>
      </figure>
      <figure class="screenshot-frame">
        <img src="assets/screenshots/rubik-web-light.png" alt="rubik-web light theme conversation view with tool cards, staged review badges, and summary response" loading="lazy">
        <figcaption>Light theme conversation layout with tool activity cards, staged review badges, and offline vendored assets.</figcaption>
      </figure>
    </div>
  </div>
</section>

<section class="section">
  <div class="section-head">
    <p class="section-kicker">Security by default</p>
    <h2>Local-first boundaries, built into the server</h2>
    <p>The UI is usable on your machine out of the box and explicit about every remote-access decision.</p>
  </div>
  <div class="security-grid">
    <div class="security-item">
      <strong>Loopback only</strong>
      <span>Binds to <code>127.0.0.1:4567</code>; remote binding requires both <code>--allow-remote</code> and a token.</span>
    </div>
    <div class="security-item">
      <strong>Host &amp; CSRF guards</strong>
      <span><code>Rack::Protection::HostAuthorization</code> blocks DNS rebinding; Roda <code>route_csrf</code> guards mutations.</span>
    </div>
    <div class="security-item">
      <strong>Secret hygiene</strong>
      <span><code>PayloadSanitizer</code> strips sensitive keys before SSE and tracker serialization; model endpoints return
        only allowlisted fields.</span>
    </div>
    <div class="security-item">
      <strong>Path confinement</strong>
      <span>File, diff and apply operations go through <code>Rubik::Buffer::Manager</code> path sanitization.</span>
    </div>
  </div>
</section>

<section class="section section-alt">
  <div class="section-inner">
    <div class="cta-band">
      <div>
        <h2>Ready to run Rubik in your browser?</h2>
        <p>Follow the quickstart, explore the HTTP &amp; SSE surface, or read the architecture notes.</p>
      </div>
      <div class="hero-actions">
        <a class="btn btn-primary" href="docs/getting-started/">Installation &amp; Quickstart</a>
        <a class="btn btn-secondary" href="docs/architecture/">Architecture</a>
      </div>
    </div>
  </div>
</section>
