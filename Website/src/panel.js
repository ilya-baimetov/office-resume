import { readAdminSession } from "./admin-session.js";

export const PANEL_PREFIX = "/backoffice";
export const panelOrigin = env => env.SITE_ORIGIN ?? "https://officeresume.com";

const security = {
  "cache-control": "private, no-store",
  "content-security-policy": "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'",
  "referrer-policy": "no-referrer",
  "x-content-type-options": "nosniff",
};

export async function servePanel(request, env, clock = Date.now) {
  const url = new URL(request.url);
  if (url.origin !== panelOrigin(env)) return new Response(null, { status: 404, headers: security });
  if (!["GET", "HEAD"].includes(request.method)) return new Response(null, { status: 405, headers: { ...security, Allow: "GET, HEAD" } });
  if (!env.ENTITLEMENTS_DB) return new Response("Back office unavailable", { status: 503, headers: security });
  const session = await readAdminSession(request, env.ENTITLEMENTS_DB, clock());
  if (!session) return new Response(null, { status: 303, headers: { ...security, Location: "/admin" } });
  if (url.pathname === PANEL_PREFIX) return new Response(null, { status: 308, headers: { ...security, Location: PANEL_PREFIX + "/" } });
  const asset = url.pathname.startsWith(PANEL_PREFIX + "/assets/");
  if (!asset && url.pathname !== PANEL_PREFIX + "/") return new Response(null, { status: 404, headers: security });
  const response = await env.ASSETS.fetch(new Request(url.origin + url.pathname, { method: request.method, headers: request.headers }));
  const headers = new Headers(response.headers);
  for (const [name, value] of Object.entries(security)) headers.set(name, value);
  if (asset && response.ok) headers.set("cache-control", "private, max-age=31536000, immutable");
  return new Response(response.body, { status: response.status, headers });
}
