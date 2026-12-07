import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { createApp, InMemoryEntitlementStore } from "../src/billing.js";
import { downloadSource, serveDownload } from "../src/downloads.js";

function database(t) {
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  for (const name of ["0001_downloads.sql", "0002_admin_and_complimentary_access.sql", "0003_installations.sql",
    "0004_download_sources.sql"]) {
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
