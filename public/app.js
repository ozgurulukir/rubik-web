// Zero-build ES module entry point. The workspace UI lives in native
// modules under js/ and is loaded by the browser directly — no
// bundler, no Node, no build step (see AGENTS.md zero-build invariant).
import "./js/main.js";
