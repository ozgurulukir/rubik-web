// Transient toast notifications.

import { els } from "./context.js";
import { X_ICON, prefersReducedMotion } from "./util.js";

let confirmAnnounceTimer = null;
let pendingConfirmMessage = "";

// Two-step destructive actions and resolved approvals change element text
// without moving focus to a live node — push the change through the shared
// polite live region so screen readers actually hear it. Messages arriving
// inside the debounce window are combined instead of replacing the pending
// one, so neither is dropped. Clearing before the timed write lets consecutive
// identical messages be announced again.
export function announceConfirmation(message) {
  const liveRegion = els.confirmLiveRegion || document.getElementById("confirm-live-region");
  if (!liveRegion) return;
  if (confirmAnnounceTimer !== null) {
    const separator = pendingConfirmMessage ? " " : "";
    pendingConfirmMessage = `${pendingConfirmMessage}${separator}${message}`;
    window.clearTimeout(confirmAnnounceTimer);
  } else {
    pendingConfirmMessage = message;
    liveRegion.textContent = "";
  }
  confirmAnnounceTimer = window.setTimeout(() => {
    confirmAnnounceTimer = null;
    const toAnnounce = pendingConfirmMessage;
    pendingConfirmMessage = "";
    liveRegion.textContent = toAnnounce;
  }, 50);
}

export function resetConfirmAnnouncement() {
  if (confirmAnnounceTimer === null) return;
  window.clearTimeout(confirmAnnounceTimer);
  confirmAnnounceTimer = null;
  pendingConfirmMessage = "";
}

// Auto-dismiss lifetimes by kind: errors stay until explicitly dismissed
// (0 = no timer) so screen-reader and keyboard users have time to read and
// act on them; warnings get longer than info/success. Hovering or focusing
// a toast pauses its countdown and leaving/resuming continues it.
const TOAST_DURATIONS_MS = {
  error: 0,
  warning: 8000,
  success: 5000,
  info: 5000
};
const DEFAULT_TOAST_MS = 5000;

// Server error toasts escape HTML before placing it in the hx-trigger header;
// decode entities in a detached textarea (RCDATA, never parses markup) so
// textContent displays the original message instead of literal entity codes.
function decodeHtmlEntities(message) {
  const decoder = document.createElement("textarea");
  decoder.innerHTML = message;
  return decoder.value;
}

export function showToast(message, kind = "info") {
  if (!els.toastContainer) return;
  const duration = Object.prototype.hasOwnProperty.call(TOAST_DURATIONS_MS, kind)
    ? TOAST_DURATIONS_MS[kind]
    : DEFAULT_TOAST_MS;
  const toast = document.createElement("div");
  toast.className = `toast toast-${kind}`;
  const label = document.createElement("span");
  label.className = "toast-message";
  label.textContent = decodeHtmlEntities(String(message));
  toast.appendChild(label);
  let dismissed = false;
  let timer = null;
  let remaining = duration;
  let startedAt = null;
  const clearTimer = () => {
    if (timer !== null) {
      window.clearTimeout(timer);
      timer = null;
    }
    startedAt = null;
  };
  const dismissToast = () => {
    if (dismissed) return;
    dismissed = true;
    clearTimer();
    toast.classList.add("toast-leaving");
    window.setTimeout(() => toast.remove(), prefersReducedMotion() ? 0 : 180);
  };
  const scheduleDismiss = () => {
    if (dismissed || duration === 0 || timer !== null) return;
    startedAt = Date.now();
    timer = window.setTimeout(dismissToast, remaining);
  };
  const pauseDismiss = () => {
    if (timer === null || startedAt === null) return;
    window.clearTimeout(timer);
    timer = null;
    remaining = Math.max(0, remaining - (Date.now() - startedAt));
    startedAt = null;
  };
  const dismissBtn = document.createElement("button");
  dismissBtn.type = "button";
  dismissBtn.className = "toast-dismiss";
  dismissBtn.setAttribute("aria-label", "Dismiss notification");
  dismissBtn.innerHTML = X_ICON;
  dismissBtn.addEventListener("click", dismissToast);
  toast.appendChild(dismissBtn);
  toast.addEventListener("mouseenter", pauseDismiss);
  toast.addEventListener("mouseleave", scheduleDismiss);
  toast.addEventListener("focusin", pauseDismiss);
  toast.addEventListener("focusout", (ev) => {
    if (!ev.relatedTarget || !toast.contains(ev.relatedTarget)) scheduleDismiss();
  });
  els.toastContainer.appendChild(toast);
  scheduleDismiss();
}
