// Markdown rendering via the vendored marked/highlight.js globals.

import { escapeHtml, sanitizeUrl } from "./util.js";

const LABEL_ALLOWED_TAGS = new Set(["strong", "em", "del", "code", "br", "a", "img"]);
const LABEL_ALLOWED_ATTRS = new Set(["href", "src", "rel", "target", "alt", "loading"]);

// Defense-in-depth for inline HTML produced by parseInline on link labels.
function sanitizeInlineHtml(html) {
  return String(html || "").replace(/<(\/?)([a-zA-Z][a-zA-Z0-9-]*)\b([^>]*)>/g, (_match, slash, tag, attrs) => {
    const name = tag.toLowerCase();
    if (!LABEL_ALLOWED_TAGS.has(name)) return "";
    if (slash) return `</${name}>`;
    let safe = true;
    let opensBlank = false;
    const safeAttrs = [];
    const attrRe = /([a-zA-Z_:][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/g;
    let attr;
    while ((attr = attrRe.exec(attrs)) !== null) {
      const attrName = attr[1].toLowerCase();
      const value = attr[2] ?? attr[3] ?? attr[4] ?? "";
      if (!LABEL_ALLOWED_ATTRS.has(attrName)) continue;
      if ((attrName === "href" || attrName === "src") && !sanitizeUrl(value)) {
        safe = false;
        break;
      }
      if (attrName === "target" && value.trim().toLowerCase() === "_blank") opensBlank = true;
      safeAttrs.push(`${attrName}="${escapeHtml(value)}"`);
    }
    // A preserved target=_blank must never reach the DOM without
    // rel="noopener noreferrer" (tabnabbing defense-in-depth). Force it
    // after the loop (dropping any author-supplied rel, in either attr
    // order) so it cannot be weakened or duplicated.
    if (safe && name === "a" && opensBlank) {
      for (let i = safeAttrs.length - 1; i >= 0; i--) {
        if (safeAttrs[i].startsWith("rel=")) safeAttrs.splice(i, 1);
      }
      safeAttrs.push('rel="noopener noreferrer"');
    }
    return safe ? `<${name}${safeAttrs.length ? ` ${safeAttrs.join(" ")}` : ""}>` : "";
  });
}

// The custom renderer is stateless (it reads only the token it is
// handed), so build it once instead of per parse on the streaming path.
let cachedRenderer = null;
let cachedMarked = null;

function markdownRenderer() {
  if (cachedMarked === window.marked && cachedRenderer) return cachedRenderer;
  const renderer = new window.marked.Renderer();
  renderer.html = (token) => escapeHtml(typeof token === "string" ? token : token.text || "");
  renderer.link = function (token) {
    const rawHref = typeof token === "object" ? token.href : token;
    const rawText = typeof token === "object" ? token.text : "";
    const href = sanitizeUrl(rawHref);
    const label = typeof token === "object" && token.tokens && this.parser
      ? sanitizeInlineHtml(this.parser.parseInline(token.tokens))
      : escapeHtml(rawText || href);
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

  cachedRenderer = renderer;
  cachedMarked = window.marked;
  return renderer;
}

export function renderMarkdown(markdownText) {
  const raw = String(markdownText || "");
  if (!window.marked) {
    return `<pre>${escapeHtml(raw)}</pre>`;
  }
  return window.marked.parse(raw, { renderer: markdownRenderer(), gfm: true, breaks: true });
}
