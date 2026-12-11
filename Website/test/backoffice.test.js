import assert from "node:assert/strict";
import test from "node:test";
import { database } from "../test-support/d1.js";
import { serveBackoffice } from "../src/backoffice/api.js";
import { digest } from "../src/request-limits.js";
import { servePanel } from "../src/panel.js";

const origin = "https://officeresume.test";
const prefix = "/admin/v1";
const fixtureSession = "c".repeat(64);

async function fixture(t) {
  const { db, sql } = database(t);
  let now = Date.now();
  const env = { ENTITLEMENTS_DB: db, ADMIN_ORIGIN: origin };
  sql.prepare("INSERT INTO accounts (id,email,created_at,is_admin) VALUES ('owner','owner@example.test',1,1)").run();
  const hash = await digest(fixtureSession);
  sql.prepare("INSERT INTO sessions (token_hash,account_id,kind,created_at,expires_at) VALUES (?,'owner','admin',?,?)")
    .run(hash, now, now + 120_000);
  const call = (path, { method = "GET", body, key, cookie = fixtureSession, source = origin, authorization } = {}) =>
    serveBackoffice(new Request(origin + prefix + path, {
      method, headers: { Origin: source, ...(cookie && { Cookie: "__Host-office-resume-admin=" + cookie }),
        ...(authorization && { Authorization: authorization }), ...(key && { "Idempotency-Key": key }),
        ...(body && { "content-type": "application/json" }) },
      ...(body && { body: JSON.stringify(body) }),
    }), env, () => now);
  const command = (key, ...commands) => call("/commands", { method: "POST", key, body: { commands } });
  return { db, sql, env, call, command, advance: elapsed => { now += elapsed; } };
}

test("a failed expect guard rolls back earlier commands, outbox rows, audit and idempotency", async t => {
  const { sql, command } = await fixture(t);
  const head = sql.prepare("SELECT max(id) AS id FROM events").get().id;
  const response = await command("atomic",
    { type: "complimentary.grant", args: { email: "another@example.test" } },
    { type: "complimentary.grant", args: { email: "owner@example.test" }, expect: { complimentary_version: 9 } });
  assert.equal(response.status, 409);
  assert.match(response.headers.get("content-type"), /^application\/problem\+json/);
  assert.equal((await response.json()).current[0].record.complimentary_version, 0);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM accounts").get().n, 1);
  assert.equal(sql.prepare("SELECT max(id) AS id FROM events").get().id, head);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM admin_command_requests").get().n, 0);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM admin_audit_log").get().n, 0);
});

test("idempotent replay returns the original result and conflicting reuse returns 409", async t => {
  const { sql, command } = await fixture(t);
  const grant = { type: "complimentary.grant", args: { email: "reader@example.test" } };
  const first = await command("once", grant);
  assert.equal(first.status, 200);
  const original = await first.json();
  assert.ok(original.results[0].id);
  assert.deepEqual(await (await command("once", grant)).json(), original);
  assert.equal((await command("once", { ...grant, args: { email: "other@example.test" } })).status, 409);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM admin_audit_log WHERE actor = 'admin'").get().n, 1);
});

test("the panel API requires an admin cookie and rejects writes from other origins", async t => {
  const { sql, call, advance } = await fixture(t);
  const signedOut = await call("/accounts", { cookie: null });
  assert.equal(signedOut.status, 401);
  assert.equal(signedOut.headers.get("x-frame-options"), "DENY");
  assert.match(signedOut.headers.get("content-security-policy"), /frame-ancestors 'none'/);
  assert.deepEqual(await (await call("/session")).json(), { email: "owner@example.test", environment: "production" });
  assert.equal((await call("/accounts", { cookie: null, authorization: "Bearer fixture" })).status, 401);
  const response = await call("/commands", { method: "POST", source: "https://external.test", key: "foreign",
    body: { commands: [{ type: "complimentary.grant", args: { email: "blocked@example.test" } }] } });
  assert.equal(response.status, 403);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM accounts").get().n, 1);
  assert.equal((await call("/summary")).status, 200);
  assert.equal((await call("/changes")).status, 404);
  assert.equal((await call("/openapi.json")).status, 404);
  assert.equal((await call("/admin/accounts")).status, 404);
  advance(120_001);
  assert.equal((await call("/accounts")).status, 401);
});

test("the admin origin serves the sign-in page and guards the panel, assets and theme script", async t => {
  const { db, env } = await fixture(t);
  env.ASSETS = { fetch: async () => new Response("<div>Panel</div>", { headers: { "Content-Type": "text/html" } }) };
  const url = origin + "/admin/";
  const signedOut = await servePanel(new Request(url), env);
  assert.equal(signedOut.status, 303);
  assert.equal(signedOut.headers.get("location"), "/admin/sign-in");
  const loginPath = origin + "/admin/sign-in";
  const login = await servePanel(new Request(loginPath), env);
  assert.equal(login.status, 200);
  assert.match(await login.text(), /Oswald[\s\S]*href="\/admin\/google">Sign in with Google/);
  assert.equal(login.headers.get("x-frame-options"), "DENY");
  const headers = { Cookie: "__Host-office-resume-admin=" + fixtureSession };
  const signedInLogin = await servePanel(new Request(loginPath, { headers }), env);
  assert.equal(signedInLogin.status, 303);
  assert.equal(signedInLogin.headers.get("location"), "/admin/");
  const signedIn = await servePanel(new Request(url, { headers }), env);
  const themePath = origin + "/admin/theme.js";
  assert.equal((await servePanel(new Request(themePath), env)).status, 303);
  assert.equal((await servePanel(new Request(themePath, { headers }), env)).headers.get("cache-control"), "private, no-store");
  const assetPath = origin + "/admin/assets/index-CxMKQ02d.js";
  assert.equal((await servePanel(new Request(assetPath), env)).status, 303);
  assert.equal((await servePanel(new Request(assetPath, { headers }), env)).headers.get("cache-control"), "private, max-age=31536000, immutable");
  assert.equal(signedIn.status, 200);
  assert.equal(signedIn.headers.get("cache-control"), "private, no-store");
  assert.match(signedIn.headers.get("content-security-policy"), /frame-ancestors 'none'/);
  const stagingEnv = { ENTITLEMENTS_DB: db, SITE_ORIGIN: "https://staging.previews.officeresume.com", ASSETS: env.ASSETS };
  assert.equal((await servePanel(new Request("https://staging.previews.officeresume.com/admin/"), stagingEnv)).status, 404);
  assert.equal((await serveBackoffice(new Request("https://staging.previews.officeresume.com/admin/v1/summary"), stagingEnv)).status, 404);
  const configuredStage = { ...stagingEnv, ADMIN_ORIGIN: stagingEnv.SITE_ORIGIN, STAGING_OWNER_ONLY: "true" };
  assert.equal((await servePanel(new Request(stagingEnv.SITE_ORIGIN + "/admin/sign-in"), configuredStage)).status, 200);
  const stageSession = await serveBackoffice(new Request(stagingEnv.SITE_ORIGIN + "/admin/v1/session", { headers }), configuredStage);
  assert.deepEqual(await stageSession.json(), { email: "owner@example.test", environment: "staging" });
  assert.equal((await servePanel(new Request(origin + "/admin/", { headers }), configuredStage)).status, 404);
  assert.equal((await servePanel(new Request("https://office-resume.ilya-baimetov.workers.dev/admin/"), { ENTITLEMENTS_DB: db, ASSETS: env.ASSETS })).status, 404);
  assert.equal((await serveBackoffice(new Request("https://office-resume.ilya-baimetov.workers.dev/admin/v1/summary"), { ENTITLEMENTS_DB: db })).status, 404);
});
