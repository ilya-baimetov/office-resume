import { LaunchCheckouts, launchCatalog, stripeKeyFromEnvironment } from "./src/launch-checkouts.js";
import { createApp } from "./src/billing.js";
import { serveDownload, downloadSource } from "./src/downloads.js";
import { PANEL_PREFIX, servePanel } from "./src/panel.js";
import { BACKOFFICE_PREFIX, serveBackoffice } from "./src/backoffice/api.js";
import { lastEvent, purgeEvents, ring } from "./src/backoffice/feed.js";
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

async function outboxStart(env) {
  if (!env.BACKOFFICE_WEBHOOK_URL || !env.ENTITLEMENTS_DB) return null;
  try { return await lastEvent(env.ENTITLEMENTS_DB); }
  catch (error) { logFailure("reporting.outbox", error); return null; }
}

export default {
  async scheduled(_controller, env) {
    if (!env.ENTITLEMENTS_DB) return;
    const db = env.ENTITLEMENTS_DB;
    const before = await outboxStart(env);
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
    await ring(env, before);
  },

  async fetch(request, env, context) {
    const url = new URL(request.url);
    const backoffice = url.pathname === BACKOFFICE_PREFIX || url.pathname.startsWith(BACKOFFICE_PREFIX + "/");
    if (!backoffice && (url.pathname === PANEL_PREFIX || url.pathname.startsWith(PANEL_PREFIX + "/"))) {
      try { return await servePanel(request, env); }
      catch (error) { logFailure("backoffice.panel", error); return new Response("Back office unavailable", { status: 503 }); }
    }
    const source = downloadSource(url.pathname);
    const isAdmin = url.pathname === "/admin" || url.pathname.startsWith("/admin/");
    if (url.pathname === "/api/admin" || url.pathname.startsWith("/api/admin/")) {
      return new Response("Not found.", { status: 404 });
    }
    if (backoffice || source || isAdmin || url.pathname === API_PREFIX || url.pathname.startsWith(`${API_PREFIX}/`)) {
      const before = !backoffice || request.method === "POST" && url.pathname === BACKOFFICE_PREFIX + "/commands"
        ? await outboxStart(env) : null;
      const db = env.ENTITLEMENTS_DB;
      try {
        if (backoffice) return await serveBackoffice(request, env);
        if (source) return await serveDownload(request, env, source, db);
        if (!db) {
          return new Response("Account service unavailable.", { status: 503, headers: { "cache-control": "no-store" } });
        }
        const app = createApp(null, { env, d1: db, apiBasePath: API_PREFIX });
        return await app(isAdmin ? request : rewriteRequestForBackend(request), env, context);
      } catch (error) {
        logFailure(isAdmin ? "admin.request" : "api.request", error);
        return new Response("Account service unavailable.", { status: 503, headers: { "cache-control": "no-store" } });
      } finally {
        if (before !== null) {
          const send = ring(env, before);
          if (context?.waitUntil) context.waitUntil(send);
          else await send;
        }
      }
    }
    return env.ASSETS.fetch(request);
  },
};
