import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { createApp, InMemoryEntitlementStore } from "../src/billing.js";
import { downloadSource, serveDownload } from "../src/downloads.js";
import { expireIncidentLogs, LOG_RETENTION_AFTER_RESOLUTION } from "../src/incidents.js";

function database(t) {
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  for (const name of ["0001_downloads.sql", "0002_admin_and_complimentary_access.sql", "0003_installations.sql",
    "0004_download_sources.sql", "0007_incidents.sql", "0008_complimentary_expiry.sql", "0009_launch_checkouts.sql"]) {
    sql.exec(readFileSync(new URL(`../migrations/${name}`, import.meta.url), "utf8"));
  }
  const prepare = (query, args = []) => ({
    bind: (...values) => prepare(query, values),
    first: async () => sql.prepare(query).get(...args) ?? null,
    all: async () => ({ results: sql.prepare(query).all(...args) }),
    run: async () => sql.prepare(query).run(...args),
  });
  const db = { prepare, batch: statements => Promise.all(statements.map(statement => statement.all())) };
  return { db, sql };
}

test("a timed Notion grant ends at its recorded expiry and falls back to normal access", async t => {
  const { db, sql } = database(t);
  const email = "invitee@example.test";
  let time = Date.UTC(2026, 11, 7);
  const now = () => time;
  const expires = time + 365 * 86_400_000;
  const store = new InMemoryEntitlementStore(now);
  store.d1 = db;
  const app = createApp(store, { now, freePassEmails: email });
  await store.ensureTrialStart(email);
  sql.prepare("INSERT INTO complimentary_access (email, enabled, changed_at, expires_at) VALUES (?, 1, ?, ?)")
    .run(email, time, expires);
  const lookup = async () => {
    const token = await store.createSession(email);
    const headers = { authorization: `Bearer ${token}` };
    return (await app(new Request("https://example.test/entitlements/current", { headers }))).json();
  };
  assert.equal((await lookup()).validUntil, new Date(expires).toISOString());
  time = expires - 1;
  assert.equal((await lookup()).freePass, true);
  time = expires;
  assert.equal((await lookup()).isActive, false);
  await store.upsertSubscription(email, { status: "active", plan: "yearly", validUntil: new Date(expires + 86_400_000).toISOString() });
  assert.equal((await lookup()).isActive, true);
  assert.equal((await lookup()).freePass, undefined);
});

test("diagnostic submission links only the verified account, retries safely, and exports a private text log", async t => {
  const { db, sql } = database(t);
  sql.exec("CREATE TABLE login_limits (key TEXT PRIMARY KEY, bucket INTEGER NOT NULL, requests INTEGER NOT NULL)");
  const origin = "https://officeresume.com";
  const email = "buyer@example.test";
  const admin = "admin@example.test";
  const now = () => time;
  let time = Date.UTC(2026, 11, 7, 4, 34);
  const store = new InMemoryEntitlementStore(now);
  store.d1 = db;
  const app = createApp(store, { now });
  const token = await store.createSession(email);
  const adminToken = "b".repeat(64);
  const tokenHash = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(adminToken))).toString("hex");
  sql.prepare("INSERT INTO admin_accounts (email) VALUES (?)").run(admin);
  sql.prepare("INSERT INTO admin_sessions (token_hash, email, expires_at) VALUES (?, ?, ?)").run(tokenHash, admin, time + 2 * LOG_RETENTION_AFTER_RESOLUTION);
  const cookie = `__Host-office-resume-admin=${adminToken}`;
  const id = crypto.randomUUID();
  const report = { format: 2, appVersion: "0.5.0", appBuild: "42", macOS: "15.3.0", officeVersions: { Word: "16.101" },
    events: [{ timestamp: new Date(time).toISOString(), operation: "resumeOffice", stage: "restore", outcome: "failed",
      app: "Word", errorKind: "cocoa", errorCode: 1, elapsedMilliseconds: 125 },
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
  assert.equal(sql.prepare("SELECT account_email FROM incidents WHERE id = ?").get(id).account_email, email);
  assert.equal((await submit({ incidentID: id, report })).status, 409);
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report }, "invalid-token")).status, 401);
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report: { ...report, file: "/Users/example/private.docx" } })).status, 400);
  assert.equal((await submit({ incidentID: crypto.randomUUID(), report: { ...report, appVersion: "x".repeat(65536) } })).status, 400);
  const signedOutID = crypto.randomUUID();
  assert.equal((await submit({ incidentID: signedOutID, report })).status, 201);
  assert.equal(sql.prepare("SELECT account_email FROM incidents WHERE id = ?").get(signedOutID).account_email, null);

  const detail = `${origin}/admin/incidents/${id}`;
  const download = () => app(new Request(detail + "/log.txt", { headers: { cookie } }));
  const unauthorized = await app(new Request(detail + "/log.txt"));
  assert.equal(unauthorized.status, 401);
  assert.match(await unauthorized.text(), /\/admin\/google\?return=%2Fadmin%2Fincidents%2F/);
  const file = await download();
  assert.equal(file.status, 200);
  assert.match(file.headers.get("content-disposition"), /attachment; filename="OfficeResume-.+\.txt"/);
  assert.equal(file.headers.get("cache-control"), "private, no-store");
  const text = await file.text();
  assert.ok(text.includes(`Incident ${id}`));
  assert.match(text, /restore · failed · Word · cocoa · code=1 · 125ms/);
  assert.match(text, /update · relaunch · succeeded · build 39 → 42/);
  assert.ok(!text.includes(email));

  const resolve = headers => app(new Request(detail + "/resolve", { method: "POST", headers }));
  assert.equal((await resolve({ cookie })).status, 403);
  assert.equal((await resolve({ cookie, Origin: origin })).status, 303);
  assert.equal((await download()).status, 200);
  time += LOG_RETENTION_AFTER_RESOLUTION;
  assert.equal((await download()).status, 404);
  await expireIncidentLogs(db, time);
  assert.equal(sql.prepare("SELECT log_json FROM incidents WHERE id = ?").get(id).log_json, null);
  assert.ok(sql.prepare("SELECT log_json FROM incidents WHERE id = ?").get(signedOutID).log_json);
});

test("Google callback uses Worker-compatible fetch and rejects redirects before creating a session", async t => {
  const { db, sql } = database(t);
  const email = "admin@example.test";
  sql.prepare("INSERT INTO admin_accounts (email) VALUES (?)").run(email);
  const origin = "https://officeresume.com";
  const tokenURL = "https://oauth2.googleapis.com/token";
  const profileURL = "https://openidconnect.googleapis.com/v1/userinfo";
  let redirectFrom;
  const requests = [];
  const app = createApp({ d1: db }, {
    env: { ADMIN_GOOGLE_CLIENT_ID: "fixture-id", ADMIN_GOOGLE_CLIENT_SECRET: "fixture-secret" },
    fetchImpl: async (url, init) => {
      requests.push([url, init.redirect]);
      if (url === redirectFrom) return Response.redirect("https://unexpected.example.test");
      if (url === tokenURL) return Response.json({ access_token: "fixture-token" });
      assert.equal(url, profileURL);
      return Response.json({ email, email_verified: true });
    },
  });

  async function signIn() {
    requests.length = 0;
    const start = await app(new Request(origin + "/admin/google"));
    const state = new URL(start.headers.get("location")).searchParams.get("state");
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
  assert.equal(sql.prepare("SELECT count(*) AS count FROM admin_sessions").get().count, 0);

  redirectFrom = undefined;
  const signedIn = await signIn();
  assert.equal(signedIn.status, 303);
  const session = signedIn.headers.getSetCookie().find(value => value.startsWith("__Host-office-resume-admin="));
  const dashboard = await app(new Request(origin + "/admin", { headers: { cookie: session.split(";")[0] } }));
  assert.equal(dashboard.status, 200);
  assert.match(await dashboard.text(), /<h2>Complimentary access<\/h2>/);
  const versions = await app(new Request(origin + "/admin/installations", { headers: { cookie: session.split(";")[0] } }));
  assert.equal(versions.status, 200);
  assert.match(await versions.text(), /No matching installs/);
});

test("version installs keep the verified account and trial, and deduplicate retries", async t => {
  const { db, sql } = database(t);
  const email = "buyer@example.test";
  const store = new InMemoryEntitlementStore();
  store.d1 = db;
  const start = await store.ensureTrialStart(email);
  const token = await store.createSession(email);
  const other = await store.createSession("other@example.test");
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
  assert.deepEqual(sql.prepare("SELECT build, email FROM app_installations ORDER BY build").all().map(row => [row.build, row.email]),
    [[31, email], [32, email]]);
  const download = sql.prepare("SELECT email, installed_at, activated_at FROM downloads").get();
  assert.equal(download.email, email);
  assert.ok(download.installed_at >= start);
  assert.equal(download.activated_at, null);
  const update = sql.prepare("SELECT email, installed_at, activated_at FROM downloads WHERE id = ?").get(updateID);
  assert.equal(update.email, email);
  assert.ok(update.installed_at >= start);
  assert.equal(update.activated_at, null);
  assert.equal(await store.ensureTrialStart(email), start);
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
