import { readAdminSession } from "./admin-session.js";
import { loginPage } from "./admin-html.js";

export const PANEL_PREFIX = "/admin";
export const PANEL_HOME = PANEL_PREFIX + "/";
export const PANEL_SIGN_IN = PANEL_PREFIX + "/sign-in";
export const panelOrigin = env => env?.STRIPE_TEST_MODE_ONLY === "true"
  ? null
  : env?.ADMIN_ORIGIN ?? "https://officeresume.com";

export const adminHeaders = {
  "cache-control": "private, no-store",
  "content-security-policy": "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'",
  "referrer-policy": "same-origin",
  "x-content-type-options": "nosniff",
  "x-frame-options": "DENY",
  "x-robots-tag": "noindex, nofollow",
};

export function withAdminHeaders(response, extra = {}) {
  const headers = new Headers(response.headers);
  for (const [name, value] of Object.entries({ ...adminHeaders, ...extra })) headers.set(name, value);
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}

export async function servePanel(request, env, clock = Date.now) {
  const url = new URL(request.url);
  const origin = panelOrigin(env);
  if (!origin || url.origin !== origin) return new Response(null, { status: 404, headers: adminHeaders });
  const asset = url.pathname.startsWith(PANEL_PREFIX + "/assets/");
  const known = [PANEL_PREFIX, PANEL_HOME, PANEL_SIGN_IN, PANEL_PREFIX + "/theme.js"].includes(url.pathname) || asset;
  if (!known) return new Response(null, { status: 404, headers: adminHeaders });
  if (!["GET", "HEAD"].includes(request.method)) return new Response(null, { status: 405, headers: { ...adminHeaders, Allow: "GET, HEAD" } });
  if (!env.ENTITLEMENTS_DB) return new Response("Back office unavailable", { status: 503, headers: adminHeaders });
  const session = await readAdminSession(request, env.ENTITLEMENTS_DB, clock());
  if (url.pathname === PANEL_SIGN_IN) {
    if (session) return new Response(null, { status: 303, headers: { ...adminHeaders, Location: PANEL_HOME } });
    return new Response(request.method === "HEAD" ? null : loginPage(), {
      headers: { ...adminHeaders, "content-type": "text/html; charset=utf-8" },
    });
  }
  if (!session) return new Response(null, { status: 303, headers: { ...adminHeaders, Location: PANEL_SIGN_IN } });
  if (url.pathname === PANEL_PREFIX) return new Response(null, { status: 308, headers: { ...adminHeaders, Location: PANEL_HOME } });
  const response = await env.ASSETS.fetch(new Request(url.origin + url.pathname, { method: request.method, headers: request.headers }));
  return withAdminHeaders(response, asset && response.ok
    ? { "cache-control": "private, max-age=31536000, immutable" } : {});
}
