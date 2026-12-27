// Markdown rendering via the vendored marked/highlight.js globals.

import { escapeHtml, sanitizeUrl } from "./util.js";

export function renderMarkdown(markdownText) {
  const raw = String(markdownText || "");
  if (!window.marked) {
    return `<pre>${escapeHtml(raw)}</pre>`;
  }

  const renderer = new window.marked.Renderer();
  renderer.html = (token) => escapeHtml(typeof token === "string" ? token : token.text || "");
  renderer.link = (token) => {
    const rawHref = typeof token === "object" ? token.href : token;
    const rawText = typeof token === "object" ? token.text : "";
    const href = sanitizeUrl(rawHref);
    const label = escapeHtml(rawText || href);
    if (!href) return label;
    return `<a href="${escapeHtml(href)}" rel="noopener noreferrer" target="_blank">${label}</a>`;
  };
  renderer.image = (token) => {
    const rawHref = typeof token === "object" ? token.href : token;
    const rawAlt = typeof token === "object" ? token.text : "";
    const src = sanitizeUrl(rawHref);
    const alt = escapeHtml(rawAlt || "");
    if (!src) return alt;
    return `<img src="${escapeHtml(src)}" alt="${alt}" loading="lazy">`;
  };
  renderer.code = (token) => {
    const code = typeof token === "string" ? token : token.text || "";
    const lang = typeof token === "object" && token.lang ? token.lang.trim() : "";
    let inner = escapeHtml(code);
    let codeClass = "";
    if (window.hljs) {
      try {
        inner = lang && window.hljs.getLanguage(lang)
          ? window.hljs.highlight(code, { language: lang }).value
          : window.hljs.highlightAuto(code).value;
        codeClass = ' class="hljs"';
      } catch (_err) {
        inner = escapeHtml(code);
      }
    }
    const label = escapeHtml(lang || "text");
    return `
      <div class="code-block">
        <div class="code-block-header">
          <span class="code-lang">${label}</span>
          <button type="button" class="btn-copy-code" data-copy-code="true">Copy</button>
        </div>
        <pre><code${codeClass}>${inner}</code></pre>
      </div>
    `;
  };

  return window.marked.parse(raw, { renderer, gfm: true, breaks: true });
}
