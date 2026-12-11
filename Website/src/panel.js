import { readAdminSession } from "./admin-session.js";
import { loginPage } from "./admin-html.js";

export const PANEL_PREFIX = "/admin";
export const PANEL_HOME = PANEL_PREFIX + "/";
export const PANEL_SIGN_IN = PANEL_PREFIX + "/sign-in";
export const panelOrigin = env => env?.STRIPE_TEST_MODE_ONLY === "true"
  ? null
  : env?.ADMIN_ORIGIN ?? "https://officeresume.com";

const security = {
  "cache-control": "private, no-store",
  "content-security-policy": "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'",
  "referrer-policy": "same-origin",
  "x-content-type-options": "nosniff",
  "x-robots-tag": "noindex, nofollow",
};

export async function servePanel(request, env, clock = Date.now) {
  const url = new URL(request.url);
  const origin = panelOrigin(env);
  if (!origin || url.origin !== origin) return new Response(null, { status: 404, headers: security });
  const asset = url.pathname.startsWith(PANEL_PREFIX + "/assets/");
  const known = url.pathname === PANEL_PREFIX || url.pathname === PANEL_HOME || url.pathname === PANEL_SIGN_IN || asset;
  if (!known) return new Response(null, { status: 404, headers: security });
  if (!["GET", "HEAD"].includes(request.method)) return new Response(null, { status: 405, headers: { ...security, Allow: "GET, HEAD" } });
  if (!env.ENTITLEMENTS_DB) return new Response("Back office unavailable", { status: 503, headers: security });
  const session = await readAdminSession(request, env.ENTITLEMENTS_DB, clock());
  if (url.pathname === PANEL_SIGN_IN) {
    if (session) return new Response(null, { status: 303, headers: { ...security, Location: PANEL_HOME } });
    return new Response(request.method === "HEAD" ? null : loginPage(), {
      headers: { ...security, "content-type": "text/html; charset=utf-8" },
    });
  }
  if (!session) return new Response(null, { status: 303, headers: { ...security, Location: PANEL_SIGN_IN } });
  if (url.pathname === PANEL_PREFIX) return new Response(null, { status: 308, headers: { ...security, Location: PANEL_HOME } });
  const response = await env.ASSETS.fetch(new Request(url.origin + url.pathname, { method: request.method, headers: request.headers }));
  const headers = new Headers(response.headers);
  for (const [name, value] of Object.entries(security)) headers.set(name, value);
  if (asset && response.ok) headers.set("cache-control", "private, max-age=31536000, immutable");
  return new Response(response.body, { status: response.status, headers });
}
