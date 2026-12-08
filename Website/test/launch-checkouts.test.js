import test from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { launchCatalog, LaunchCheckouts } from "../src/launch-checkouts.js";
import { createApp, D1KVEntitlementStore } from "../src/billing.js";

const origin = "https://example.test";
const amounts = { monthly: [299, 99], yearly: [1999, 999], lifetime: [2999, 1999] };
const env = { STRIPE_SECRET_KEY: "fixture", STRIPE_WEBHOOK_SECRET: "fixture-webhook" };
for (const plan of Object.keys(amounts)) {
  env["STRIPE_LAUNCH_PRICE_" + plan.toUpperCase()] = "price_" + plan;
  env["STRIPE_LAUNCH_COUPON_" + plan.toUpperCase()] = "coupon_" + plan;
}

async function fixture(t) {
  let now = Date.UTC(2028, 1, 29, 13);
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  const prepare = (query, args = []) => ({
    bind: (...values) => prepare(query, values),
    first: async () => sql.prepare(query).get(...args) ?? null,
    all: async () => ({ results: sql.prepare(query).all(...args) }),
    run: async () => sql.prepare(query).run(...args),
  });
  const db = { prepare, exec: query => sql.exec(query), batch: async statements => {
    sql.exec("BEGIN");
    try {
      for (const statement of statements) await statement.run();
      sql.exec("COMMIT");
    } catch (error) { sql.exec("ROLLBACK"); throw error; }
  } };
  for (const name of ["0002_admin_and_complimentary_access", "0008_complimentary_expiry", "0009_launch_checkouts"]) {
    if (name.startsWith("0002")) sql.exec("CREATE TABLE downloads(id TEXT, downloaded_at INTEGER)");
    sql.exec(readFileSync(new URL("../migrations/" + name + ".sql", import.meta.url), "utf8"));
  }
  const store = new D1KVEntitlementStore({ d1: db, now: () => now });
  await store.ensureSchema();
  const sessions = new Map();
  const opts = { wrongTotal: false, disabled: false };
  async function fetchImpl(url, init) {
    const path = new URL(url).pathname.replace("/v1/", "");
    if (path.startsWith("coupons/")) {
      const id = path.split("/")[1];
      const plan = id.slice(7);
      return Response.json({ id, duration: plan === "monthly" ? "repeating" : "once", duration_in_months: 12,
        currency: "usd", amount_off: amounts[plan][0] - amounts[plan][1], valid: !opts.disabled, max_redemptions: 100, times_redeemed: 0 });
    }
    if (path === "checkout/sessions") {
      const f = new URLSearchParams(init.body);
      const price = f.get("line_items[0][price]");
      const plan = price.slice(6);
      const id = "cs_" + (sessions.size + 1);
      const intro = f.has("discounts[0][coupon]");
      const cents = amounts[plan][Number(intro)];
      assert.equal(f.get("line_items[0][quantity]"), "1");
      assert.equal(f.get("mode"), plan === "lifetime" ? "payment" : "subscription");
      assert.equal(f.get("payment_method_types[0]"), "card");
      assert.equal(f.get("subscription_data[trial_period_days]"), null);
      if (intro) assert.equal(f.get("discounts[0][coupon]"), "coupon_" + plan);
      const metadata = { office_resume_checkout: f.get("metadata[office_resume_checkout]") };
      const session = {
        id, created: now / 1000, url: "https://checkout.stripe.com/" + id, amount_total: opts.wrongTotal ? 5000 : cents,
        amount_subtotal: amounts[plan][0], currency: "usd", metadata, status: "open",
        payment_status: "unpaid", mode: f.get("mode"), client_reference_id: f.get("client_reference_id"),
        line_items: { data: [{ price: { id: price }, quantity: 1 }] },
        subscription: plan === "lifetime" ? null : { id: "sub_" + id, status: "active", metadata,
          customer: "cus_fixture", items: { data: [{ price: { id: price }, current_period_end: now / 1000 + 31 * 86400 }] } },
      };
      sessions.set(id, session);
      return Response.json(session);
    }
    const [, , id, action] = path.split("/");
    if (path.startsWith("checkout/sessions/")) {
      const session = sessions.get(id);
      if (action === "expire") session.status = "expired";
      return Response.json(session);
    }
    if (path.startsWith("subscriptions/")) {
      const sub = [...sessions.values()].find(session => session.subscription?.id === path.split("/")[1]).subscription;
      return Response.json(sub);
    }
    throw new Error("Unexpected Stripe route " + path);
  }
  const app = createApp(store, { now: () => now, env, fetchImpl });
  const call = (path, init) => app(new Request(origin + path, init));
  const open = async (email, plan, intro = true) => call("/billing/checkout", { method: "POST",
    body: new URLSearchParams({ entry: await store.createBillingEntry(email), plan, ...(intro ? { offer: "intro" } : {}), email: "unverified@example.test" }) });
  const event = (type, object, created = now / 1000) => {
    const body = JSON.stringify({ type, created, data: { object } });
    const ts = Math.floor(now / 1000);
    const sig = createHmac("sha256", env.STRIPE_WEBHOOK_SECRET).update(ts + "." + body).digest("hex");
    return call("/webhooks/stripe", { method: "POST", headers: { "stripe-signature": `t=${ts},v1=${sig}` }, body });
  };
  const access = async (email, agent = "") => (await call("/entitlements/current", { headers: {
    Authorization: "Bearer " + await store.createSession(email), "User-Agent": agent,
  } })).json();
  const complete = async s => {
    s.status = "complete"; s.payment_status = "paid";
    return event("checkout.session.completed", s);
  };
  const recovery = new LaunchCheckouts(db, { catalog: launchCatalog(env), fetchImpl, stripeSecretKey: env.STRIPE_SECRET_KEY, nowMillis: () => now });
  return { sql, sessions, store, open, call, event, complete, access, opts, recovery, advance: days => { now += days * 86400_000; } };
}

test("submitting each displayed launch offer creates a Stripe session at its advertised price", async t => {
  const f = await fixture(t);
  const advertised = [
    { label: "Monthly", price: "$0.99/month for 12 months", cents: 99 },
    { label: "Yearly", price: "$9.99 for the first year", cents: 999 },
    { label: "Lifetime", price: "$19.99 once", cents: 1999 },
  ];
  for (const { label, price, cents } of advertised) {
    const email = label.toLowerCase() + "@example.test";
    const entry = await f.store.createBillingEntry(email);
    const page = await f.call("/billing/pricing?entry=" + entry);
    assert.equal(page.status, 200);
    const html = await page.text();
    const form = Array.from(html.matchAll(/<form\b([^>]*)>([\s\S]*?)<\/form>/gi))
      .find(([, , contents]) => contents.includes(`>Continue with ${label}</button>`));
    assert.ok(form, label + " checkout form");
    const [, attributes, contents] = form;
    assert.ok(contents.includes(price), label + " introductory price");
    const method = attributes.match(/\bmethod="([^"]+)"/i)?.[1];
    const action = attributes.match(/\baction="([^"]+)"/i)?.[1];
    assert.equal(method?.toUpperCase(), "POST");
    const destination = new URL(action, origin);
    assert.equal(destination.href, origin + "/billing/checkout");
    const fields = new URLSearchParams();
    for (const [tag] of contents.matchAll(/<input\b[^>]*>/gi)) {
      const name = tag.match(/\bname="([^"]+)"/i)?.[1];
      if (name && !/\sdisabled\b/i.test(tag)) fields.append(name, tag.match(/\bvalue="([^"]*)"/i)?.[1] ?? "");
    }
    const result = await f.call(destination.pathname, { method, body: fields });
    assert.equal(result.status, 303);
    const session = [...f.sessions.values()].at(-1);
    assert.equal(result.headers.get("location"), session.url);
    assert.equal(session.client_reference_id, email);
    assert.equal(session.line_items.data[0].price.id, "price_" + label.toLowerCase());
    assert.equal(session.amount_total, cents);
  }
});

test("checkout uses verified identity, genuine price and exact total for every standard and introductory plan", async t => {
  const f = await fixture(t);
  for (const plan of Object.keys(amounts)) {
    for (const intro of [false, true]) {
      const email = plan + Number(intro) + "@example.test";
      const result = await f.open(email, plan, intro);
      assert.equal(result.status, 303);
      const s = [...f.sessions.values()].at(-1);
      assert.equal(s.amount_total, amounts[plan][Number(intro)]);
      assert.equal(s.client_reference_id, email);
      if (s.subscription) {
        await f.event("customer.subscription.created", s.subscription);
        assert.equal((await f.access(email)).plan, "trial");
      }
      assert.equal((await f.complete(s)).status, 200);
      assert.equal((await f.complete(s)).status, 200);
      assert.equal((await f.access(email)).plan, plan);
    }
  }
  assert.equal(f.sql.prepare("SELECT COUNT(*) n FROM launch_checkouts WHERE state='paid'").get().n, 6);
  const email = "lifetime1@example.test";
  f.sql.prepare("INSERT INTO complimentary_access (email,enabled,changed_at) VALUES (?,1,0)").run(email);
  assert.equal((await f.access(email)).freePass, true);
  assert.equal((await f.access(email)).updatesUntil, "2029-02-28T13:00:00.000Z");
  f.sql.prepare("UPDATE complimentary_access SET enabled=0 WHERE email=?").run(email);
  f.advance(400);
  const access = await f.access(email);
  assert.equal(access.plan, "lifetime");
  assert.equal(access.isActive, true);
  assert.equal(access.validUntil, null);
  assert.equal(access.updatesUntil, "2029-02-28T13:00:00.000Z");
  assert.equal((await f.open(email, "lifetime", false)).status, 409);
});

test("valid signatures alone cannot grant a license for an unrelated price, amount, email or unpaid session", async t => {
  const f = await fixture(t);
  const email = "buyer@example.test";
  await f.open(email, "lifetime");
  const s = [...f.sessions.values()][0];
  await f.event("checkout.session.completed", s);
  assert.equal((await f.access(email)).plan, "trial");
  s.line_items.data[0].price.id = "price_other";
  assert.equal((await f.complete(s)).status, 503);
  s.line_items.data[0].price.id = "price_lifetime";
  s.client_reference_id = "other@example.test";
  assert.equal((await f.complete(s)).status, 503);
  s.client_reference_id = email;
  s.amount_total = 1;
  assert.equal((await f.complete(s)).status, 503);
  assert.equal((await f.access(email)).plan, "trial");
  s.amount_total = 1999;
  assert.equal((await f.complete(s)).status, 200);
  assert.equal((await f.access(email)).plan, "lifetime");
});

test("competing checkouts reserve only the final slot, cancellation releases it, and paid discounts cannot stack", async t => {
  const f = await fixture(t);
  for (let i = 0; i < 99; i++) {
    f.sql.prepare("INSERT INTO launch_checkouts(entry_token,email,plan,intro,state,price_id,amount_due,expires_at) VALUES(?,?,'monthly',1,'paid','price_monthly',99,0)")
      .run("used" + i, "previous" + i);
  }
  const offers = async () => (await (await f.call("/billing/offers")).json()).offers;
  assert.equal((await offers()).monthly.remaining, 1);
  const [a,b] = await Promise.all(["a@example.test","b@example.test"].map(email => f.open(email,"monthly")));
  assert.deepEqual([a.status,b.status].sort(), [303,409]);
  assert.equal((await offers()).monthly.remaining, 0);
  const s = [...f.sessions.values()][0];
  const winner = s.client_reference_id;
  assert.equal((await f.open(winner, "yearly")).status, 409);
  assert.equal((await f.call("/billing/checkout/cancel?entry=" + s.metadata.office_resume_checkout)).status, 302);
  assert.equal(s.status, "expired");
  assert.equal((await offers()).monthly.remaining, 1);
  assert.equal((await f.open(winner, "monthly")).status, 303);
  const paid = [...f.sessions.values()].at(-1);
  await f.complete(paid);
  paid.subscription.status = "canceled";
  await f.event("customer.subscription.deleted", paid.subscription);
  assert.equal((await f.open(winner, "yearly")).status, 409);
  assert.equal((await f.open(winner, "yearly", false)).status, 303);
  assert.equal((await offers()).monthly.remaining, 0);
});

test("unavailable coupons or mismatched Stripe totals never redirect at a higher price", async t => {
  const f = await fixture(t);
  f.opts.wrongTotal = true;
  assert.equal((await f.open("buyer@example.test","yearly")).status, 503);
  f.opts.wrongTotal = false;
  f.opts.disabled = true;
  assert.equal((await f.open("buyer@example.test","yearly")).status, 409);
  f.opts.disabled = false;
  assert.equal((await f.open("buyer@example.test","yearly")).status, 303);
});


test("delayed expiry and payment webhooks recover against Stripe without freeing a paid slot", async t => {
  const f = await fixture(t);
  await f.open("paid@example.test", "lifetime");
  await f.open("expired@example.test", "lifetime");
  const [paid, expired] = f.sessions.values();
  paid.status = "complete";
  paid.payment_status = "paid";
  expired.status = "expired";
  f.advance(1);
  await f.recovery.reconcileExpired();
  assert.equal((await f.access("paid@example.test")).updatesUntil, "2029-02-28T13:00:00.000Z");
  const paymentTime = paid.created + 600;
  await f.event("checkout.session.completed", paid, paymentTime);
  assert.equal((await f.access("paid@example.test")).updatesUntil, "2029-02-28T13:10:00.000Z");
  assert.equal((await f.access("expired@example.test")).plan, "trial");
  assert.equal((await (await f.call("/billing/offers")).json()).offers.lifetime.remaining, 99);
  assert.equal((await f.open("expired@example.test", "monthly")).status, 303);
});

test("a delayed cancellation of the previous subscription preserves the newer paid plan", async t => {
  const f = await fixture(t);
  const email = "returning@example.test";
  await f.open(email, "monthly");
  const old = [...f.sessions.values()].at(-1);
  await f.complete(old);
  old.subscription.status = "canceled";
  await f.event("customer.subscription.deleted", old.subscription);
  await f.open(email, "yearly", false);
  const current = [...f.sessions.values()].at(-1);
  const save = f.store.upsertSubscription.bind(f.store);
  f.store.upsertSubscription = async (...args) => {
    // A new payment lands after the old webhook reads Stripe, before it writes D1.
    await f.complete(current);
    return save(...args);
  };
  await f.event("customer.subscription.deleted", old.subscription);
  assert.equal((await f.access(email)).plan, "yearly");
});

test("concurrent choices across all plans create one payable session per verified account", async t => {
  const f = await fixture(t);
  const settled = await Promise.all(["yearly", "monthly", "lifetime"].map(plan => f.open(" SAME@EXAMPLE.TEST ", plan)));
  assert.deepEqual(settled.map(r => r.status).sort(), [303, 409, 409]);
  assert.equal(f.sessions.size, 1);
  const session = [...f.sessions.values()][0];
  assert.equal(session.client_reference_id, "same@example.test");
  session.status = "expired";
  await f.event("checkout.session.expired", session);
  assert.equal((await f.open("same@example.test", "lifetime")).status, 303);
});

test("a buyer can cancel the still-open Stripe session after the Mac handoff expires and choose another plan", async t => {
  const f = await fixture(t);
  const email = "cancel-later@example.test";
  assert.equal((await f.open(email, "yearly")).status, 303);
  const s = [...f.sessions.values()][0];
  f.advance(20 / (24 * 60));
  const entry = s.metadata.office_resume_checkout;
  assert.equal(await f.store.billingEntryByToken(entry, { allowUsed: true }), null);
  const cancel = await f.call("/billing/checkout/cancel?entry=" + entry);
  assert.equal(cancel.status, 302);
  assert.equal(s.status, "expired");
  const replacement = new URL(cancel.headers.get("location")).searchParams.get("entry");
  assert.equal((await f.store.billingEntryByToken(replacement)).email, email);
  const next = await f.call("/billing/checkout", { method: "POST",
    body: new URLSearchParams({ entry: replacement, plan: "monthly", offer: "intro" }) });
  assert.equal(next.status, 303);
  assert.equal((await f.call("/billing/checkout/cancel?entry=" + entry)).status, 200);
});

test("pre-47 native builds can use earned lifetime releases without extending the account trial", async t => {
  const f = await fixture(t);
  const email = "early-install@example.test";
  const trial = await f.access(email);
  f.advance(32);
  await f.open(email, "lifetime");
  await f.complete([...f.sessions.values()][0]);
  const legacy = await f.access(email, "Office%20Resume/46 CFNetwork/3896.200.61 Darwin/27.2.0");
  assert.equal(legacy.plan, "yearly");
  assert.equal(legacy.isActive, true);
  assert.equal(legacy.freePass, false);
  assert.equal(Date.parse(legacy.validUntil) - Date.parse(legacy.lastValidatedAt), 86400_000);
  assert.equal(legacy.trialEndsAt, null);
  assert.equal((await f.store.trialStartByEmail(email)) + 30 * 86400_000, Date.parse(trial.trialEndsAt));
  assert.equal((await f.access(email, "Office%20Resume/47 CFNetwork/3896.200.61 Darwin/27.2.0")).plan, "lifetime");
});

test("recoverable subscriptions cannot start another checkout while terminal subscriptions can", async t => {
  const f = await fixture(t);
  const email = "billing-problem@example.test";
  const token = await f.store.createSession(email);
  const portalApp = createApp(f.store, { env, billingPortalFactory: async customer => "https://billing.stripe.com/" + customer });
  for (const status of ["past_due", "unpaid", "paused", "incomplete"]) {
    await f.store.upsertSubscription(email, { status, plan: "monthly", customerID: "cus_existing" });
    assert.equal((await f.open(email, "yearly")).status, 409);
    const entry = await portalApp(new Request(origin + "/billing/entry", { headers: { Authorization: "Bearer " + token } }));
    assert.equal((await entry.json()).kind, "manageSubscription");
    assert.equal((await f.access(email)).plan, "trial");
  }
  for (const status of ["canceled", "incomplete_expired"]) {
    await f.store.upsertSubscription(email, { status, plan: "monthly", customerID: "cus_existing" });
    assert.equal((await f.open(email, "yearly")).status, 303);
    const s = [...f.sessions.values()].at(-1);
    s.status = "expired";
    await f.event("checkout.session.expired", s);
  }
});
