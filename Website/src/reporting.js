import { readNotionReport, syncNotionGrants } from "./notion.js";
import { logFailure } from "./operations.js";

export const REPORTING_PATH = "/api/reporting/snapshot";
const LEASE = "job:reporting-mirror";
const LEASE_MILLIS = 4 * 60_000;
const headers = { "Cache-Control": "private, no-store" };

async function authorized(request, expected) {
  const value = request.headers.get("Authorization");
  if (!expected || !value?.startsWith("Bearer ")) return false;
  const encode = new TextEncoder();
  const [actual, correct] = await Promise.all([value.slice(7), expected].map(async secret =>
    new Uint8Array(await crypto.subtle.digest("SHA-256", encode.encode(secret)))));
  return actual.reduce((diff, byte, index) => diff | (byte ^ correct[index]), 0) === 0;
}

const release = (db, acquiredAt) => db.prepare("DELETE FROM limits WHERE key = ? AND window_started_at = ?")
  .bind(LEASE, acquiredAt).run();

export async function serveReporting(request, env) {
  const db = env.ENTITLEMENTS_DB;
  if (!db || !env.REPORTING_READ_TOKEN) return new Response(null, { status: 404, headers });
  if (!await authorized(request, env.REPORTING_READ_TOKEN)) return new Response(null, { status: 401, headers });
  const now = Date.now();
  if (request.method === "DELETE") {
    const lease = request.headers.get("Reporting-Lease");
    if (!lease || !/^\d{13}$/.test(lease)) return new Response(null, { status: 400, headers });
    try {
      await release(db, Number(lease));
      return new Response(null, { status: 204, headers });
    } catch (error) {
      logFailure("reporting.release", error);
      return new Response(null, { status: 503, headers });
    }
  }
  if (request.method !== "GET" && request.method !== "POST") {
    return new Response(null, { status: 405, headers: { ...headers, Allow: "GET, POST, DELETE" } });
  }
  const origin = env.SITE_ORIGIN ?? "https://officeresume.com";
  let locked = false;
  try {
    // A read-only consumer can just GET the snapshot. A mirroring consumer
    // acquires the lease so webhook and scheduled runs cannot write out of order.
    if (request.method === "POST") {
      const acquired = await db.prepare(`INSERT INTO limits (key, window_started_at, request_count, expires_at)
        VALUES (?, ?, 1, ?) ON CONFLICT(key) DO UPDATE SET
        window_started_at = excluded.window_started_at, expires_at = excluded.expires_at
        WHERE limits.expires_at <= excluded.window_started_at RETURNING key`)
        .bind(LEASE, now, now + LEASE_MILLIS).first();
      if (!acquired) return new Response(null, { status: 409, headers });
      locked = true;
      try {
        await syncNotionGrants(env);
      } catch (error) {
        logFailure("notion.grants", error);
      }
    }
    const report = await readNotionReport(db, Date.now(), origin);
    return Response.json(report, { headers: { ...headers, ...(locked && { "Reporting-Lease": String(now) }) } });
  } catch (error) {
    logFailure("reporting.snapshot", error);
    if (locked) {
      try { await release(db, now); }
      catch (releaseError) { logFailure("reporting.release", releaseError); }
    }
    return new Response(null, { status: 503, headers });
  }
}
