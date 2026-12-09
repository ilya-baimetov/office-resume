import test from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { applyMigrations, database, verifiedSession } from "../test-support/d1.js";
import { launchCatalog, LaunchCheckouts } from "../src/launch-checkouts.js";
import { createApp, D1EntitlementStore } from "../src/billing.js";

const origin = "https://example.test";
const amounts = { monthly: [299, 99], yearly: [1999, 999], lifetime: [2999, 1999] };
const env = { STRIPE_SECRET_KEY: "fixture", STRIPE_WEBHOOK_SECRET: "fixture-webhook" };
for (const plan of Object.keys(amounts)) {
  env["STRIPE_LAUNCH_PRICE_" + plan.toUpperCase()] = "price_" + plan;
  env["STRIPE_LAUNCH_COUPON_" + plan.toUpperCase()] = "coupon_" + plan;
}

async function fixture(t) {
  let now = Date.UTC(2028, 1, 29, 13);
  const { db, sql } = database(t);
  const store = new D1EntitlementStore({ d1: db, now: () => now });
  const createEntry = async email => {
    await verifiedSession(store, email);
    return store.createBillingEntry(email);
  };
  const sessions = new Map();
  const charges = new Map();
  const opts = { wrongTotal: false, disabled: false, checkoutFailure: false, disputes: [] };
  const idempotency = new Map();
  async function fetchImpl(url, init) {
    const path = new URL(url).pathname.replace("/v1/", "");
    if (path.startsWith("coupons/")) {
      const id = path.split("/")[1];
      const plan = id.slice(7);
      return Response.json({ id, duration: plan === "monthly" ? "repeating" : "once", duration_in_months: 12,
        currency: "usd", amount_off: amounts[plan][0] - amounts[plan][1], valid: !opts.disabled, max_redemptions: 100, times_redeemed: 0 });
    }
    if (path === "checkout/sessions") {
      const key = init.headers["idempotency-key"];
      if (idempotency.has(key)) return Response.json(idempotency.get(key));
      if (opts.checkoutFailure) return new Response(null, { status: 503 });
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
        customer: f.get("customer") ?? "cus_fixture", customer_email: f.get("customer_email"), cancel_url: f.get("cancel_url"),
        payment_intent: plan === "lifetime" ? "pi_" + id : null,
        line_items: { data: [{ price: { id: price }, quantity: 1 }] },
        subscription: plan === "lifetime" ? null : { id: "sub_" + id, status: "active", metadata,
          customer: "cus_fixture", items: { data: [{ price: { id: price }, current_period_end: now / 1000 + 31 * 86400 }] } },
      };
      sessions.set(id, session);
      idempotency.set(key, session);
      return Response.json(session);
    }
    const [, , id, action] = path.split("/");
    if (path.startsWith("checkout/sessions/")) {
      if (opts.unavailableSession === id) return new Response(null, { status: 404 });
      const session = sessions.get(id);
      if (action === "expire") session.status = "expired";
      return Response.json(session);
    }
    if (path.startsWith("subscriptions/")) {
      const sub = [...sessions.values()].find(session => session.subscription?.id === path.split("/")[1]).subscription;
      if (opts.readSubscription) return opts.readSubscription(sub);
      return Response.json(sub);
    }
    if (path.startsWith("payment_intents/")) {
      const id = path.split("/")[1];
      const session = [...sessions.values()].find(session => session.payment_intent === id);
      return Response.json({ id, status: "succeeded", metadata: session.metadata, latest_charge: charges.get(id) });
    }
    if (path === "disputes") return Response.json({ has_more: false, data: opts.disputes });
    throw new Error("Unexpected Stripe route " + path);
  }
  const app = createApp(store, { now: () => now, env, fetchImpl });
  const call = (path, init) => app(new Request(origin + path, init));
  const open = async (email, plan, intro = true) => call("/billing/checkout", { method: "POST",
    body: new URLSearchParams({ entry: await createEntry(email), plan, ...(intro ? { offer: "intro" } : {}), email: "unverified@example.test" }) });
  const event = (type, object, created = now / 1000, id) => {
    const body = JSON.stringify({ id, type, created, data: { object } });
    const ts = Math.floor(now / 1000);
    const sig = createHmac("sha256", env.STRIPE_WEBHOOK_SECRET).update(ts + "." + body).digest("hex");
    return call("/webhooks/stripe", { method: "POST", headers: { "stripe-signature": `t=${ts},v1=${sig}` }, body });
  };
  const access = async (email, agent = "") => (await call("/entitlements/current", { headers: {
    Authorization: "Bearer " + await verifiedSession(store, email), "User-Agent": agent,
  } })).json();
  const markPaid = (s, paidAt = now / 1000) => {
    s.status = "complete"; s.payment_status = "paid";
    if (s.payment_intent && !charges.has(s.payment_intent)) {
      charges.set(s.payment_intent, { id: "ch_" + s.id, payment_intent: s.payment_intent,
        amount_captured: s.amount_total, amount_refunded: 0, status: "succeeded",
        paid: true, captured: true, currency: s.currency, created: paidAt });
    }
  };
  const complete = async s => {
    markPaid(s);
    return event("checkout.session.completed", s);
  };
  const recovery = new LaunchCheckouts(db, { catalog: launchCatalog(env), fetchImpl, stripeSecretKey: env.STRIPE_SECRET_KEY, nowMillis: () => now });
  return { sql, db, sessions, charges, store, createEntry, open, call, event, markPaid, complete, access, opts, recovery, advance: days => { now += days * 86400_000; } };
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
    const entry = await f.createEntry(email);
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
    assert.equal(session.customer_email, email);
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
      assert.equal(s.customer_email, email);
      if (s.subscription) {
        assert.equal((await f.event("customer.subscription.created", s.subscription)).status, 503);
        assert.equal((await f.access(email)).plan, "trial");
      }
      assert.equal((await f.complete(s)).status, 200);
      assert.equal((await f.complete(s)).status, 200);
      assert.equal((await f.access(email)).plan, plan);
    }
  }
  assert.equal(f.sql.prepare("SELECT COUNT(*) n FROM checkouts WHERE state='paid'").get().n, 6);
  const email = "lifetime1@example.test";
  f.sql.prepare("UPDATE accounts SET complimentary_enabled = 1 WHERE email = ?").run(email);
  assert.equal((await f.access(email)).freePass, true);
  assert.equal((await f.access(email)).updatesUntil, "2029-02-28T13:00:00.000Z");
  f.sql.prepare("UPDATE accounts SET complimentary_enabled = 0 WHERE email = ?").run(email);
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
  const matchingAccount = s.client_reference_id;
  s.client_reference_id = "other-account";
  assert.equal((await f.complete(s)).status, 503);
  s.client_reference_id = matchingAccount;
  s.amount_total = 1;
  assert.equal((await f.complete(s)).status, 503);
  assert.equal((await f.access(email)).plan, "trial");
  s.amount_total = 1999;
  f.charges.get(s.payment_intent).amount_captured = 1999;
  assert.equal((await f.complete(s)).status, 200);
  assert.equal((await f.access(email)).plan, "lifetime");
});

test("competing checkouts reserve only the final slot, cancellation releases it, and paid discounts cannot stack", async t => {
  const f = await fixture(t);
  for (let i = 0; i < 99; i++) {
    const account = f.sql.prepare("INSERT INTO accounts (email, created_at) VALUES (?,0) RETURNING id").get(`previous${i}@example.test`);
    f.sql.prepare(`INSERT INTO checkouts (account_id,created_at,plan,intro_applied,state,stripe_price_id,stripe_coupon_id,
      currency,subtotal_cents,total_cents,handoff_expires_at,reservation_expires_at,stripe_session_id,paid_at)
      VALUES (?,0,'monthly',1,'paid','price_monthly','coupon_monthly','usd',299,99,1,2,?,1)`).run(account.id, `cs_previous${i}`);
  }
  const offers = async () => (await (await f.call("/billing/offers")).json()).offers;
  assert.equal((await offers()).monthly.remaining, 1);
  const [a,b] = await Promise.all(["a@example.test","b@example.test"].map(email => f.open(email,"monthly")));
  assert.deepEqual([a.status,b.status].sort(), [303,409]);
  assert.equal((await offers()).monthly.remaining, 0);
  const s = [...f.sessions.values()][0];
  const winner = s.customer_email;
  assert.equal((await f.open(winner, "yearly")).status, 409);
  assert.equal((await f.call(new URL(s.cancel_url).pathname + new URL(s.cancel_url).search)).status, 302);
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
  f.markPaid(paid, paid.created + 600);
  expired.status = "expired";
  f.advance(1);
  await f.recovery.reconcileExpired();
  assert.equal((await f.access("paid@example.test")).updatesUntil, "2029-02-28T13:10:00.000Z");
  await f.event("checkout.session.completed", paid, paid.created + 1200);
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
  await f.complete(current);
  await f.event("customer.subscription.deleted", old.subscription);
  assert.equal((await f.access(email)).plan, "yearly");
});

test("concurrent choices across all plans create one payable session per verified account", async t => {
  const f = await fixture(t);
  const settled = await Promise.all(["yearly", "monthly", "lifetime"].map(plan => f.open(" SAME@EXAMPLE.TEST ", plan)));
  assert.deepEqual(settled.map(r => r.status).sort(), [303, 409, 409]);
  assert.equal(f.sessions.size, 1);
  const session = [...f.sessions.values()][0];
  assert.equal(session.customer_email, "same@example.test");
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
  const entry = new URL(s.cancel_url).searchParams.get("entry");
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
  assert.equal(f.sql.prepare("SELECT trial_started_at FROM accounts WHERE email = ?").get(email).trial_started_at + 15 * 86400_000, Date.parse(trial.trialEndsAt));
  assert.equal((await f.access(email, "Office%20Resume/47 CFNetwork/3896.200.61 Darwin/27.2.0")).plan, "lifetime");
});

test("recoverable subscriptions cannot start another checkout while terminal subscriptions can", async t => {
  const f = await fixture(t);
  const email = "billing-problem@example.test";
  const token = await verifiedSession(f.store, email);
  const portalApp = createApp(f.store, { env, billingPortalFactory: async customer => "https://billing.stripe.com/" + customer });
  for (const status of ["past_due", "unpaid", "paused", "incomplete"]) {
    f.sql.prepare(`INSERT INTO subscriptions (stripe_subscription_id, account_id, stripe_customer_id, plan, status, updated_at)
      SELECT 'sub_existing', id, 'cus_existing', 'monthly', ?, 0 FROM accounts WHERE email = ?
      ON CONFLICT(stripe_subscription_id) DO UPDATE SET status = excluded.status`).run(status, email);
    assert.equal((await f.open(email, "yearly")).status, 409);
    const entry = await portalApp(new Request(origin + "/billing/entry", { headers: { Authorization: "Bearer " + token } }));
    assert.equal((await entry.json()).kind, "manageSubscription");
    assert.equal((await f.access(email)).plan, "trial");
  }
  for (const status of ["canceled", "incomplete_expired"]) {
    f.sql.prepare(`INSERT INTO subscriptions (stripe_subscription_id, account_id, stripe_customer_id, plan, status, updated_at)
      SELECT 'sub_existing', id, 'cus_existing', 'monthly', ?, 0 FROM accounts WHERE email = ?
      ON CONFLICT(stripe_subscription_id) DO UPDATE SET status = excluded.status`).run(status, email);
    assert.equal((await f.open(email, "yearly")).status, 303);
    const s = [...f.sessions.values()].at(-1);
    s.status = "expired";
    await f.event("checkout.session.expired", s);
  }
});

test("a transient Stripe failure can resume one handoff without minting a second checkout", async t => {
  const f = await fixture(t);
  const entry = await f.createEntry("retry@example.test");
  const submit = () => f.call("/billing/checkout", { method: "POST", body: new URLSearchParams({ entry, plan: "yearly" }) });
  f.opts.checkoutFailure = true;
  assert.equal((await submit()).status, 503);
  assert.equal(f.sql.prepare("SELECT state FROM checkouts").get().state, "reserved");
  f.opts.checkoutFailure = false;
  const first = await submit();
  const retried = await submit();
  assert.equal(first.status, 303);
  assert.equal(retried.status, 303);
  assert.equal(first.headers.get("location"), retried.headers.get("location"));
  assert.equal(f.sessions.size, 1);
  assert.equal(f.sql.prepare("SELECT count(*) AS count FROM checkouts").get().count, 1);
});

test("Stripe recovery accepts the original price after rotation and continues past a failed row", async t => {
  const f = await fixture(t);
  await f.open("failed@example.test", "lifetime");
  await f.open("success@example.test", "lifetime");
  const [failed, success] = f.sessions.values();
  f.opts.unavailableSession = failed.id;
  f.markPaid(success);
  f.recovery.options.catalog.lifetime.price = "new_price";
  f.advance(1);
  await f.recovery.reconcileExpired();
  assert.equal((await f.access("success@example.test")).plan, "lifetime");
  const pending = f.sql.prepare("SELECT state, reconcile_after FROM checkouts WHERE stripe_session_id = ?").get(failed.id);
  assert.equal(pending.state, "reserved");
  assert.ok(pending.reconcile_after > f.recovery.options.nowMillis());
});

test("the recurring state follows a Stripe price change while the checkout keeps its original terms", async t => {
  const f = await fixture(t);
  const email = "switch@example.test";
  await f.open(email, "monthly");
  const session = [...f.sessions.values()][0];
  await f.complete(session);
  session.subscription.items.data[0].price.id = "price_yearly";
  assert.equal((await f.event("customer.subscription.updated", session.subscription)).status, 200);
  assert.equal((await f.access(email)).plan, "yearly");
  assert.equal(f.sql.prepare("SELECT plan FROM checkouts").get().plan, "monthly");
});

test("a paid receipt and its subscription roll back together and can be retried", async t => {
  const f = await fixture(t);
  await f.open("atomic@example.test", "yearly");
  const session = [...f.sessions.values()][0];
  f.sql.exec(`CREATE TRIGGER fail_receipt BEFORE UPDATE OF state ON checkouts WHEN NEW.state = 'paid'
    BEGIN SELECT RAISE(ABORT, 'fixture'); END`);
  assert.equal((await f.complete(session)).status, 503);
  assert.equal(f.sql.prepare("SELECT count(*) AS count FROM subscriptions").get().count, 0);
  assert.equal(f.sql.prepare("SELECT state FROM checkouts").get().state, "reserved");
  f.sql.exec("DROP TRIGGER fail_receipt");
  assert.equal((await f.complete(session)).status, 200);
  assert.equal((await f.access("atomic@example.test")).plan, "yearly");
});

test("a full lifetime refund revokes online access and preserves the paid receipt", async t => {
  const f = await fixture(t);
  const email = "refund@example.test";
  await f.open(email, "lifetime");
  const session = [...f.sessions.values()][0];
  await f.complete(session);
  for (const amount of [1, session.amount_total, 1]) {
    assert.equal((await f.event("charge.refunded", { payment_intent: session.payment_intent, amount_refunded: amount })).status, 200);
  }
  const receipt = f.sql.prepare("SELECT state, refunded_cents, license_revoked_at FROM checkouts").get();
  assert.equal(receipt.state, "paid");
  assert.equal(receipt.refunded_cents, session.amount_total);
  assert.ok(receipt.license_revoked_at);
  assert.equal((await f.access(email)).plan, "trial");
});

test("on-demand recheck repairs a restored lifetime receipt and a missed refund without regranting access", async t => {
  const f = await fixture(t);
  const email = "recheck@example.test";
  await f.open(email, "lifetime");
  const session = [...f.sessions.values()][0];
  f.markPaid(session, session.created + 600);
  const row = f.sql.prepare("SELECT id, account_id FROM checkouts").get();
  assert.equal(await f.recovery.recheckLifetime("another-account", row.id), false);
  assert.equal(await f.recovery.recheckLifetime(row.account_id, row.id), true);
  assert.equal((await f.access(email)).updatesUntil, "2029-02-28T13:10:00.000Z");
  const charge = f.charges.get(session.payment_intent);
  charge.amount_refunded = charge.amount_captured;
  assert.equal(await f.recovery.recheckLifetime(row.account_id, row.id), true);
  const read = () => f.sql.prepare("SELECT state, refunded_cents, license_revoked_at FROM checkouts").get();
  const revoked = read();
  assert.equal(revoked.state, "paid");
  assert.equal(revoked.refunded_cents, charge.amount_captured);
  assert.ok(revoked.license_revoked_at);
  assert.equal((await f.access(email)).plan, "trial");
  charge.amount_refunded = 0;
  f.advance(1);
  assert.equal(await f.recovery.recheckLifetime(row.account_id, row.id), true);
  assert.deepEqual(read(), revoked);
});

test("on-demand recheck recovers a lost dispute whose webhook was missed", async t => {
  const f = await fixture(t);
  await f.open("disputed@example.test", "lifetime");
  const session = [...f.sessions.values()][0];
  await f.complete(session);
  const row = f.sql.prepare("SELECT id, account_id FROM checkouts").get();
  const charge = f.charges.get(session.payment_intent);
  charge.disputed = true;
  f.opts.disputes = [{ payment_intent: session.payment_intent, charge: charge.id, status: "lost" }];
  assert.equal(await f.recovery.recheckLifetime(row.account_id, row.id), true);
  const result = f.sql.prepare("SELECT dispute_status, license_revoked_at FROM checkouts").get();
  assert.equal(result.dispute_status, "lost");
  assert.ok(result.license_revoked_at);
});

test("the cron recovers a renewal whose webhook never arrives", async t => {
  const f = await fixture(t);
  const email = "missed-renewal@example.test";
  assert.equal((await f.open(email, "monthly")).status, 303);
  const session = [...f.sessions.values()][0];
  assert.equal((await f.complete(session)).status, 200);
  await f.recovery.reconcileSubscriptions();
  const item = session.subscription.items.data[0];
  assert.equal(f.sql.prepare("SELECT reconcile_after FROM subscriptions").get().reconcile_after,
    item.current_period_end * 1000);
  f.advance(31);
  assert.equal((await f.access(email)).isActive, false);
  item.current_period_end += 30 * 86400;
  await f.recovery.reconcileSubscriptions();
  assert.equal((await f.access(email)).plan, "monthly");
  const next = f.sql.prepare("SELECT period_ends_at, reconcile_after FROM subscriptions").get();
  assert.equal(next.period_ends_at, item.current_period_end * 1000);
  assert.equal(next.reconcile_after, next.period_ends_at);
});

test("upgrade schedules old recoverable subscriptions and preserves queued work and terminal receipts", t => {
  const { sql } = database(t, { baselineOnly: true });
  const future = Date.now() + 86_400_000;
  sql.prepare("INSERT INTO accounts (id,email,created_at) VALUES ('a','upgrade@example.test',0)").run();
  const insert = sql.prepare(`INSERT INTO subscriptions
    (stripe_subscription_id, account_id, plan, status, period_ends_at, updated_at, reconcile_after)
    VALUES (?, 'a', 'monthly', ?, ?, 0, ?)`);
  insert.run("sub_active", "active", future, null);
  insert.run("sub_ended", "canceled", future, null);
  insert.run("sub_queued", "active", future, 123);
  insert.run("sub_past", "past_due", 123, null);
  applyMigrations(sql, "0002");
  const next = id => sql.prepare("SELECT reconcile_after FROM subscriptions WHERE stripe_subscription_id = ?").get(id).reconcile_after;
  assert.equal(next("sub_active"), future);
  assert.equal(next("sub_ended"), null);
  assert.equal(next("sub_queued"), 123);
  assert.ok(next("sub_past") > 123 && next("sub_past") <= Date.now());
  assert.deepEqual(sql.prepare("PRAGMA foreign_key_check").all(), []);
});

test("an older response for the same Stripe subscription cannot overwrite a newer refresh", async t => {
  const f = await fixture(t);
  const email = "ordering@example.test";
  await f.open(email, "monthly");
  const session = [...f.sessions.values()][0];
  await f.complete(session);
  let unblock;
  const pending = new Promise(resolve => { unblock = resolve; });
  let entered;
  const firstEntered = new Promise(resolve => { entered = resolve; });
  f.opts.readSubscription = sub => {
    const snapshot = structuredClone(sub);
    f.opts.readSubscription = undefined;
    entered();
    return pending.then(() => Response.json(snapshot));
  };

  const older = f.event("customer.subscription.updated", session.subscription);
  await firstEntered;
  session.subscription.status = "canceled";
  try {
    assert.equal((await f.event("customer.subscription.deleted", session.subscription)).status, 200);
  } finally {
    unblock();
  }
  assert.equal((await older).status, 200);
  assert.equal(f.sql.prepare("SELECT status FROM subscriptions").get().status, "canceled");
  assert.equal((await f.access(email)).plan, "trial");
});

test("a refund for an owned payment retries when Stripe sends it before checkout completion", async t => {
  const f = await fixture(t);
  await f.open("early-refund@example.test", "lifetime");
  const session = [...f.sessions.values()][0];
  const refund = { payment_intent: session.payment_intent, amount_refunded: session.amount_total, metadata: session.metadata };
  assert.equal((await f.event("charge.refunded", refund)).status, 503);
  assert.equal((await f.complete(session)).status, 200);
  assert.equal((await f.event("charge.refunded", refund)).status, 200);
  assert.equal((await f.access("early-refund@example.test")).plan, "trial");
});


test("a retried signed webhook is recorded once and a returning buyer reuses the account customer", async t => {
  const f = await fixture(t);
  const email = "customer-reuse@example.test";
  const response = await f.open(email, "monthly", false);
  assert.equal(response.status, 303);
  const initial = [...f.sessions.values()].at(-1);
  assert.equal(initial.customer_email, email);
  f.markPaid(initial);
  assert.equal((await f.event("checkout.session.completed", initial, initial.created, "evt_paid_once")).status, 200);
  assert.equal((await f.event("checkout.session.completed", initial, initial.created, "evt_paid_once")).status, 200);
  const ledger = f.sql.prepare("SELECT attempts, completed_at FROM stripe_events WHERE id = 'evt_paid_once'").get();
  assert.equal(ledger.attempts, 1);
  assert.ok(ledger.completed_at);
  initial.subscription.status = "canceled";
  const row = f.sql.prepare("SELECT account_id, id FROM checkouts WHERE stripe_session_id = ?").get(initial.id);
  assert.equal(await f.recovery.recheckSubscription("unrelated", row.id), false);
  assert.equal(await f.recovery.recheckSubscription(row.account_id, row.id), true);
  assert.equal(f.sql.prepare("SELECT status FROM subscriptions").get().status, "canceled");
  assert.equal((await f.open(email, "lifetime", false)).status, 303);
  const returning = [...f.sessions.values()].at(-1);
  assert.equal(returning.customer_email, null);
  assert.equal(returning.customer, "cus_fixture");
});
