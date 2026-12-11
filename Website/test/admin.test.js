import assert from "node:assert/strict";
import { applyMigrations, database, verifiedSession } from "../test-support/d1.js";
import test from "node:test";
import { createApp, D1EntitlementStore } from "../src/billing.js";
import { serveBackoffice } from "../src/backoffice/api.js";
import { downloadSource, serveDownload } from "../src/downloads.js";
import { expireIncidentLogs, LOG_MAX_AGE, LOG_RETENTION_AFTER_RESOLUTION } from "../src/incidents.js";

test("a complimentary grant remains active until reset", async t => {
  const { db, sql } = database(t);
  const email = "invitee@example.test";
  let time = Date.UTC(2026, 11, 7);
  const now = () => time;
  const store = new D1EntitlementStore({ d1: db, now });
  const app = createApp(store, { now });
  const lookup = async () => {
    const token = await verifiedSession(store, email);
    const headers = { authorization: `Bearer ${token}` };
    return (await app(new Request("https://example.test/entitlements/current", { headers }))).json();
  };
  await verifiedSession(store, email);
  sql.prepare("UPDATE accounts SET complimentary_enabled = 1 WHERE email = ?").run(email);
  assert.equal((await lookup()).freePass, true);
  time += 400 * 86_400_000;
  assert.equal((await lookup()).freePass, true);
  sql.prepare("UPDATE accounts SET complimentary_enabled = 0 WHERE email = ?").run(email);
  assert.equal((await lookup()).isActive, false);
});

test("diagnostic submission links only the verified account, retries safely, and exports a private text log", async t => {
  const { db, sql } = database(t);
  const origin = "https://officeresume.com";
  const email = "buyer@example.test";
  const admin = "admin@example.test";
  const now = () => time;
  let time = Date.UTC(2026, 11, 7, 4, 34);
  const store = new D1EntitlementStore({ d1: db, now });
  const app = createApp(store, { now });
  const token = await verifiedSession(store, email);
  const adminToken = "b".repeat(64);
  const tokenHash = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(adminToken))).toString("hex");
  const owner = sql.prepare("INSERT INTO accounts (email, created_at, is_admin) VALUES (?, ?, 1) RETURNING id").get(admin, time);
  sql.prepare("INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at) VALUES (?, ?, 'admin', ?, ?)")
    .run(tokenHash, owner.id, time, time + 2 * LOG_RETENTION_AFTER_RESOLUTION);
  const cookie = `__Host-office-resume-admin=${adminToken}`;
  const id = crypto.randomUUID();
  const report = { format: 2, appVersion: "0.5.0", appBuild: "42", macOS: "15.3.0", officeVersions: { Word: "16.101" },
    events: [{ timestamp: new Date(time).toISOString(), operation: "resumeOffice", stage: "restore", outcome: "failed",
      app: "Word", errorKind: "cocoa", errorCode: 1, elapsedMilliseconds: 125,
      recovery: { dispatch: 35, confirmation: 70, layout: 12, retries: 1,
        windows: { opened: 2, unopened: 0, recreated: 1, missing: 1, placed: 2, unplaced: 1 } } },
    { timestamp: new Date(time).toISOString(), operation: "update", stage: "relaunch", outcome: "succeeded",
      updateBuilds: { previous: 39, target: 42 } }] };
  const submit = (payload, authorization, ip = "192.0.2.1") => app(new Request(origin + "/support/incidents", {
    method: "POST", headers: { "Content-Type": "application/json", "CF-Connecting-IP": ip,
      ...(authorization && { Authorization: `Bearer ${authorization}` }) }, body: JSON.stringify(payload),
  }));
  const first = await submit({ incidentID: id, report }, token);
  assert.equal(first.status, 201);
  assert.deepEqual(await first.json(), { incidentID: id });
  assert.equal((await submit({ incidentID: id, report }, token)).status, 201);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM incidents").get().count, 1);
  assert.equal(sql.prepare("SELECT a.email AS account_email FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id WHERE i.id = ?").get(id).account_email, email);
  assert.equal((await submit({ incidentID: id, report })).status, 409);
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report }, "invalid-token")).status, 401);
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report: { ...report, file: "/Users/example/private.docx" } })).status, 400);
  for (const recovery of [{ dispatch: 35, confirmation: 70, layout: 12, retries: -1 },
    { dispatch: 35, confirmation: 70, layout: 12, retries: 1, file: "Private document" },
    { ...report.events[0].recovery, windows: { ...report.events[0].recovery.windows, file: "Private document" } }]) {
    const altered = { ...report, events: [{ ...report.events[0], recovery }] };
    assert.equal((await submit({ incidentID: crypto.randomUUID(), report: altered }, token, "192.0.2.2")).status, 400);
  }
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report: { ...report, appVersion: "x".repeat(65536) } })).status, 400);
  const signedOutID = crypto.randomUUID();
  assert.equal((await submit({ incidentID: signedOutID, report })).status, 201);
  assert.equal(sql.prepare("SELECT a.email AS account_email FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id WHERE i.id = ?").get(signedOutID).account_email, null);

  const detail = `${origin}/admin/v1/incidents/${id}`;
  const backoffice = request => serveBackoffice(request, { ENTITLEMENTS_DB: db }, now);
  const download = () => backoffice(new Request(detail + "/log.txt", { headers: { cookie } }));
  const unauthorized = await backoffice(new Request(detail + "/log.txt"));
  assert.equal(unauthorized.status, 401);
  const file = await download();
  assert.equal(file.status, 200);
  assert.match(file.headers.get("content-disposition"), /attachment; filename="OfficeResume-.+\.txt"/);
  assert.equal(file.headers.get("cache-control"), "private, no-store");
  const text = await file.text();
  assert.ok(text.includes(`Incident ${id}`));
  assert.match(text, /restore · failed · Word · cocoa · code=1 · 125ms/);
  assert.match(text, /dispatch 35ms, confirmation 70ms, layout 12ms, retries 1/);
  assert.match(text, /files opened 2, unopened 0 · windows recreated 1, missing 1, placed 2, unplaced 1/);
  assert.match(text, /update · relaunch · succeeded · build 39 → 42/);
  assert.ok(!text.includes(email));

  const resolve = headers => backoffice(new Request(origin + "/admin/v1/commands", {
    method: "POST", headers: { "Content-Type": "application/json", "Idempotency-Key": "resolve-test", ...headers },
    body: JSON.stringify({ commands: [{ type: "incidents.resolve", args: { id } }] }),
  }));
  assert.equal((await resolve({ cookie })).status, 403);
  assert.equal((await resolve({ cookie, Origin: origin })).status, 200);
  assert.equal((await download()).status, 200);
  time += LOG_RETENTION_AFTER_RESOLUTION;
  assert.equal((await download()).status, 404);
  const expiredDetail = await backoffice(new Request(detail + "/details", { headers: { cookie } }));
  assert.equal(expiredDetail.status, 200);
  assert.equal((await expiredDetail.json()).log_available, 0);
  await expireIncidentLogs(db, time);
  assert.equal(sql.prepare("SELECT log_json FROM incidents WHERE id = ?").get(id).log_json, null);
  assert.ok(sql.prepare("SELECT log_json FROM incidents WHERE id = ?").get(signedOutID).log_json);
  time += LOG_MAX_AGE - LOG_RETENTION_AFTER_RESOLUTION;
  await expireIncidentLogs(db, time);
  const expiredOpen = sql.prepare("SELECT resolved_at, log_json FROM incidents WHERE id = ?").get(signedOutID);
  assert.equal(expiredOpen.resolved_at, null);
  assert.equal(expiredOpen.log_json, null);
});

test("the incident migration caps existing payloads without extending an earlier deadline", async t => {
  const { db, sql } = database(t, { baselineOnly: true });
  const uploaded = Date.UTC(2026, 10, 1);
  const insert = sql.prepare(`INSERT INTO incidents (id, received_at, app_version, log_json, log_expires_at)
    VALUES (?, ?, '0.5.0', '{}', ?)`);
  insert.run("open", uploaded, null);
  insert.run("early", uploaded, uploaded + LOG_RETENTION_AFTER_RESOLUTION);
  insert.run("late", uploaded, uploaded + LOG_MAX_AGE + LOG_RETENTION_AFTER_RESOLUTION);
  applyMigrations(sql, "0002");
  const deadline = id => sql.prepare("SELECT log_expires_at FROM incidents WHERE id = ?").get(id).log_expires_at;
  assert.equal(deadline("open"), uploaded + LOG_MAX_AGE);
  assert.equal(deadline("early"), uploaded + LOG_RETENTION_AFTER_RESOLUTION);
  assert.equal(deadline("late"), uploaded + LOG_MAX_AGE);
  await expireIncidentLogs(db, uploaded + LOG_MAX_AGE);
  assert.equal(sql.prepare("SELECT COUNT(*) AS count FROM incidents WHERE log_json IS NULL").get().count, 3);
});

test("Google callback uses Worker-compatible fetch and rejects redirects before creating a session", async t => {
  const { db, sql } = database(t);
  const email = "admin@example.test";
  sql.prepare("INSERT INTO accounts (email, created_at, is_admin) VALUES (?, ?, 1)").run(email, Date.now());
  const origin = "https://officeresume.com";
  const tokenURL = "https://oauth2.googleapis.com/token";
  const profileURL = "https://openidconnect.googleapis.com/v1/userinfo";
  let redirectFrom;
  let verifiedProfile = { email, email_verified: true };
  const requests = [];
  const app = createApp({ d1: db }, {
    env: { ADMIN_GOOGLE_CLIENT_ID: "fixture-id", ADMIN_GOOGLE_CLIENT_SECRET: "fixture-secret" },
    fetchImpl: async (url, init) => {
      requests.push([url, init.redirect]);
      if (url === redirectFrom) return Response.redirect("https://unexpected.example.test");
      if (url === tokenURL) return Response.json({ access_token: "fixture-token" });
      assert.equal(url, profileURL);
      return Response.json(verifiedProfile);
    },
  });

  async function signIn({ invalidState = false } = {}) {
    requests.length = 0;
    const start = await app(new Request(origin + "/admin/google"));
    const authorization = new URL(start.headers.get("location"));
    assert.equal(authorization.searchParams.get("redirect_uri"), origin + "/admin/google/callback");
    assert.equal(authorization.searchParams.get("code_challenge_method"), "S256");
    const state = invalidState ? "f".repeat(64) : authorization.searchParams.get("state");
    const cookie = start.headers.get("set-cookie").split(";")[0];
    const params = new URLSearchParams({ state, code: "fixture-code" });
    return app(new Request(`${origin}/admin/google/callback?${params}`, { headers: { cookie } }));
  }

  redirectFrom = tokenURL;
  assert.equal((await signIn()).status, 401);
  assert.deepEqual(requests, [[tokenURL, "manual"]]);
  redirectFrom = profileURL;
  assert.equal((await signIn()).status, 401);
  assert.deepEqual(requests, [[tokenURL, "manual"], [profileURL, "manual"]]);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM sessions").get().count, 0);

  redirectFrom = undefined;
  assert.equal((await signIn({ invalidState: true })).status, 400);
  assert.equal(requests.length, 0);
  verifiedProfile = { email, email_verified: false };
  assert.equal((await signIn()).status, 401);
  verifiedProfile = { email: "other@example.test", email_verified: true };
  assert.equal((await signIn()).status, 403);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM sessions").get().n, 0);
  verifiedProfile = { email, email_verified: true };
  const signedIn = await signIn();
  assert.equal(signedIn.status, 303);
  const session = signedIn.headers.getSetCookie().find(value => value.startsWith("__Host-office-resume-admin="));
  assert.equal(signedIn.headers.get("location"), "/admin/");
  assert.match(session, /Max-Age=28800; Path=\/; Secure; HttpOnly; SameSite=Lax/);
  const audit = sql.prepare("SELECT outcome, details_json FROM admin_audit_log WHERE operation = 'admin.sign_in' ORDER BY id").all();
  assert.deepEqual(audit.slice(-3).map(row => row.outcome), ["unverified_identity", "not_allowlisted", "applied"]);
  assert.equal(JSON.parse(audit.at(-1).details_json).email, email);
  assert.doesNotMatch(JSON.stringify(audit), /fixture-(code|secret|token)/);
  const cookie = session.split(";")[0];
  assert.equal((await app(new Request(origin + "/admin/installations", { headers: { cookie } }))).status, 404);
  assert.equal((await app(new Request("https://office-resume.ilya-baimetov.workers.dev/admin/google"))).status, 404);
  const preview = "https://stripe-e2e-test.previews.officeresume.com";
  const testApp = createApp({ d1: db }, {
    env: { ADMIN_ORIGIN: preview, STRIPE_TEST_MODE_ONLY: "true", ADMIN_GOOGLE_CLIENT_ID: "fixture-id", ADMIN_GOOGLE_CLIENT_SECRET: "fixture-secret" },
  });
  assert.equal((await testApp(new Request(preview + "/admin/google"))).status, 404);
  const signOut = headers => app(new Request(origin + "/admin/sign-out", { method: "POST", headers: { cookie, ...headers } }));
  assert.equal((await signOut({ Origin: "https://other.example.test" })).status, 403);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM sessions").get().count, 1);
  const signedOut = await signOut({ Origin: origin });
  assert.equal(signedOut.status, 303);
  assert.equal(signedOut.headers.get("location"), "/admin/sign-in");
  assert.match(signedOut.headers.get("set-cookie"), /Max-Age=0/);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM sessions").get().count, 0);
});

test("version installs keep the verified account and trial, and deduplicate retries", async t => {
  const { db, sql } = database(t);
  const email = "buyer@example.test";
  const store = new D1EntitlementStore({ d1: db });
  const token = await verifiedSession(store, email);
  const start = sql.prepare("SELECT trial_started_at FROM accounts WHERE email = ?").get(email).trial_started_at;
  const other = await verifiedSession(store, "other@example.test");
  const app = createApp(store);
  const installationID = crypto.randomUUID();
  const downloadID = crypto.randomUUID();
  const updateID = crypto.randomUUID();
  sql.prepare("INSERT INTO downloads (id, downloaded_at) VALUES (?, ?)").run(downloadID, start);
  sql.prepare("INSERT INTO downloads (id, downloaded_at, source) VALUES (?, ?, 'in_app')").run(updateID, start);
  const record = (authorization, builds) => app(new Request("https://officeresume.com/installations/record", {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${authorization}` },
    body: JSON.stringify({ installationID, builds, downloadID, downloadIDs: [updateID], email: "unverified@example.test" }),
  }));

  assert.equal((await record("invalid", [31])).status, 401);
  assert.equal((await record(token, [31.5])).status, 400);
  assert.equal((await record(token, [31, 31])).status, 204);
  assert.equal((await record(token, [31, 32])).status, 204);
  assert.equal((await record(other, [31, 32])).status, 204);
  assert.deepEqual(sql.prepare("SELECT i.build, a.email FROM installations i JOIN accounts a ON a.id = i.account_id ORDER BY i.build").all().map(row => [row.build, row.email]),
    [[31, email], [32, email]]);
  const download = sql.prepare("SELECT a.email, d.installed_at, d.activated_at FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id").get();
  assert.equal(download.email, email);
  assert.ok(download.installed_at >= start);
  assert.equal(download.activated_at, null);
  const update = sql.prepare("SELECT a.email, d.installed_at, d.activated_at FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id WHERE d.id = ?").get(updateID);
  assert.equal(update.email, email);
  assert.ok(update.installed_at >= start);
  assert.equal(update.activated_at, null);
  assert.equal(sql.prepare("SELECT trial_started_at FROM accounts WHERE email = ?").get(email).trial_started_at, start);
  assert.equal((await store.sessionByToken(token)).email, email);
});

test("DMGs and update archives share download counting and deduplicate retries", async t => {
  const { db, sql } = database(t);
  const dmgs = "/downloads/Office-Resume.dmg";
  const updates = "/updates/OfficeResume-0.4.4-33.zip";
  const env = {
    ENTITLEMENTS_DB: db,
    ASSETS: { fetch: async request => {
      assert.equal(new URL(request.url).search, "");
      return new Response("signed bytes");
    } },
  };
  const serve = url => serveDownload(new Request(url), env, downloadSource(new URL(url).pathname));
  for (const path of [dmgs, dmgs, updates]) {
    const redirect = await serve(`https://officeresume.com${path}`);
    assert.equal(redirect.status, 302);
    const location = redirect.headers.get("location");
    const first = await serve(location);
    assert.equal(await first.text(), "signed bytes");
    assert.equal(first.headers.get("cache-control"), "private, no-store");
    await serve(location);
  }
  assert.equal(downloadSource("/updates/appcast.xml"), null);
  const counts = sql.prepare("SELECT source, count(*) AS count FROM downloads GROUP BY source").all();
  assert.deepEqual(counts.map(row => [row.source, row.count]), [["in_app", 1], ["website", 2]]);
});
