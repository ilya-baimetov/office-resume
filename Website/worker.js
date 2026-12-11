import { LaunchCheckouts, launchCatalog, stripeKeyFromEnvironment } from "./src/launch-checkouts.js";
import { createApp } from "./src/billing.js";
import { serveDownload, downloadSource } from "./src/downloads.js";
import { isAdminPath } from "./src/admin.js";
import { adminHeaders, PANEL_PREFIX, panelOrigin, servePanel } from "./src/panel.js";
import { BACKOFFICE_PREFIX, serveBackoffice } from "./src/backoffice/api.js";
import { expireIncidentLogs } from "./src/incidents.js";
import { logFailure } from "./src/operations.js";

const API_PREFIX = "/api";
const EVENT_RETENTION_MS = 30 * 86400_000;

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

async function purgeEvents(db, now) {
  const cutoff = now - EVENT_RETENTION_MS;
  await db.batch([
    db.prepare(`UPDATE outbox_state SET floor = MAX(floor, COALESCE((SELECT MAX(id) FROM events
      WHERE at < ?1 AND id < COALESCE((SELECT MIN(id) FROM events WHERE at >= ?1), 9223372036854775807)), 0))
      WHERE id = 1`).bind(cutoff),
    db.prepare("DELETE FROM events WHERE id <= (SELECT floor FROM outbox_state WHERE id = 1)"),
  ]);
}

export default {
  async scheduled(_controller, env) {
    if (!env.ENTITLEMENTS_DB) return;
    const db = env.ENTITLEMENTS_DB;
    const now = Date.now();
    const jobs = [
      ["temporary row cleanup", () => purgeExpired(env.ENTITLEMENTS_DB, now)],
      ["incident log expiration", () => expireIncidentLogs(db, now)],
      ["back-office outbox retention", () => purgeEvents(db, now)],
    ];
    if (env.STAGING_DB) {
      jobs.push(["staging temporary row cleanup", () => purgeExpired(env.STAGING_DB, now)],
        ["staging back-office retention", () => purgeEvents(env.STAGING_DB, now)]);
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
  },

  async fetch(request, env, context) {
    const url = new URL(request.url);
    const backoffice = url.pathname === BACKOFFICE_PREFIX || url.pathname.startsWith(BACKOFFICE_PREFIX + "/");
    const isAdminAuth = isAdminPath(url.pathname);
    if (!backoffice && !isAdminAuth && (url.pathname === PANEL_PREFIX || url.pathname.startsWith(PANEL_PREFIX + "/"))) {
      try { return await servePanel(request, env); }
      catch (error) { logFailure("backoffice.panel", error); return new Response("Admin console unavailable", { status: 503, headers: adminHeaders }); }
    }
    if (isAdminAuth && url.origin !== panelOrigin(env)) return new Response(null, { status: 404, headers: adminHeaders });
    const source = downloadSource(url.pathname);
    if (url.pathname === "/api/admin" || url.pathname.startsWith("/api/admin/")) {
      return new Response("Not found.", { status: 404 });
    }
    if (backoffice || source || isAdminAuth || url.pathname === API_PREFIX || url.pathname.startsWith(`${API_PREFIX}/`)) {
      const db = env.ENTITLEMENTS_DB;
      try {
        if (backoffice) return await serveBackoffice(request, env);
        if (source) return await serveDownload(request, env, source, db);
        if (!db) {
          return new Response("Account service unavailable.", { status: 503, headers: isAdminAuth ? adminHeaders : { "cache-control": "no-store" } });
        }
        const app = createApp(null, { env, d1: db, apiBasePath: API_PREFIX });
        return await app(isAdminAuth ? request : rewriteRequestForBackend(request), env, context);
      } catch (error) {
        logFailure(isAdminAuth ? "admin.request" : "api.request", error);
        return new Response("Account service unavailable.", { status: 503, headers: isAdminAuth ? adminHeaders : { "cache-control": "no-store" } });
      }
    }
    return env.ASSETS.fetch(request);
  },
};
