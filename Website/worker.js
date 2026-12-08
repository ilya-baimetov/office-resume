import { LaunchCheckouts, launchCatalog } from "./src/launch-checkouts.js";
import { createApp } from "./src/billing.js";
import { serveDownload, downloadSource } from "./src/downloads.js";
import { syncNotion } from "./src/notion.js";
import { expireIncidentLogs } from "./src/incidents.js";

const API_PREFIX = "/api";

function rewriteRequestForBackend(request) {
  const url = new URL(request.url);
  const suffix = url.pathname.slice(API_PREFIX.length) || "/";
  url.pathname = suffix.startsWith("/") ? suffix : `/${suffix}`;
  return new Request(url.toString(), request);
}

export default {
  async scheduled(_controller, env) {
    if (env.ENTITLEMENTS_DB) {
      if (env.STRIPE_LAUNCH_PRICE_LIFETIME) {
        try {
          const checkouts = new LaunchCheckouts(env.ENTITLEMENTS_DB, { nowMillis: Date.now, fetchImpl: fetch.bind(globalThis),
            stripeSecretKey: env.STRIPE_SECRET_KEY, catalog: launchCatalog(env) });
          await checkouts.reconcileExpired();
        } catch { console.error("Office Resume checkout reconciliation failed."); }
      }
      try { await expireIncidentLogs(env.ENTITLEMENTS_DB); }
      catch { console.error("Office Resume incident log expiration failed."); }
    }
    await syncNotion(env);
  },

  async fetch(request, env, context) {
    const url = new URL(request.url);
    const source = downloadSource(url.pathname);
    if (source) return serveDownload(request, env, source);
    const isAdmin = url.pathname === "/admin" || url.pathname.startsWith("/admin/");
    if (isAdmin || url.pathname === API_PREFIX || url.pathname.startsWith(`${API_PREFIX}/`)) {
      if (!globalThis.__officeResumeUnifiedWorkerApp) {
        globalThis.__officeResumeUnifiedWorkerApp = createApp(null, {
          env,
          apiBasePath: API_PREFIX,
        });
      }

      return globalThis.__officeResumeUnifiedWorkerApp(
        isAdmin ? request : rewriteRequestForBackend(request),
        env,
        context,
      );
    }

    return env.ASSETS.fetch(request);
  },
};
