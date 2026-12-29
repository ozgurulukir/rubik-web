// Early theme bootstrap: loaded synchronously in <head> before any
// stylesheet, so the stored (or system) theme is applied before first
// paint and there is no flash of the wrong theme. Kept as a classic
// external script (no imports/exports) because the strict CSP
// (script-src 'self') forbids inline scripts.

(function () {
  var theme = "dark";
  try {
    var stored = window.localStorage.getItem("rubik-web-theme");
    if (stored === "light" || stored === "dark") {
      theme = stored;
    } else if (typeof window.matchMedia === "function" &&
               window.matchMedia("(prefers-color-scheme: light)").matches) {
      theme = "light";
    }
  } catch (_err) {
    // Restricted browsing contexts: keep the dark default.
  }
  document.documentElement.setAttribute("data-theme", theme);
  var meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute("content", theme === "light" ? "#fbfaf8" : "#141312");
})();
