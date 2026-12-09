import { LaunchCheckouts, launchCatalog, stripeKeyFromEnvironment } from "./src/launch-checkouts.js";
import { createApp } from "./src/billing.js";
import { serveDownload, downloadSource } from "./src/downloads.js";
import { syncNotion } from "./src/notion.js";
import { expireIncidentLogs } from "./src/incidents.js";
import { logFailure } from "./src/operations.js";

const API_PREFIX = "/api";

function rewriteRequestForBackend(request) {
  const url = new URL(request.url);
  const suffix = url.pathname.slice(API_PREFIX.length) || "/";
  url.pathname = suffix.startsWith("/") ? suffix : `/${suffix}`;
  return new Request(url.toString(), request);
}

async function purgeExpired(db, now) {
  await db.batch([
    db.prepare("DELETE FROM challenges WHERE code_hash IN (SELECT code_hash FROM challenges WHERE expires_at <= ? ORDER BY expires_at LIMIT 100)").bind(now),
    db.prepare("DELETE FROM sessions WHERE token_hash IN (SELECT token_hash FROM sessions WHERE expires_at <= ? ORDER BY expires_at LIMIT 100)").bind(now),
    db.prepare("DELETE FROM limits WHERE key IN (SELECT key FROM limits WHERE expires_at <= ? ORDER BY expires_at LIMIT 100)").bind(now),
    db.prepare(`DELETE FROM checkouts WHERE id IN (
      SELECT id FROM checkouts WHERE state = 'draft' AND handoff_expires_at <= ? ORDER BY handoff_expires_at LIMIT 100)`).bind(now),
  ]);
}

export default {
  async scheduled(_controller, env) {
    const db = env.ENTITLEMENTS_DB;
    if (!db) return;
    const now = Date.now();
    const jobs = [
      ["temporary row cleanup", () => purgeExpired(db, now)],
      ["incident log expiration", () => expireIncidentLogs(db, now)],
    ];
    if (env.STAGING_DB) {
      jobs.push(["staging temporary row cleanup", () => purgeExpired(env.STAGING_DB, now)]);
    }
    const stripeSecretKey = stripeKeyFromEnvironment(env);
    if (stripeSecretKey) {
      const checkouts = new LaunchCheckouts(db, { nowMillis: Date.now, fetchImpl: fetch.bind(globalThis),
        stripeSecretKey, catalog: launchCatalog(env),
        stripePriceMonthly: env.STRIPE_PRICE_MONTHLY, stripePriceYearly: env.STRIPE_PRICE_YEARLY });
      jobs.push(["checkout reconciliation", () => checkouts.reconcileExpired()]);
      jobs.push(["subscription reconciliation", () => checkouts.reconcileSubscriptions()]);
    }
    await Promise.all(jobs.map(async ([name, job]) => {
      try { await job(); }
      catch (error) { logFailure(name, error); }
    }));
    try { await syncNotion(env); }
    catch (error) { logFailure("notion.sync", error); }
  },

  async fetch(request, env, context) {
    const url = new URL(request.url);
    const source = downloadSource(url.pathname);
    if (source) return serveDownload(request, env, source);
    const isAdmin = url.pathname === "/admin" || url.pathname.startsWith("/admin/");
    if (url.pathname === "/api/admin" || url.pathname.startsWith("/api/admin/")) {
      return new Response("Not found.", { status: 404 });
    }
    if (isAdmin || url.pathname === API_PREFIX || url.pathname.startsWith(`${API_PREFIX}/`)) {
      if (!env.ENTITLEMENTS_DB) {
        return new Response("Account service unavailable.", { status: 503, headers: { "cache-control": "no-store" } });
      }
      try {
        const app = createApp(null, { env, apiBasePath: API_PREFIX });
        return await app(isAdmin ? request : rewriteRequestForBackend(request), env, context);
      } catch (error) {
        logFailure(isAdmin ? "admin.request" : "api.request", error);
        return new Response("Account service unavailable.", { status: 503, headers: { "cache-control": "no-store" } });
      }
    }
    return env.ASSETS.fetch(request);
  },
};
