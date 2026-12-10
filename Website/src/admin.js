import { loginPage } from "./admin-html.js";
import { readAdminSession, requestCookie, SESSION_COOKIE } from "./admin-session.js";
import { isDownloadID } from "./downloads.js";
import { PANEL_HOME, PANEL_SIGN_IN } from "./panel.js";
import { logAdminAction, logFailure } from "./operations.js";

const SIGN_IN_COOKIE = "__Host-office-resume-google";
const SESSION_SECONDS = 8 * 60 * 60;
const SIGN_IN_SECONDS = 10 * 60;
const GOOGLE_AUTHORIZE = "https://accounts.google.com/o/oauth2/v2/auth";
const GOOGLE_TOKEN = "https://oauth2.googleapis.com/token";
const GOOGLE_USERINFO = "https://openidconnect.googleapis.com/v1/userinfo";
const GOOGLE_CALLBACK_PATH = "/admin/google/callback";
const TOKEN = /^[a-f0-9]{64}$/;

const legacyPages = new Map([
  ["/admin", PANEL_HOME],
  ["/admin/", PANEL_HOME],
  ["/admin/accounts", PANEL_HOME + "#/accounts"],
  ["/admin/installations", PANEL_HOME + "#/installations"],
  ["/admin/incidents", PANEL_HOME + "#/incidents"],
  ["/admin/billing-check", PANEL_HOME + "#/stripe-check"],
]);

export function isAdminPath(path) {
  return path === "/admin" || path.startsWith("/admin/");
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
    method: "POST", redirect: "manual", signal: AbortSignal.timeout(10000),
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: clientID, client_secret: clientSecret, redirect_uri: callback,
      code, code_verifier: verifier, grant_type: "authorization_code",
    }),
  });
  if (!exchange.ok) return null;
  const accessToken = (await exchange.json().catch(() => null))?.access_token;
  if (typeof accessToken !== "string" || !accessToken) return null;
  const profile = await fetchImpl(GOOGLE_USERINFO, {
    redirect: "manual", signal: AbortSignal.timeout(10000), headers: { authorization: "Bearer " + accessToken },
  });
  if (!profile.ok) return null;
  const identity = await profile.json().catch(() => null);
  return identity?.email_verified === true && typeof identity.email === "string" ? identity.email : null;
}

export function createAdminRoutes({ db, origin, clientID, clientSecret, helpers }) {
  const { nowMillis, fetchImpl, normalize, randomToken, timingSafeEqual, digest } = helpers;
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
    return redirect(authorize.href, [cookie(SIGN_IN_COOKIE, `${state}.${verifier}`, SIGN_IN_SECONDS)]);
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
    const owner = await db.prepare("SELECT id FROM accounts WHERE is_admin = 1 AND email = ?").bind(email).first();
    if (!owner) return fail("This Google account does not have back-office access.", 403);

    const token = randomToken();
    const now = nowMillis();
    await db.batch([
      db.prepare("UPDATE accounts SET email_verified_at = ? WHERE id = ? AND email_verified_at IS NULL").bind(now, owner.id),
      db.prepare("INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at) VALUES (?, ?, 'admin', ?, ?)")
        .bind(await digest(token), owner.id, now, now + SESSION_SECONDS * 1000),
    ]);
    return redirect(PANEL_HOME, [clearSignIn, cookie(SESSION_COOKIE, token, SESSION_SECONDS)]);
  }

  return async function adminRoute(request) {
    const url = new URL(request.url);
    const path = url.pathname;
    const method = request.method;
    if (url.origin !== origin) return reply("Not found.", 404);

    try {
      if (method === "GET" && path === "/admin/google") return await signIn();
      if (method === "GET" && path === GOOGLE_CALLBACK_PATH) return await completeSignIn(request, url);
      if (method === "POST" && path === "/admin/sign-out") {
        if (request.headers.get("Origin") !== origin) return reply("Open the back office to sign out.", 403);
        const session = await readAdminSession(request, db, nowMillis(), digest);
        if (session) {
          await db.prepare("DELETE FROM sessions WHERE kind = 'admin' AND token_hash = ?").bind(session.tokenHash).run();
          await logAdminAction(db, "admin.sign_out", session.id, session.id, "applied");
        }
        return redirect(PANEL_SIGN_IN, [cookie(SESSION_COOKIE, "", 0)]);
      }
      if (method === "GET" || method === "HEAD") {
        const destination = legacyPages.get(path);
        if (destination) return redirect(destination);
        const incident = /^\/admin\/incidents\/([^/]+)(?:\/log\.txt)?$/.exec(path);
        if (incident && isDownloadID(incident[1])) return redirect(PANEL_HOME + "#/incidents/" + incident[1] + "/show");
      }
      return reply("Not found.", 404);
    } catch (error) {
      logFailure("admin.request", error);
      return html(loginPage("Sign-in is temporarily unavailable. Please try again."), 503);
    }
  };
}
