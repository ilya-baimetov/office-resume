import { dashboard, installationsPage, loginPage, adminPage } from "./admin-html.js";

const SESSION_COOKIE = "__Host-office-resume-admin";
const SIGN_IN_COOKIE = "__Host-office-resume-google";
const SESSION_SECONDS = 8 * 60 * 60;
const SIGN_IN_SECONDS = 10 * 60;
const GOOGLE_AUTHORIZE = "https://accounts.google.com/o/oauth2/v2/auth";
const GOOGLE_TOKEN = "https://oauth2.googleapis.com/token";
const GOOGLE_USERINFO = "https://openidconnect.googleapis.com/v1/userinfo";
const GOOGLE_CALLBACK_PATH = "/admin/google/callback";
const TOKEN = /^[a-f0-9]{64}$/;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const FILTERS = new Map([
  ["all", "1 = 1"],
  ["downloaded", "installed_at IS NULL"],
  ["installed", "installed_at IS NOT NULL"],
  ["activated", "activated_at IS NOT NULL"],
]);
const PAGE_SIZE = 40;

export function isAdminPath(path) {
  return path === "/admin" || path.startsWith("/admin/");
}

export async function hasComplimentaryAccess(db, email, legacyEmails) {
  if (!db) return legacyEmails.has(email);
  const row = await db.prepare("SELECT enabled FROM complimentary_access WHERE email = ?").bind(email).first();
  return row ? row.enabled === 1 : legacyEmails.has(email);
}

const HEADERS = {
  "cache-control": "private, no-store",
  "referrer-policy": "same-origin",
  "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'",
  "x-content-type-options": "nosniff",
  "x-robots-tag": "noindex, nofollow",
};

function reply(body, status, extra = {}) {
  return new Response(body, { status, headers: { ...HEADERS, ...extra } });
}

function html(body, status = 200, extra = {}) {
  return reply(body, status, { "content-type": "text/html; charset=utf-8", ...extra });
}

function cookie(name, value, seconds) {
  return `${name}=${value}; Max-Age=${seconds}; Path=/; Secure; HttpOnly; SameSite=Lax`;
}

function requestCookie(request, name) {
  return (request.headers.get("Cookie") ?? "").split(";").map(part => part.trim())
    .find(part => part.startsWith(name + "="))?.slice(name.length + 1) ?? "";
}

function redirect(url, cookies = []) {
  const headers = new Headers({ ...HEADERS, Location: url });
  for (const value of cookies) headers.append("Set-Cookie", value);
  return new Response(null, { status: 303, headers });
}

async function pkceChallenge(verifier) {
  const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
  return btoa(String.fromCharCode(...new Uint8Array(bytes))).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

async function googleEmail(fetchImpl, { code, clientID, clientSecret, callback, verifier }) {
  // This Worker rejects non-2xx responses without forwarding OAuth credentials on redirects.
  const exchange = await fetchImpl(GOOGLE_TOKEN, {
    method: "POST", redirect: "manual",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: clientID, client_secret: clientSecret, redirect_uri: callback,
      code, code_verifier: verifier, grant_type: "authorization_code",
    }),
  });
  if (!exchange.ok) return null;
  const { access_token: accessToken } = await exchange.json();
  if (typeof accessToken !== "string" || !accessToken) return null;
  const profile = await fetchImpl(GOOGLE_USERINFO, {
    redirect: "manual", headers: { authorization: "Bearer " + accessToken },
  });
  if (!profile.ok) return null;
  const identity = await profile.json();
  return identity.email_verified === true && typeof identity.email === "string" ? identity.email : null;
}

function filters(fields) {
  const query = typeof fields.q === "string" ? fields.q.trim().toLowerCase().slice(0, 254) : "";
  const requestedPage = Number(fields.page);
  const page = Number.isSafeInteger(requestedPage) && requestedPage > 0 &&
    requestedPage <= Math.floor(Number.MAX_SAFE_INTEGER / PAGE_SIZE) ? requestedPage : 1;
  return { query, page };
}

async function readDashboard(db, legacyEmails, fields) {
  const state = FILTERS.has(fields.state) ? fields.state : "all";
  const { query, page } = filters(fields);
  const statements = [
    db.prepare(`SELECT count(*) AS downloaded, count(installed_at) AS installed, count(activated_at) AS activated,
      count(CASE WHEN source = 'website' THEN 1 END) AS website, count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app
      FROM downloads`),
    db.prepare(`SELECT id, downloaded_at, installed_at, activated_at, email, source FROM downloads
      WHERE (${FILTERS.get(state)}) AND (instr(id, ?) > 0 OR instr(COALESCE(email, ''), ?) > 0)
      ORDER BY downloaded_at DESC, id DESC LIMIT ? OFFSET ?`).bind(query, query, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE),
    db.prepare("SELECT email, enabled FROM complimentary_access ORDER BY email"),
  ];
  const [counts, downloads, grants] = await db.batch(statements);
  const emails = new Set(legacyEmails);
  for (const grant of grants.results) {
    if (grant.enabled) emails.add(grant.email);
    else emails.delete(grant.email);
  }
  return {
    totals: counts.results[0], rows: downloads.results.slice(0, PAGE_SIZE), hasNext: downloads.results.length > PAGE_SIZE,
    emails: [...emails].sort(), state, query, page,
  };
}

async function readInstallations(db, fields) {
  const { query, page } = filters(fields);
  const filter = "WHERE instr(email, ?) > 0 OR instr(installation_id, ?) > 0";
  const [count, items] = await db.batch([
    db.prepare(`SELECT count(*) AS total FROM app_installations ${filter}`).bind(query, query),
    db.prepare(`SELECT installation_id, build, email, recorded_at FROM app_installations ${filter}
      ORDER BY recorded_at DESC, installation_id, build DESC LIMIT ? OFFSET ?`)
      .bind(query, query, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE),
  ]);
  return { total: count.results[0].total, rows: items.results.slice(0, PAGE_SIZE),
    hasNext: items.results.length > PAGE_SIZE, query, page };
}

export function createAdminRoutes({ db, legacyEmails, origin, clientID, clientSecret, helpers }) {
  const { nowMillis, fetchImpl, escapeHTML, normalize, parseRequestBody, randomToken, timingSafeEqual, digest } = helpers;
  const callback = origin + GOOGLE_CALLBACK_PATH;
  const clearSignIn = cookie(SIGN_IN_COOKIE, "", 0);

  async function signIn() {
    if (!clientID || !clientSecret || !db) return html(loginPage("Google sign-in is not configured."), 503);
    const state = randomToken();
    const verifier = randomToken();
    const authorize = new URL(GOOGLE_AUTHORIZE);
    authorize.search = new URLSearchParams({
      client_id: clientID, redirect_uri: callback, response_type: "code", scope: "openid email",
      state, code_challenge: await pkceChallenge(verifier), code_challenge_method: "S256", prompt: "select_account",
    }).toString();
    return redirect(authorize.href, [cookie(SIGN_IN_COOKIE, state + "." + verifier, SIGN_IN_SECONDS)]);
  }

  async function completeSignIn(request, url) {
    const [state, verifier] = requestCookie(request, SIGN_IN_COOKIE).split(".");
    const returnedState = url.searchParams.get("state") ?? "";
    const code = url.searchParams.get("code");
    const fail = (message, status) => html(loginPage(message), status, { "Set-Cookie": clearSignIn });
    if (!clientID || !clientSecret || !db) return fail("Google sign-in is not configured.", 503);
    if (!TOKEN.test(state ?? "") || !TOKEN.test(verifier ?? "") || !TOKEN.test(returnedState)
      || !timingSafeEqual(state, returnedState) || !code || code.length > 2048) {
      return fail("Sign-in expired or was canceled. Please try again.", 400);
    }

    const email = normalize(await googleEmail(fetchImpl, { code, clientID, clientSecret, callback, verifier }));
    if (!email) return fail("Google could not verify your sign-in. Please try again.", 401);
    const owner = await db.prepare("SELECT 1 FROM admin_accounts WHERE email = ?").bind(email).first();
    if (!owner) return fail("This Google account does not have dashboard access.", 403);

    const token = randomToken();
    const now = nowMillis();
    await db.batch([
      db.prepare("DELETE FROM admin_sessions WHERE expires_at <= ?").bind(now),
      db.prepare("INSERT INTO admin_sessions (token_hash, email, expires_at) VALUES (?, ?, ?)")
        .bind(await digest(token), email, now + SESSION_SECONDS * 1000),
    ]);
    return redirect("/admin", [clearSignIn, cookie(SESSION_COOKIE, token, SESSION_SECONDS)]);
  }

  return async function adminRoute(request) {
    const url = new URL(request.url);
    const path = url.pathname;
    const method = request.method;
    if (url.origin !== origin) return reply("Not found.", 404);
    if (method === "POST" && request.headers.get("Origin") !== origin) {
      return html(adminPage("Forbidden", "<p>Open the dashboard to make this change.</p>"), 403);
    }

    try {
      if (method === "GET" && path === "/admin/google") return await signIn();
      if (method === "GET" && path === GOOGLE_CALLBACK_PATH) return await completeSignIn(request, url);

      const token = requestCookie(request, SESSION_COOKIE);
      const tokenHash = db && TOKEN.test(token) ? await digest(token) : null;
      const session = tokenHash && await db.prepare(`SELECT admin_sessions.email FROM admin_sessions
        JOIN admin_accounts USING (email) WHERE token_hash = ? AND expires_at > ?`)
        .bind(tokenHash, nowMillis()).first();

      if (!session) {
        return html(loginPage(), method === "GET" && (path === "/admin" || path === "/admin/") ? 200 : 401);
      }
      if (method === "POST" && path === "/admin/sign-out") {
        await db.prepare("DELETE FROM admin_sessions WHERE token_hash = ?").bind(tokenHash).run();
        return redirect("/admin", [cookie(SESSION_COOKIE, "", 0)]);
      }
      if (method === "POST" && path === "/admin/complimentary") {
        const fields = await parseRequestBody(request);
        const email = normalize(fields.email);
        const action = fields.action;
        if (email.length > 254 || !EMAIL.test(email) || (action !== "grant" && action !== "remove")) {
          return redirect("/admin?notice=invalid#complimentary");
        }
        await db.prepare(`INSERT INTO complimentary_access (email, enabled, changed_at) VALUES (?, ?, ?)
          ON CONFLICT(email) DO UPDATE SET enabled = excluded.enabled, changed_at = excluded.changed_at`)
          .bind(email, action === "grant" ? 1 : 0, nowMillis()).run();
        return redirect("/admin?notice=" + action + "#complimentary");
      }
      if (path === "/admin/installations" && (method === "GET" || method === "POST")) {
        const fields = method === "POST" ? (await parseRequestBody(request)) ?? {} : {};
        return html(installationsPage(await readInstallations(db, fields), escapeHTML));
      }
      if ((method === "GET" && (path === "/admin" || path === "/admin/")) ||
          (method === "POST" && path === "/admin/downloads")) {
        const fields = method === "POST" ? await parseRequestBody(request) : {};
        const data = await readDashboard(db, legacyEmails, fields);
        return html(dashboard({ ...data, email: session.email, notice: url.searchParams.get("notice") }, escapeHTML));
      }
      return html(adminPage("Page unavailable", '<p><a href="/admin">Return to dashboard</a></p>'), 404);
    } catch {
      console.error("Office Resume dashboard request failed.");
      return html(adminPage("Dashboard temporarily unavailable", '<p><a href="/admin">Try again</a></p>'), 503);
    }
  };
}
