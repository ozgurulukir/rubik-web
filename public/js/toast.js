// Transient toast notifications.

import { els } from "./context.js";
import { X_ICON, prefersReducedMotion } from "./util.js";

export function showToast(message, kind = "info") {
  if (!els.toastContainer) return;
  const toast = document.createElement("div");
  toast.className = `toast toast-${kind}`;
  const label = document.createElement("span");
  label.className = "toast-message";
  label.textContent = message;
  toast.appendChild(label);
  let dismissed = false;
  let timer = null;
  const dismissToast = () => {
    if (dismissed) return;
    dismissed = true;
    if (timer !== null) window.clearTimeout(timer);
    toast.classList.add("toast-leaving");
    window.setTimeout(() => toast.remove(), prefersReducedMotion() ? 0 : 180);
  };
  const dismissBtn = document.createElement("button");
  dismissBtn.type = "button";
  dismissBtn.className = "toast-dismiss";
  dismissBtn.setAttribute("aria-label", "Dismiss notification");
  dismissBtn.innerHTML = X_ICON;
  dismissBtn.addEventListener("click", dismissToast);
  toast.appendChild(dismissBtn);
  els.toastContainer.appendChild(toast);
  timer = window.setTimeout(dismissToast, 3000);
}
