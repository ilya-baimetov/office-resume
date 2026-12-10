import assert from "node:assert/strict";
import { database } from "../test-support/d1.js";
import test from "node:test";
import { weeklyLaunchFunnel } from "../src/notion.js";
import { serveReporting } from "../src/reporting.js";

test("reporting reads require the service token and mirror leases serialize pulls", async t => {
  const { db, sql } = database(t);
  const env = { ENTITLEMENTS_DB: db, REPORTING_READ_TOKEN: "read-secret" };
  const url = "https://officeresume.test/api/reporting/snapshot";
  const headers = { Authorization: "Bearer read-secret" };
  const request = (method, extra = {}) => serveReporting(new Request(url, { method, headers: { ...headers, ...extra } }), env);
  assert.equal((await serveReporting(new Request(url), env)).status, 401);
  const snapshot = await request("GET");
  assert.equal(snapshot.headers.get("Cache-Control"), "private, no-store");
  assert.deepEqual((await snapshot.json()).users, []);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM limits").get().n, 0);
  const first = await request("POST");
  assert.equal(first.status, 200);
  const lease = first.headers.get("Reporting-Lease");
  assert.ok(lease);
  assert.equal((await request("POST")).status, 409);
  assert.equal((await request("DELETE", { "Reporting-Lease": String(Number(lease) - 1) })).status, 204);
  assert.equal((await request("POST")).status, 409);
  assert.equal((await request("DELETE", { "Reporting-Lease": lease })).status, 204);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM limits").get().n, 0);
});

test("the weekly funnel attributes trial and payment once to the original website download", async t => {
  const { db, sql } = database(t);
  const day = 86_400_000;
  const week = Date.UTC(2026, 11, 7);
  const previous = week - 7 * day;
  const trial = week + day;
  const now = trial + day;
  const account = sql.prepare(`INSERT INTO accounts (email, created_at, email_verified_at, trial_started_at, trial_ends_at)
    VALUES (?, ?, ?, ?, ?) RETURNING id`);
  const { id: customer } = account.get("trial@example.test", trial, trial, trial, trial + 15 * day);
  const { id: existing } = account.get("older@example.test", previous, previous, previous, previous + 15 * day);
  const download = sql.prepare(`INSERT INTO downloads (id, source, downloaded_at, installed_at, activated_at, account_id)
    VALUES (?, ?, ?, ?, ?, ?)`);
  download.run("original", "website", week - 1, trial, trial, customer);
  download.run("second", "website", week, trial, trial, customer);
  download.run("updater", "in_app", week, trial, trial, customer);
  download.run("uninstalled", "website", week, null, null, null);
  download.run("late", "website", week, now + day, null, null);
  download.run("existing-account", "website", week, trial, trial, existing);
  const checkout = sql.prepare(`INSERT INTO checkouts (account_id, created_at, state, plan, stripe_price_id, currency,
    subtotal_cents, total_cents, handoff_expires_at, reservation_expires_at, stripe_session_id, paid_at)
    VALUES (?, ?, 'paid', 'yearly', 'fixture', 'usd', 1999, 1999, ?, ?, ?, ?)`);
  for (const session of ["cs_first", "cs_repeated"]) checkout.run(customer, trial, trial, trial, session, now);
  const rows = await weeklyLaunchFunnel(db, now);
  assert.equal(rows.length, 8);
  assert.deepEqual({ ...rows[0] }, { week, website: 4, installed: 2, trials: 0, paid: 0, updater: 1 });
  assert.deepEqual({ ...rows[1] }, { week: previous, website: 1, installed: 1, trials: 1, paid: 1, updater: 0 });
  assert.equal(rows[7].week, week - 49 * day);
});
