export async function digest(value) {
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
    return Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, "0")).join("");
}

// Keep the check and increment in one statement across concurrent Workers.
export async function claimLimit(db, key, now, limit, windowMillis) {
  const start = Math.floor(now / windowMillis) * windowMillis;
  return Boolean(await db.prepare(`
    INSERT INTO limits (key, window_started_at, request_count, expires_at) VALUES (?, ?, 1, ?)
    ON CONFLICT(key) DO UPDATE SET
      request_count = CASE WHEN limits.window_started_at = excluded.window_started_at THEN limits.request_count + 1 ELSE 1 END,
      window_started_at = excluded.window_started_at, expires_at = excluded.expires_at
    WHERE limits.window_started_at < excluded.window_started_at
      OR (limits.window_started_at = excluded.window_started_at AND limits.request_count < ?)
    RETURNING key`).bind(key, start, start + windowMillis, limit).first());
}
