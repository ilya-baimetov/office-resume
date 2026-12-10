import assert from "node:assert/strict";
import test from "node:test";
import { database } from "../test-support/d1.js";
import { serveBackoffice } from "../src/backoffice/api.js";
import { lastEvent, purgeEvents, ring } from "../src/backoffice/feed.js";
import { digest } from "../src/request-limits.js";
import { servePanel } from "../src/panel.js";

const origin = "https://officeresume.test";
const prefix = "/admin/v1";
const fixtureSession = "c".repeat(64);

async function fixture(t) {
  const { db, sql } = database(t);
  let now = Date.now();
  const env = { ENTITLEMENTS_DB: db, SITE_ORIGIN: origin };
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

test("feed paginates a snapshot then delivers a composite-id delete and rejects a purged cursor", async t => {
  const { db, sql, call } = await fixture(t);
  const write = sql.prepare("INSERT INTO installations VALUES (?, ?, NULL, 1)");
  write.run("first", 7);
  write.run("second", 9);
  const page = await (await call("/changes?tables=installations&limit=1")).json();
  assert.equal(page.changes[0].id, "first/7");
  const second = await (await call("/changes?tables=installations&limit=1&since=" + encodeURIComponent(page.next))).json();
  assert.equal(second.changes[0].id, "second/9");
  sql.prepare("DELETE FROM installations WHERE installation_id='first'").run();
  let cursor = second.next;
  let changes = [];
  for (let i = 0; i < 4; i++) {
    const result = await (await call("/changes?tables=installations&limit=1&since=" + encodeURIComponent(cursor))).json();
    changes.push(...result.changes);
    cursor = result.next;
    if (!result.more) break;
  }
  assert.deepEqual(changes, [{ table: "installations", id: "first/7", op: "delete", record: null }]);
  await purgeEvents(db, Date.now() + 31 * 86400_000);
  assert.equal((await call("/changes?tables=installations&since=" + encodeURIComponent(second.next))).status, 410);
});

test("the panel API requires an admin cookie and rejects writes from other origins", async t => {
  const { sql, call, advance } = await fixture(t);
  assert.equal((await call("/accounts", { cookie: null })).status, 401);
  assert.equal((await call("/accounts", { cookie: null, authorization: "Bearer fixture" })).status, 401);
  const response = await call("/commands", { method: "POST", source: "https://external.test", key: "foreign",
    body: { commands: [{ type: "complimentary.grant", args: { email: "blocked@example.test" } }] } });
  assert.equal(response.status, 403);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM accounts").get().n, 1);
  assert.equal((await call("/summary")).status, 200);
  assert.equal((await call("/admin/accounts")).status, 404);
  advance(120_001);
  assert.equal((await call("/accounts")).status, 401);
});

test("the panel serves its assets only after admin authentication and stays disabled on staging or workers.dev", async t => {
  const { env } = await fixture(t);
  env.ASSETS = { fetch: async () => new Response("<div>Panel</div>", { headers: { "Content-Type": "text/html" } }) };
  const url = origin + "/admin/";
  const signedOut = await servePanel(new Request(url), env);
  assert.equal(signedOut.status, 303);
  assert.equal(signedOut.headers.get("location"), "/admin/sign-in");
  const signedIn = await servePanel(new Request(url, { headers: { Cookie: "__Host-office-resume-admin=" + fixtureSession } }), env);
  assert.equal(signedIn.status, 200);
  assert.equal(signedIn.headers.get("cache-control"), "private, no-store");
  assert.match(signedIn.headers.get("content-security-policy"), /frame-ancestors 'none'/);
  assert.equal((await servePanel(new Request("https://office-resume.ilya-baimetov.workers.dev/admin/"), env)).status, 404);
  assert.equal((await servePanel(new Request(url), { ...env, ADMIN_DISABLED: "true" })).status, 404);
  assert.equal((await serveBackoffice(new Request("https://office-resume.ilya-baimetov.workers.dev/admin/v1/summary"), env)).status, 404);
  assert.equal((await serveBackoffice(new Request(origin + "/admin/v1/summary"), { ...env, ADMIN_DISABLED: "true" })).status, 404);
});

test("doorbell uses only committed outbox events and coalesces download-only traffic", async t => {
  const { db } = await fixture(t);
  const env = { ENTITLEMENTS_DB: db, BACKOFFICE_WEBHOOK_URL: "https://reporting.example.test/hook", BACKOFFICE_WEBHOOK_TOKEN: "fixture" };
  const deliveries = [];
  const fetchImpl = async (url, options) => {
    deliveries.push({ url: url.href, options, event: JSON.parse(options.body) });
    return new Response(null, { status: 202 });
  };
  const now = Date.now();
  let before = await lastEvent(db);
  await assert.rejects(db.batch([
    db.prepare("INSERT INTO downloads(id, downloaded_at) VALUES ('rolled-back', 1)"),
    db.prepare("INSERT INTO installations VALUES ('bad', 1, 'unknown', 1)"),
  ]));
  await ring(env, before, { fetchImpl, now });
  assert.equal(deliveries.length, 0);
  for (const id of ["download-1", "download-2"]) {
    before = await lastEvent(db);
    await db.prepare("INSERT INTO downloads(id, downloaded_at) VALUES (?, 1)").bind(id).run();
    await ring(env, before, { fetchImpl, now });
  }
  assert.equal(deliveries.length, 1);
  assert.deepEqual(deliveries[0].event.tables, ["downloads"]);
  assert.equal(deliveries[0].event.type, "records.changed");
  assert.equal(deliveries[0].options.redirect, "manual");
  assert.equal(deliveries[0].options.headers.Authorization, "Bearer fixture");
});
