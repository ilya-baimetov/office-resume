import { accountsPage, billingCheckPage, dashboard, deletionPreviewPage, installationsPage, incidentsPage, incidentPage, loginPage, adminPage } from "./admin-html.js";
import { incidentText } from "./incidents.js";
import { executeCommands } from "./backoffice/commands.js";
import { createToken } from "./backoffice/tokens.js";
import { Problem } from "./backoffice/problems.js";
import { isDownloadID } from "./downloads.js";
import { latestSubscription } from "./entitlements.js";
import { logAdminAction, logFailure } from "./operations.js";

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
const INCIDENTS_PATH = "/admin/incidents";
const INCIDENT_COLUMNS = "i.id, i.received_at, a.email AS account_email, i.app_version, i.build, i.resolved_at, i.log_expires_at";

function incidentRoute(path) {
  const match = /^\/admin\/incidents\/([^/]+)(?:\/(log\.txt|resolve))?$/.exec(path);
  return match && isDownloadID(match[1]) ? { id: match[1], action: match[2] } : null;
}

function incidentDestination(path) {
  if (path === INCIDENTS_PATH) return path;
  if (["/admin/accounts", "/admin/billing-check"].includes(path)) return path;
  const incident = incidentRoute(path);
  return incident ? `${INCIDENTS_PATH}/${incident.id}` : "/admin";
}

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

function filters(fields) {
  const query = typeof fields.q === "string" ? fields.q.trim().toLowerCase().slice(0, 254) : "";
  return { query, cursor: fields.cursor };
}

function rowPage(fields, prefix, keys) {
  let cursor = null;
  if (typeof fields === "string" && fields.length <= 320) {
    try {
      const value = JSON.parse(fields);
      if (Array.isArray(value) && value.length === keys.length + 1 && ["before", "after"].includes(value[0]) &&
          Number.isSafeInteger(value[1]) && typeof value[2] === "string" && value[2].length <= 128 &&
          (keys.length === 2 || Number.isSafeInteger(value[3]))) cursor = value;
    } catch {
      // An invalid cursor starts from the newest page.
    }
  }
  const before = cursor?.[0] === "before";
  const columns = keys.map(key => prefix + key);
  const operator = before ? ">" : "<";
  return {
    clause: cursor ? ` AND (${columns.join(", ")}) ${operator} (${keys.map(() => "?").join(", ")})` : "",
    args: cursor?.slice(1) ?? [],
    order: columns.map(column => `${column} ${before ? "ASC" : "DESC"}`).join(", "),
    result(items) {
      const more = items.length > PAGE_SIZE;
      const rows = items.slice(0, PAGE_SIZE);
      if (before) rows.reverse();
      const encode = (direction, row) => JSON.stringify([direction, ...keys.map(key => row[key])]);
      return {
        rows,
        previous: rows.length && (before ? more : cursor) ? encode("before", rows[0]) : null,
        next: rows.length && (before || more) ? encode("after", rows.at(-1)) : null,
      };
    },
  };
}

async function readDashboard(db, fields) {
  const state = FILTERS.has(fields.state) ? fields.state : "all";
  const { query, cursor } = filters(fields);
  const page = rowPage(cursor, "d.", ["downloaded_at", "id"]);
  const filter = query ? "AND (instr(d.id, ?) > 0 OR instr(COALESCE(a.email, ''), ?) > 0)" : "";
  const search = query ? [query, query] : [];
  const statements = [
    db.prepare(`SELECT count(*) AS downloaded, count(installed_at) AS installed, count(activated_at) AS activated,
      count(CASE WHEN source = 'website' THEN 1 END) AS website, count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app
      FROM downloads`),
    db.prepare(`SELECT d.id, d.downloaded_at, d.installed_at, d.activated_at, a.email, d.source
      FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id WHERE (${FILTERS.get(state)}) ${filter}
      ${page.clause} ORDER BY ${page.order} LIMIT ?`).bind(...search, ...page.args, PAGE_SIZE + 1),
    db.prepare("SELECT email FROM accounts WHERE complimentary_enabled = 1 ORDER BY email"),
  ];
  const [counts, downloads, grants] = await db.batch(statements);
  return {
    totals: counts.results[0], ...page.result(downloads.results),
    emails: grants.results.map(row => row.email), state, query,
  };
}

async function readInstallations(db, fields) {
  const { query, cursor } = filters(fields);
  const page = rowPage(cursor, "i.", ["recorded_at", "installation_id", "build"]);
  const querySource = "FROM installations i LEFT JOIN accounts a ON a.id = i.account_id";
  const filter = query ? "WHERE (instr(a.email, ?) > 0 OR instr(i.installation_id, ?) > 0)" : "WHERE 1";
  const search = query ? [query, query] : [];
  const total = query ? db.prepare(`SELECT count(*) AS total ${querySource} ${filter}`).bind(...search)
    : db.prepare("SELECT count(*) AS total FROM installations");
  const [count, items] = await db.batch([
    total,
    db.prepare(`SELECT i.installation_id, i.build, a.email, i.recorded_at ${querySource} ${filter}
      ${page.clause} ORDER BY ${page.order} LIMIT ?`)
      .bind(...search, ...page.args, PAGE_SIZE + 1),
  ]);
  return { total: count.results[0].total, ...page.result(items.results), query };
}

async function readAccount(db, value, byID, now) {
  const account = await db.prepare(`SELECT a.id, a.email, a.email_verified_at, a.trial_ends_at,
    s.plan, s.status, s.period_ends_at, s.updated_at AS stripe_synced_at,
    (SELECT MAX(updates_until) FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
      AND state = 'paid' AND license_revoked_at IS NULL) AS updates_until,
    CASE WHEN a.complimentary_enabled = 1 THEN 'Complimentary'
      WHEN s.status IN ('active','trialing') AND s.period_ends_at > ?2 THEN 'Subscription'
      WHEN EXISTS (SELECT 1 FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
        AND state = 'paid' AND license_revoked_at IS NULL) THEN 'Lifetime'
      WHEN a.trial_ends_at > ?2 THEN 'Trial' ELSE 'None' END AS access
    FROM accounts a LEFT JOIN subscriptions s ON s.stripe_subscription_id = (${latestSubscription})
    WHERE a.${byID ? "id" : "email"} = ?1`).bind(value, now).first();
  if (!account) return null;
  const [sessions, checkouts] = await db.batch([
    db.prepare(`SELECT created_at, expires_at FROM sessions WHERE account_id = ? AND kind = 'app'
      AND expires_at > ? ORDER BY created_at DESC`).bind(account.id, now),
    db.prepare(`SELECT c.id, c.plan, c.state, c.paid_at, c.updates_until, c.refunded_cents, c.dispute_status, c.license_revoked_at,
      s.status AS subscription_status FROM checkouts c LEFT JOIN subscriptions s ON s.checkout_id = c.id
      WHERE c.account_id = ? AND c.stripe_session_id IS NOT NULL ORDER BY c.created_at DESC, c.id DESC LIMIT 10`).bind(account.id),
  ]);
  return { ...account, sessions: sessions.results, checkouts: checkouts.results };
}

async function readDeletionPreview(db, id) {
  return db.prepare(`SELECT a.email, a.is_admin,
    (SELECT COUNT(*) FROM sessions WHERE account_id = a.id) AS sessions,
    (SELECT COUNT(*) FROM challenges WHERE account_id = a.id OR email = a.email) AS challenges,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state = 'paid') AS receipts,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state IN ('reserved','payment_pending')) AS pending_checkouts,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state IN ('draft','expired','canceled')) AS unused_checkouts,
    (SELECT COUNT(*) FROM subscriptions WHERE account_id = a.id) AS subscriptions,
    (SELECT COUNT(*) FROM downloads WHERE account_id = a.id) AS downloads,
    (SELECT COUNT(*) FROM installations WHERE account_id = a.id) AS installations,
    (SELECT COUNT(*) FROM incidents WHERE account_id = a.id) AS incidents,
    (SELECT COUNT(*) FROM incidents WHERE account_id = a.id AND log_json IS NOT NULL) AS incident_logs,
    (a.email_verified_at IS NOT NULL OR a.complimentary_version > 0)
      + (a.complimentary_enabled = 1 OR a.notion_grant_page_id IS NOT NULL)
      + (SELECT COUNT(*) FROM downloads WHERE account_id = a.id)
      + (SELECT COUNT(*) FROM installations WHERE account_id = a.id)
      + (SELECT COUNT(*) FROM incidents WHERE account_id = a.id) AS notion_pages
    FROM accounts a WHERE a.id = ?`).bind(id).first();
}

export function createAdminRoutes({ db, origin, clientID, clientSecret, checkBilling, recheckLifetime, recheckSubscription, helpers }) {
  const { nowMillis, fetchImpl, escapeHTML, normalize, parseRequestBody, randomToken, timingSafeEqual, digest } = helpers;
  const callback = origin + GOOGLE_CALLBACK_PATH;
  const clearSignIn = cookie(SIGN_IN_COOKIE, "", 0);

  async function signIn(destination) {
    if (!clientID || !clientSecret || !db) return html(loginPage("Google sign-in is not configured."), 503);
    const state = randomToken();
    const verifier = randomToken();
    const authorize = new URL(GOOGLE_AUTHORIZE);
    authorize.search = new URLSearchParams({
      client_id: clientID, redirect_uri: callback, response_type: "code", scope: "openid email",
      state, code_challenge: await pkceChallenge(verifier), code_challenge_method: "S256", prompt: "select_account",
    }).toString();
    return redirect(authorize.href, [cookie(SIGN_IN_COOKIE, `${state}.${verifier}.${destination}`, SIGN_IN_SECONDS)]);
  }

  async function completeSignIn(request, url) {
    const [state, verifier, destination = "/admin"] = requestCookie(request, SIGN_IN_COOKIE).split(".");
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
    if (!owner) return fail("This Google account does not have dashboard access.", 403);

    const token = randomToken();
    const now = nowMillis();
    await db.batch([
      db.prepare("UPDATE accounts SET email_verified_at = ? WHERE id = ? AND email_verified_at IS NULL").bind(now, owner.id),
      db.prepare("INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at) VALUES (?, ?, 'admin', ?, ?)")
        .bind(await digest(token), owner.id, now, now + SESSION_SECONDS * 1000),
    ]);
    return redirect(incidentDestination(destination), [clearSignIn, cookie(SESSION_COOKIE, token, SESSION_SECONDS)]);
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
      if (method === "GET" && path === "/admin/google") return await signIn(incidentDestination(url.searchParams.get("return")));
      if (method === "GET" && path === GOOGLE_CALLBACK_PATH) return await completeSignIn(request, url);

      const token = requestCookie(request, SESSION_COOKIE);
      const tokenHash = db && TOKEN.test(token) ? await digest(token) : null;
      const session = tokenHash && await db.prepare(`SELECT a.id, a.email FROM sessions s JOIN accounts a ON a.id = s.account_id
        WHERE s.kind = 'admin' AND a.is_admin = 1 AND s.token_hash = ? AND s.expires_at > ?`)
        .bind(tokenHash, nowMillis()).first();

      if (!session) {
        return html(loginPage("", incidentDestination(path)), method === "GET" && (path === "/admin" || path === "/admin/") ? 200 : 401);
      }
      if (method === "POST" && path === "/admin/sign-out") {
        await db.prepare("DELETE FROM sessions WHERE kind = 'admin' AND token_hash = ?").bind(tokenHash).run();
        await logAdminAction(db, "admin.sign_out", session.id, session.id, "applied");
        return redirect("/admin", [cookie(SESSION_COOKIE, "", 0)]);
      }
      if (path === "/admin/tokens" && (method === "GET" || method === "POST")) {
        let issued;
        let notice = "";
        if (method === "POST") {
          const fields = await parseRequestBody(request);
          if (fields.action === "create") {
            const name = typeof fields.name === "string" ? fields.name.trim() : "";
            const scopes = [fields.read === "on" && "read", fields.write === "on" && "write"].filter(Boolean);
            if (await db.prepare("SELECT 1 FROM tokens WHERE name = ?").bind(name).first()) notice = "Choose a unique token name.";
            else {
              try {
                issued = await createToken(db, name, scopes, nowMillis());
                await logAdminAction(db, "tokens.create", session.id, issued.id, "applied");
              } catch (error) {
                if (error instanceof Problem) notice = error.details.errors[0].message;
                else if (/UNIQUE constraint failed: tokens.name/i.test(String(error?.message))) notice = "Choose a unique token name.";
                else throw error;
              }
            }
          } else if (fields.action === "revoke" && typeof fields.id === "string") {
            const revoked = await db.prepare("UPDATE tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL RETURNING id")
              .bind(nowMillis(), fields.id).first();
            await logAdminAction(db, "tokens.revoke", session.id, revoked?.id ?? null, revoked ? "applied" : "no_change");
            return redirect("/admin/tokens");
          }
        }
        const { results } = await db.prepare("SELECT id, name, scope_read, scope_write, revoked_at FROM tokens ORDER BY name").all();
        const rows = results.map(row => `<tr><td>${escapeHTML(row.name)}</td>
          <td>${[row.scope_read && "Read", row.scope_write && "Write"].filter(Boolean).join(", ")}</td>
          <td>${row.revoked_at ? "Revoked" : `<form method="post">
          <input type="hidden" name="id" value="${escapeHTML(row.id)}">
          <button name="action" value="revoke">Revoke</button></form>`}</td></tr>`).join("");
        return html(adminPage("Back-office tokens", `<header><h1>Back-office tokens</h1><a href="/admin">Dashboard</a></header>
          ${notice ? `<p role="status">${escapeHTML(notice)}</p>` : ""}
          ${issued ? `<p>Copy this token now. It is shown once.</p><p><code>${escapeHTML(issued.secret)}</code></p>` : ""}
          <form class="actions card" method="post"><label>Name <input name="name" maxlength="80" required></label>
          <label><input type="checkbox" name="read" checked> Read</label><label><input type="checkbox" name="write"> Write</label>
          <button name="action" value="create">Create token</button></form>
          <table><thead><tr><th>Name</th><th>Scopes</th><th>Status</th></tr></thead><tbody>${rows}</tbody></table>`));
      }
      if (path === "/admin/billing-check" && (method === "GET" || method === "POST")) {
        const checks = method === "POST" ? await checkBilling() : null;
        return html(billingCheckPage(checks, escapeHTML), checks?.some(check => !check.ok) ? 503 : 200);
      }
      if (path === "/admin/accounts" && (method === "GET" || method === "POST")) {
        const fields = method === "POST" ? await parseRequestBody(request) : {};
        const email = normalize(fields.email);
        const result = email.length <= 254 && EMAIL.test(email) ? await readAccount(db, email, false, nowMillis()) : null;
        const notice = method === "POST" && !result ? "No account found for that email." : "";
        return html(accountsPage({ account: result, email, notice }, escapeHTML));
      }
      if (method === "POST" && ["/admin/accounts/sign-out", "/admin/accounts/recheck", "/admin/accounts/deletion-preview"].includes(path)) {
        const fields = await parseRequestBody(request);
        const accountID = fields.account;
        if (typeof accountID !== "string" || accountID.length < 1 || accountID.length > 128) {
          return html(adminPage("Invalid account", '<p><a href="/admin/accounts">Account lookup</a></p>'), 400);
        }
        if (path.endsWith("/deletion-preview")) {
          const preview = await readDeletionPreview(db, accountID);
          return html(deletionPreviewPage(preview, escapeHTML), preview ? 200 : 404);
        }
        const target = await db.prepare("SELECT id FROM accounts WHERE id = ?").bind(accountID).first();
        if (!target) return html(accountsPage({ email: "", notice: "Account not found." }, escapeHTML), 404);
        const now = nowMillis();
        let notice;
        if (path.endsWith("/sign-out")) {
          if (fields.confirm !== "yes") {
            return html(adminPage("Confirmation required", '<p><a href="/admin/accounts">Account lookup</a></p>'), 400);
          }
          await executeCommands({ db, actor: "admin", adminId: session.id, now }, [
            { type: "sessions.revoke_all", args: { account_id: target.id } },
          ]);
          notice = "All app sessions for this account were revoked.";
        } else {
          const checkout = fields.checkout;
          if (typeof checkout !== "string" || checkout.length < 1 || checkout.length > 128) {
            return html(adminPage("Invalid checkout", '<p><a href="/admin/accounts">Account lookup</a></p>'), 400);
          }
          const row = await db.prepare("SELECT plan FROM checkouts WHERE account_id = ? AND id = ?").bind(target.id, checkout).first();
          const lifetime = row?.plan === "lifetime";
          const recheck = lifetime ? recheckLifetime : recheckSubscription;
          const checked = row?.plan && await recheck(target.id, checkout);
          await logAdminAction(db, lifetime ? "billing.recheck_lifetime" : "billing.recheck_subscription",
            session.id, target.id, checked ? "completed" : "no_match", checked ? { checkout } : {});
          notice = checked ? (lifetime ? "Lifetime payment checked against Stripe." : "Subscription checked against Stripe.")
            : "No matching completed Stripe checkout was found.";
        }
        const account = await readAccount(db, accountID, true, now);
        return html(accountsPage({ account, email: account?.email ?? "", notice: account ? notice : "Account not found." }, escapeHTML),
          account ? 200 : 404);
      }
      if (method === "POST" && path === "/admin/complimentary") {
        const fields = await parseRequestBody(request);
        const email = normalize(fields.email);
        const action = fields.action;
        if (email.length > 254 || !EMAIL.test(email) || (action !== "grant" && action !== "remove")) {
          return redirect("/admin?notice=invalid#complimentary");
        }
        await executeCommands({ db, actor: "admin", adminId: session.id, now: nowMillis() }, [
          { type: action === "grant" ? "complimentary.grant" : "complimentary.revoke", args: { email } },
        ]);
        return redirect("/admin?notice=" + action + "#complimentary");
      }
      if (path === "/admin/installations" && (method === "GET" || method === "POST")) {
        const fields = method === "POST" ? (await parseRequestBody(request)) ?? {} : {};
        return html(installationsPage(await readInstallations(db, fields), escapeHTML));
      }
      if (method === "GET" && path === INCIDENTS_PATH) {
        const page = rowPage(url.searchParams.get("cursor"), "i.", ["received_at", "id"]);
        const { results } = await db.prepare(`SELECT ${INCIDENT_COLUMNS} FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id
          WHERE 1 ${page.clause} ORDER BY ${page.order} LIMIT ?`).bind(...page.args, PAGE_SIZE + 1).all();
        return html(incidentsPage(page.result(results), escapeHTML));
      }
      const incident = incidentRoute(path);
      if (incident) {
        const detail = `${INCIDENTS_PATH}/${incident.id}`;
        const now = nowMillis();
        if (method === "POST" && incident.action === "resolve") {
          try {
            await executeCommands({ db, actor: "admin", adminId: session.id, now }, [
              { type: "incidents.resolve", args: { id: incident.id } },
            ]);
          } catch (error) {
            if (!(error instanceof Problem) || error.status !== 409) throw error;
          }
          return redirect(detail);
        }
        if (method === "GET" && incident.action === "log.txt") {
          const row = await db.prepare(`SELECT id, received_at, log_json FROM incidents WHERE id = ? AND log_json IS NOT NULL
            AND (log_expires_at IS NULL OR log_expires_at > ?)`).bind(incident.id, now).first();
          if (!row) return html(adminPage("Log unavailable", `<p><a href="${detail}">Open incident</a></p>`), 404);
          return reply(incidentText(row), 200, { "content-type": "text/plain; charset=utf-8",
            "content-disposition": `attachment; filename="OfficeResume-${row.id}.txt"` });
        }
        if (method === "GET" && !incident.action) {
          const row = await db.prepare(`SELECT ${INCIDENT_COLUMNS}, (i.log_json IS NOT NULL AND
            (i.log_expires_at IS NULL OR i.log_expires_at > ?)) AS log_available
            FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id WHERE i.id = ?`).bind(now, incident.id).first();
          if (row) return html(incidentPage(row, escapeHTML));
        }
      }
      if ((method === "GET" && (path === "/admin" || path === "/admin/")) ||
          (method === "POST" && path === "/admin/downloads")) {
        const fields = method === "POST" ? await parseRequestBody(request) : {};
        const data = await readDashboard(db, fields);
        return html(dashboard({ ...data, email: session.email, notice: url.searchParams.get("notice") }, escapeHTML));
      }
      return html(adminPage("Page unavailable", '<p><a href="/admin">Return to dashboard</a></p>'), 404);
    } catch (error) {
      logFailure("admin.request", error);
      return html(adminPage("Dashboard temporarily unavailable", '<p><a href="/admin">Try again</a></p>'), 503);
    }
  };
}
