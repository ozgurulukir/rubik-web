// JSON API transport (CSRF-aware fetch wrappers).

import { csrfToken } from "./context.js";

export async function apiPost(path, body) {
  try {
    const res = await fetch(path, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-CSRF-Token": csrfToken
      },
      body: JSON.stringify(body || {})
    });
    const data = await res.json().catch(() => ({}));
    return { ok: res.ok, status: res.status, data };
  } catch (_err) {
    return { ok: false, status: 0, data: { error: "Network error — server unreachable." } };
  }
}

export async function apiDelete(path) {
  try {
    const res = await fetch(path, {
      method: "DELETE",
      headers: { "X-CSRF-Token": csrfToken }
    });
    const data = await res.json().catch(() => ({}));
    return { ok: res.ok, status: res.status, data };
  } catch (_err) {
    return { ok: false, status: 0, data: { error: "Network error — server unreachable." } };
  }
}
