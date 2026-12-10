import { readNotionReport } from "./notion.js";
import { readCredential } from "./backoffice/tokens.js";
import { logFailure } from "./operations.js";

export const REPORTING_PATH = "/api/reporting/snapshot";
const LEASE = "job:reporting-mirror";
const LEASE_MILLIS = 4 * 60_000;
const VIEW_NAMES = new Set(["users", "downloads", "installs", "incidents", "metrics", "funnel"]);
const headers = { "Cache-Control": "private, no-store" };

const release = (db, acquiredAt) => db.prepare("DELETE FROM limits WHERE key = ? AND window_started_at = ?")
  .bind(LEASE, acquiredAt).run();

export async function serveReporting(request, env) {
  const db = env.ENTITLEMENTS_DB;
  if (!db) return new Response(null, { status: 404, headers });
  const auth = await readCredential(request, env);
  if (!auth?.scope_read) return new Response(null, { status: 401, headers });
  if (auth.id) {
    const query = new URL(request.url).searchParams.get("views");
    const views = new Set((query ?? "metrics,funnel").split(","));
    if (!["GET", "POST"].includes(request.method)) return new Response(null, { status: 405, headers });
    if ([...views].some(name => !["metrics", "funnel"].includes(name))) return new Response(null, { status: 400, headers });
    const report = await readNotionReport(db, Date.now(), env.SITE_ORIGIN ?? "https://officeresume.com", views);
    return Response.json(report, { headers });
  }
  const now = Date.now();
  if (request.method === "DELETE") {
    const lease = request.headers.get("Reporting-Lease");
    if (!lease || !/^\d{13}$/.test(lease)) return new Response(null, { status: 400, headers });
    try {
      const retryAt = Number(request.headers.get("Reporting-Retry-At"));
      if (Number.isSafeInteger(retryAt) && retryAt > now) {
        await db.prepare("UPDATE limits SET expires_at = ? WHERE key = ? AND window_started_at = ?")
          .bind(Math.min(retryAt, now + 10 * 60_000), LEASE, Number(lease)).run();
      } else {
        await release(db, Number(lease));
      }
      return new Response(null, { status: 204, headers });
    } catch (error) {
      logFailure("reporting.release", error);
      return new Response(null, { status: 503, headers });
    }
  }
  if (request.method !== "GET" && request.method !== "POST") {
    return new Response(null, { status: 405, headers: { ...headers, Allow: "GET, POST, DELETE" } });
  }
  const requested = new URL(request.url).searchParams.get("views");
  const views = requested === null ? null : new Set(requested.split(","));
  if (views && [...views].some(name => !VIEW_NAMES.has(name))) return new Response(null, { status: 400, headers });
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

    }
    const report = await readNotionReport(db, Date.now(), origin, views);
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
