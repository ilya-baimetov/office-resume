import test from "node:test";
import assert from "node:assert/strict";
import { database, verifiedSession } from "../test-support/d1.js";

import { createApp, D1EntitlementStore } from "../src/billing.js";
import { digest } from "../src/device-login.js";

function d1Store(t, now = Date.now) {
  const { db, sql } = database(t);
  const store = new D1EntitlementStore({ d1: db, now });
  return Object.assign(store, { sql });
}

async function seedCanceledCheckout(store, entry) {
  store.sql.prepare(`UPDATE checkouts SET plan = 'monthly', state = 'canceled',
    stripe_session_id = 'cs_canceled', reservation_expires_at = ? WHERE handoff_token_hash = ?`)
    .run(store.now() + 60_000, await digest(entry));
}

function createEmailSignInApp(store, options = {}) {
  const sent = [];
  const app = createApp(store, {
    ...options,
    emailSender: async (payload) => {
      sent.push(payload);
      if (options.emailSender) {
        await options.emailSender(payload);
      }
    },
  });
  return { app, sent };
}

function backendRequestURL(externalURL, options = {}) {
  const url = new URL(externalURL);
  const apiBasePath = String(options.apiBasePath ?? "").trim();
  if (!apiBasePath) {
    return url.toString();
  }

  const normalized = apiBasePath.startsWith("/") ? apiBasePath : `/${apiBasePath}`;
  if (url.pathname === normalized || url.pathname.startsWith(`${normalized}/`)) {
    const suffix = url.pathname.slice(normalized.length) || "/";
    url.pathname = suffix.startsWith("/") ? suffix : `/${suffix}`;
  }

  return url.toString();
}

async function signInWithDevice(app, sent, email, options = {}) {
  const verifier = "a".repeat(64);
  const challenge = await digest(verifier);
  const post = (endpoint, body) => app(new Request(endpoint, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  }));
  const response = await post("https://example.com/auth/device/start", { email, challenge });
  assert.equal(response.status, 202);
  assert.deepEqual(await response.json(), { ok: true });
  assert.ok(sent.length > 0);
  const verifyURL = sent.at(-1).verifyURL;
  const code = new URL(verifyURL).searchParams.get("code");
  const verifyEndpoint = backendRequestURL(verifyURL, options);
  assert.equal((await app(new Request(verifyEndpoint))).status, 200);
  assert.equal((await post(verifyEndpoint, { code })).status, 200);
  const exchange = await post("https://example.com/auth/device/exchange", { code, verifier });
  assert.equal(exchange.status, 200);
  return { verifyBody: await exchange.json() };
}

test("retired unbound sign-in routes issue no email or session", async t => {
  const { app, sent } = createEmailSignInApp(d1Store(t));
  const request = await app(new Request("https://example.com/auth/request-link", {
    method: "POST", body: new URLSearchParams({ email: "debug@example.com" }),
  }));
  assert.equal(request.status, 404);
  const verify = await app(new Request("https://example.com/auth/verify", {
    method: "POST", body: new URLSearchParams({ token: "a".repeat(64) }),
  }));
  assert.equal(verify.status, 404);
  assert.equal(sent.length, 0);
});

test("device sign-in calls Resend with the Workers fetch receiver", async (t) => {
  const email = "customer@example.test";
  const from = "Office Resume <no-reply@notify.officeresume.com>";
  const messageID = "251795da-b654-448b-8530-75a0f4d1bfd1";
  let reject = false;
  const accepted = t.mock.method(console, "info", () => {});
  const failed = t.mock.method(console, "error", () => {});
  const send = t.mock.method(globalThis, "fetch", async function (url, request) {
    assert.equal(this, globalThis);
    assert.equal(url, "https://api.resend.com/emails");
    assert.equal(request.headers.authorization, "Bearer re_test_fixture");
    const message = JSON.parse(request.body);
    assert.equal(message.from, from);
    assert.deepEqual(message.to, [email]);
    assert.match(message.html, /https:\/\/officeresume\.com\/api\/auth\/device\/verify\?code=[a-f0-9]{64}/);
    assert.match(message.html, /reopen this link on the Mac where you started sign-in/);
    assert.match(message.html, /expires in 15 minutes and can complete one sign-in/);
    return reject ? Response.json({ message: email }, { status: 403 }) : Response.json({ id: messageID });
  });
  const app = createApp(d1Store(t), {
    apiBasePath: "/api",
    env: { RESEND_API_KEY: "re_test_fixture", RESEND_FROM_EMAIL: from },
  });

  const start = () => app(new Request("https://officeresume.com/auth/device/start", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email, challenge: "0".repeat(64) }),
  }));

  const response = await start();
  assert.equal(response.status, 202);
  assert.deepEqual(await response.json(), { ok: true });
  assert.equal(send.mock.callCount(), 1);
  assert.deepEqual(accepted.mock.calls[0].arguments, [{ event: "email_accepted", operation: "resend.sign_in", messageID }]);
  reject = true;
  assert.equal((await start()).status, 503);
  assert.deepEqual(failed.mock.calls[0].arguments, [
    { event: "operation_failed", operation: "resend.sign_in", kind: "upstream_http", status: 403 },
  ]);
});

test("prefixed billing forms stay on the API host and public links use the configured site origin", async t => {
  const store = d1Store(t);
  const { app, sent } = createEmailSignInApp(store, {
    apiBasePath: "/api",
    env: { SITE_ORIGIN: "https://public.example.test/" },
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const { verifyBody } = await signInWithDevice(app, sent, "prefixed@example.com", {
    apiBasePath: "/api",
  });
  assert.match(sent[0].verifyURL, /^https:\/\/example\.com\/api\/auth\/device\/verify\?code=/);

  const entryResponse = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  assert.equal(entryResponse.status, 200);
  const entryBody = await entryResponse.json();
  assert.match(entryBody.url, /^https:\/\/example\.com\/api\/billing\/pricing\?entry=/);

  const entryToken = new URL(entryBody.url).searchParams.get("entry");
  const pricingResponse = await app(new Request(`https://example.com/billing/pricing?entry=${entryToken}`));
  assert.equal(pricingResponse.status, 200);
  const pricingBody = await pricingResponse.text();
  assert.match(pricingBody, /href="https:\/\/public\.example\.test\/terms">Purchase terms<\/a>/);
  assert.match(pricingBody, /href="https:\/\/public\.example\.test\/">Home<\/a>/);
  const actions = Array.from(pricingBody.matchAll(/<form\b[^>]*\baction="([^"]*)"/g), match =>
    new URL(match[1], entryBody.url).href);
  assert.deepEqual(actions, Array(3).fill("https://example.com/api/billing/checkout"));

  await seedCanceledCheckout(store, entryToken);
  const cancelResponse = await app(new Request(`https://example.com/billing/checkout/cancel?entry=${entryToken}`));
  assert.equal(cancelResponse.status, 302);
  assert.match(cancelResponse.headers.get("location"), /^https:\/\/example\.com\/api\/billing\/pricing\?entry=/);
});

test("auth flow returns a persistent 15-day trial window", async t => {
  let now = Date.UTC(2026, 0, 1);
  const store = d1Store(t, () => now);
  const { app, sent } = createEmailSignInApp(store, { now: () => now });

  const { verifyBody } = await signInWithDevice(app, sent, "user@example.com");

  let entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  let entitlement = await entitlementResponse.json();
  assert.equal(entitlement.isActive, true);
  assert.equal(entitlement.plan, "trial");
  const originalTrialEndsAt = entitlement.trialEndsAt;

  now += 5 * 24 * 60 * 60 * 1000;
  entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  entitlement = await entitlementResponse.json();
  assert.equal(entitlement.trialEndsAt, originalTrialEndsAt);

  now += 10 * 24 * 60 * 60 * 1000;
  entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  entitlement = await entitlementResponse.json();
  assert.equal(entitlement.isActive, false);
  assert.equal(entitlement.plan, "none");
  assert.equal(entitlement.trialEndsAt, originalTrialEndsAt);
});

test("free pass email bypasses billing checks only after verified auth", async t => {
  const store = d1Store(t);
  const { app, sent } = createEmailSignInApp(store, {
  });

  const { verifyBody } = await signInWithDevice(app, sent, "vip@example.com");
  store.sql.prepare("UPDATE accounts SET complimentary_enabled = 1, complimentary_version = 1 WHERE email = ?").run("vip@example.com");

  const entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  const entitlement = await entitlementResponse.json();

  assert.equal(entitlement.isActive, true);
  assert.equal(entitlement.plan, "yearly");
  assert.equal(entitlement.freePass, true);
});

test("billing entry requires a valid session and returns a pricing page URL for signed-in non-paid users", async t => {
  const store = d1Store(t);
  const { app, sent } = createEmailSignInApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const unauthorizedResponse = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
  }));
  assert.equal(unauthorizedResponse.status, 401);

  const { verifyBody } = await signInWithDevice(app, sent, "billable@example.com");
  const response = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));

  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.kind, "subscribe");
  assert.equal(body.title, "Choose Plan…");
  assert.match(body.url, /^https:\/\/example\.com\/billing\/pricing\?entry=/);
});

test("billing entry returns no action for free-pass users", async t => {
  const store = d1Store(t);
  const { app, sent } = createEmailSignInApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const { verifyBody } = await signInWithDevice(app, sent, "vip@example.com");
  store.sql.prepare("UPDATE accounts SET complimentary_enabled = 1, complimentary_version = 1 WHERE email = ?").run("vip@example.com");
  const response = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));

  assert.equal(response.status, 204);
});

test("pricing page requires a valid entry token and renders all three plans", async t => {
  const store = d1Store(t);
  await verifiedSession(store, "pricing@example.com");
  const entryToken = await store.createBillingEntry("pricing@example.com");
  const app = createApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const response = await app(new Request(`https://example.com/billing/pricing?entry=${entryToken}`));
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.match(body, /Continue with Monthly/);
  assert.match(body, /Continue with Yearly/);
  assert.match(body, /Continue with Lifetime/);

  const invalidResponse = await app(new Request("https://example.com/billing/pricing?entry=bad-token"));
  assert.equal(invalidResponse.status, 401);
});

test("checkout endpoint rejects invalid or expired billing entries", async t => {
  const store = d1Store(t);
  const app = createApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const response = await app(new Request("https://example.com/billing/checkout", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ entry: "bad-token", plan: "monthly" }).toString(),
  }));

  assert.equal(response.status, 401);
});

test("checkout endpoint creates a checkout session with verified email and immediate paid billing", async t => {
  let now = Date.UTC(2026, 0, 1);
  const store = d1Store(t, () => now);
  const captured = [];
  const { app, sent } = createEmailSignInApp(store, {
    now: () => now,
    checkoutSessionFactory: async (payload) => {
      captured.push(payload);
      return "https://checkout.stripe.com/pay/cs_test_123";
    },
  });

  const { verifyBody } = await signInWithDevice(app, sent, "trialing@example.com");
  const entryResponse = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  const entryBody = await entryResponse.json();
  const entryToken = new URL(entryBody.url).searchParams.get("entry");

  const response = await app(new Request("https://example.com/billing/checkout", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ entry: entryToken, plan: "yearly" }).toString(),
  }));

  assert.equal(response.status, 303);
  assert.equal(response.headers.get("location"), "https://checkout.stripe.com/pay/cs_test_123");
  assert.equal(captured.length, 1);
  assert.equal(captured[0].email, "trialing@example.com");
  assert.equal(captured[0].plan, "yearly");
  assert.equal(captured[0].trialConfig, undefined);
});

test("checkout endpoint stays paid near the end of the no-card trial", async t => {
  let now = Date.UTC(2026, 0, 1);
  const store = d1Store(t, () => now);
  const captured = [];
  const { app, sent } = createEmailSignInApp(store, {
    now: () => now,
    checkoutSessionFactory: async (payload) => {
      captured.push(payload);
      return "https://checkout.stripe.com/pay/cs_short_trial";
    },
  });

  const { verifyBody } = await signInWithDevice(app, sent, "almostdone@example.com");
  now += 14.5 * 24 * 60 * 60 * 1000;

  const entryResponse = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  const entryBody = await entryResponse.json();
  const entryToken = new URL(entryBody.url).searchParams.get("entry");

  const response = await app(new Request("https://example.com/billing/checkout", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ entry: entryToken, plan: "monthly" }).toString(),
  }));

  assert.equal(response.status, 303);
  assert.equal(captured.length, 1);
  assert.equal(captured[0].trialConfig, undefined);
});

test("a direct visit to the checkout return page opens the app without claiming payment or receipt delivery", async t => {
  const store = d1Store(t);
  const app = createApp(store, {
    callbackScheme: "officeresume-direct",
    callbackHost: "auth",
    callbackPath: "/complete",
  });

  const response = await app(new Request("https://example.com/billing/checkout/success"));
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.match(body, /office-resume:\/\/account\/complete\?action=billingRefresh/);
  assert.match(body, /see your current plan/);
  assert.doesNotMatch(body, /payment complete|checkout complete|receipt/i);
});

test("checkout cancel route redirects back to pricing with a fresh token and cancel state", async t => {
  const store = d1Store(t);
  const app = createApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_cancel",
  });

  await verifiedSession(store, "cancel@example.com");
  const originalEntry = await store.createBillingEntry("cancel@example.com");
  await seedCanceledCheckout(store, originalEntry);

  const response = await app(new Request(`https://example.com/billing/checkout/cancel?entry=${originalEntry}`));
  assert.equal(response.status, 302);
  const location = response.headers.get("location");
  assert.match(location, /^https:\/\/example\.com\/billing\/pricing\?entry=/);
  assert.match(location, /cancelled=1/);
  assert.ok(!location.includes(originalEntry));
});

test("paid users receive a manage-subscription billing action backed by the portal", async t => {
  const store = d1Store(t);
  const sessionToken = await verifiedSession(store, "paid@example.com");
  const entry = await store.createBillingEntry("paid@example.com");
  const now = store.now();
  const { id, account_id } = store.sql.prepare(`UPDATE checkouts SET state = 'paid', plan = 'monthly',
    reservation_expires_at = ?, stripe_price_id = 'price_monthly', currency = 'usd', subtotal_cents = 199,
    total_cents = 199, paid_at = ?, stripe_session_id = 'cs_paid' WHERE handoff_token_hash = ?
    RETURNING id, account_id`).get(now, now, await digest(entry));
  store.sql.prepare(`INSERT INTO subscriptions
    (stripe_subscription_id, account_id, checkout_id, stripe_customer_id, stripe_price_id, plan, status, period_ends_at, updated_at)
    VALUES ('sub_paid', ?, ?, 'cus_paid_123', 'price_monthly', 'monthly', 'active', ?, ?)`)
    .run(account_id, id, now + 86400_000, now);
  const app = createApp(store, { billingPortalFactory: async () => "https://billing.stripe.com/session/test_portal" });
  const response = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${sessionToken}` },
  }));

  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.kind, "manageSubscription");
  assert.equal(body.title, "Manage Subscription");
  assert.equal(body.url, "https://billing.stripe.com/session/test_portal");
});

test("stripe webhook rejects invalid signatures when secret is configured", async t => {
  const store = d1Store(t);
  const app = createApp(store, { stripeWebhookSecret: "whsec_test" });

  const response = await app(
    new Request("https://example.com/webhooks/stripe", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ type: "customer.subscription.updated", data: { object: {} } }),
    }),
  );

  assert.equal(response.status, 401);
  const body = await response.json();
  assert.equal(body.error, "invalid stripe signature");
});

test("the D1 schema contains the application and operation tables and no rows", t => {
  const { sql } = database(t);
  const tables = ["accounts", "admin_audit_log", "admin_command_requests", "challenges", "checkouts", "consumers", "downloads", "events", "guard",
    "idempotency", "incidents", "installations", "limits", "outbox_state", "sessions", "stripe_events", "subscriptions", "tokens"];
  assert.deepEqual(sql.prepare("SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").all().map(row => row.name), tables);
  for (const table of tables) assert.equal(sql.prepare(`SELECT count(*) AS count FROM ${table}`).get().count, table === "outbox_state" ? 1 : 0);
  assert.deepEqual(sql.prepare("PRAGMA foreign_key_check").all(), []);
});

test("sign-out revokes only that app session and can be retried", async t => {
  const { db, sql } = database(t);
  const store = new D1EntitlementStore({ d1: db });
  const app = createApp(store);
  const macOne = await verifiedSession(store, "sign-out@example.test");
  const macTwo = await verifiedSession(store, "sign-out@example.test");
  const call = (path, token, method = "GET") => app(new Request("https://example.test" + path,
    { method, headers: token ? { authorization: "Bearer " + token } : {} }));
  assert.equal((await call("/auth/sign-out", null, "POST")).status, 401);
  assert.equal((await call("/auth/sign-out", macOne, "POST")).status, 204);
  assert.equal((await call("/auth/sign-out", macOne, "POST")).status, 204);
  assert.equal((await call("/entitlements/current", macOne)).status, 401);
  assert.equal((await call("/entitlements/current", macTwo)).status, 200);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM sessions").get().n, 1);
});

test("device sign-in requires both email approval and the original device verifier; trial lasts exactly 15 days", async t => {
  const { digest } = await import("../src/device-login.js");
  let now = Date.UTC(2026, 8, 1);
  const start = now;
  const requests = [];
  const app = createApp(d1Store(t, () => now), {
    now: () => now,
    emailSender: async message => { requests.push(message); },
  });
  const verifier = "1".repeat(64);
  const origin = "https://officeresume.com";
  const post = (path, payload) => app(new Request(origin + path, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload),
  }));
  const trial = token => app(new Request(origin + "/entitlements/current", {
    headers: { authorization: "Bearer " + token },
  })).then(response => response.json());
  const signIn = async () => {
    const response = await post("/auth/device/start", { email: "person@example.test", challenge: await digest(verifier) });
    assert.equal(response.status, 202);
    assert.deepEqual(await response.json(), { ok: true });
    const link = new URL(requests.at(-1).verifyURL);
    const code = link.searchParams.get("code");
    assert.equal((await app(new Request(link))).status, 200);
    assert.equal((await post("/auth/device/exchange", { code, verifier })).status, 401, "Email scanner only followed the link");
    assert.equal((await post(link.pathname, { code })).status, 200);
    now += 3 * 60_000; // A delayed return to the Mac does not extend the verified-email trial.
    assert.equal((await post("/auth/device/exchange", { code, verifier: "2".repeat(64) })).status, 401);
    const approved = await post("/auth/device/exchange", { code, verifier });
    assert.equal(approved.status, 200);
    assert.equal((await post("/auth/device/exchange", { code, verifier })).status, 401, "Code is single-use");
    return (await approved.json()).sessionToken;
  };
  const first = await signIn();
  const expires = start + 15 * 24 * 60 * 60_000;
  assert.equal((await trial(first)).trialEndsAt, new Date(expires).toISOString());
  now = expires - 1;
  assert.equal((await trial(first)).isActive, true);
  now = expires;
  const later = await signIn();
  assert.equal((await trial(later)).isActive, false);
  assert.equal((await trial(later)).trialEndsAt, new Date(expires).toISOString());
});

test("webhook fails closed when its Stripe signing secret has not been configured", async t => {
  const app = createApp(d1Store(t));
  const response = await app(new Request("https://example.com/webhooks/stripe", {
    method: "POST", body: JSON.stringify({ type: "customer.subscription.updated" }),
  }));
  assert.equal(response.status, 401);
});

test("D1 SQL atomically exchanges approved challenges and preserves the original trial across Macs", async t => {
  const { DeviceLoginStore, digest } = await import("../src/device-login.js");
  const { db, sql } = database(t);
  const start = Date.UTC(2026, 8, 1);
  let now = start;
  const store = new D1EntitlementStore({ d1: db, now: () => now });
  const login = new DeviceLoginStore(db, () => now);
  assert.equal(await login.limit("test-key", 1), true);
  assert.equal(await login.limit("test-key", 1), false);
  const code = "e".repeat(64);
  const verifier = "f".repeat(64);
  const firstSession = "a".repeat(64);
  const email = "trial@example.test";
  await login.put(code, email, await digest(verifier));
  assert.equal(await login.approve(code), email);

  // A failed session write rolls back the exchange and leaves the challenge redeemable.
  sql.exec(`CREATE TRIGGER fail_session BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'fixture'); END`);
  await assert.rejects(login.exchange(code, verifier, firstSession), /fixture/);
  assert.equal(await login.status(code), "approved");
  sql.exec("DROP TRIGGER fail_session");
  const results = await Promise.all([login.exchange(code, verifier, firstSession), login.exchange(code, verifier, "b".repeat(64))]);
  assert.deepEqual(results.filter(Boolean).map(result => result.email), [email]);
  const winningToken = results[0] ? firstSession : "b".repeat(64);
  assert.equal(await login.status(code), "unavailable");
  assert.equal(sql.prepare("SELECT count(*) AS count FROM sessions").get().count, 1);
  assert.equal(sql.prepare("SELECT trial_started_at FROM accounts WHERE email = ?").get(email).trial_started_at, start);

  now += 5 * 86_400_000;
  const secondCode = "d".repeat(64);
  const secondSession = "c".repeat(64);
  await login.put(secondCode, email, await digest(verifier));
  assert.equal(await login.approve(secondCode), email);
  await login.exchange(secondCode, verifier, secondSession);
  const [first, second] = await Promise.all([store.accessByToken(winningToken), store.accessByToken(secondSession)]);
  assert.equal(first.trialEndsAt, start + 15 * 86_400_000);
  assert.equal(first.trialEndsAt, second.trialEndsAt);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM accounts").get().count, 1);
  assert.equal(sql.prepare("SELECT count(*) AS count FROM sessions").get().count, 2);
  assert.notEqual(sql.prepare("SELECT token_hash FROM sessions LIMIT 1").get().token_hash, winningToken);
});

test("device verification and billing pages render branded CSP-safe HTML documents", async t => {
  const { digest } = await import("../src/device-login.js");
  let now = Date.UTC(2026, 11, 7);
  const requests = [];
  const store = d1Store(t, () => now);
  const app = createApp(store, {
    now: () => now,
    apiBasePath: "/api",
    emailSender: async (message) => { requests.push(message); },
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const assertBrandedHTML = async (response, expectedStatus) => {
    assert.equal(response.status, expectedStatus);
    assert.match(response.headers.get("content-type"), /^text\/html/);
    assert.equal(
      response.headers.get("content-security-policy"),
      "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'",
    );
    const body = await response.text();
    assert.match(body, /^<!doctype html>\s*<html lang="en">/i);
    assert.match(body, /<meta name="viewport" content="width=device-width, initial-scale=1"/);
    assert.match(body, /<svg\b[^>]*viewBox="0 0 32 32"/);
    assert.doesNotMatch(body, /<link\s+rel="stylesheet"/i);
    assert.doesNotMatch(body, /href="https:\/\/officeresume\.com/i);
    return body;
  };

  // Invalid device verification code (400)
  const invalidBody = await assertBrandedHTML(
    await app(new Request("https://officeresume.com/auth/device/verify?code=invalid")),
    400,
  );
  assert.match(invalidBody, /href="\/"/);

  // Start device sign-in and verify GET + POST (200)
  const verifier = "a".repeat(64);
  const start = await app(new Request("https://officeresume.com/auth/device/start", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email: "brand@example.test", challenge: await digest(verifier) }),
  }));
  assert.equal(start.status, 202);
  const code = new URL(requests.at(-1).verifyURL).searchParams.get("code");

  const getBody = await assertBrandedHTML(
    await app(new Request(`https://officeresume.com/auth/device/verify?code=${code}`)),
    200,
  );
  assert.match(getBody, /action="\/api\/auth\/device\/verify"/);
  assert.match(getBody, /href="\/privacy"/);

  const postBody = await assertBrandedHTML(
    await app(new Request("https://officeresume.com/auth/device/verify", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ code }).toString(),
    })),
    200,
  );
  assert.match(postBody, /<h1>Open Office Resume to finish<\/h1>/);
  assert.match(postBody, /office-resume:\/\/account\/complete\?code=/);
  assert.match(postBody, /the sign-in link from your email/i);
  assert.doesNotMatch(postBody, /finish signing in automatically/i);

  // Reopening the email link on the Mac after confirming on another device goes straight to Open Office Resume.
  const confirmedGetBody = await assertBrandedHTML(
    await app(new Request(`https://officeresume.com/auth/device/verify?code=${code}`)),
    200,
  );
  assert.match(confirmedGetBody, /office-resume:\/\/account\/complete\?code=/);
  assert.doesNotMatch(confirmedGetBody, /<form\b/i);

  // Expired verification link (401)
  now += 20 * 60_000;
  const expiredBody = await assertBrandedHTML(
    await app(new Request("https://officeresume.com/auth/device/verify", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ code }).toString(),
    })),
    401,
  );
  assert.match(expiredBody, /href="\/"/);

  // Brand page helper escapes plain-text title, eyebrow, and heading and handles nullish values.
  const { renderBrandPage } = await import("../src/brand-page.js");
  const escaped = renderBrandPage({
    title: 'Alert <script>"test"</script>',
    eyebrow: "A & B",
    heading: "Plan <1>",
    bodyHTML: "<p>Safe</p>",
  });
  assert.match(escaped, /<title>Alert &lt;script&gt;&quot;test&quot;&lt;\/script&gt;<\/title>/);
  assert.match(escaped, /<span class="eyebrow">A &amp; B<\/span>/);
  assert.match(escaped, /<h1>Plan &lt;1&gt;<\/h1>/);

  const nullish = renderBrandPage({
    title: undefined,
    eyebrow: null,
    heading: undefined,
    bodyHTML: "<p>Safe</p>",
  });
  assert.match(nullish, /<title>Office Resume<\/title>/);
  assert.doesNotMatch(nullish, /undefined|null/);
  assert.doesNotMatch(nullish, /class="eyebrow"/);

  // Billing failure, pricing & success pages
  const failureBody = await assertBrandedHTML(
    await app(new Request("https://officeresume.com/billing/pricing?entry=bad-token")),
    401,
  );
  assert.match(failureBody, /<span class="eyebrow">Account &amp; billing<\/span>/);
  assert.match(failureBody, /href="office-resume:\/\/account\/complete\?action=billingRefresh">Open Office Resume<\/a>/);

  await verifiedSession(store, "brand@example.test");
  const entry = await store.createBillingEntry("brand@example.test");
  await assertBrandedHTML(
    await app(new Request(`https://officeresume.com/billing/pricing?entry=${entry}`)),
    200,
  );
  await assertBrandedHTML(
    await app(new Request("https://officeresume.com/billing/checkout/success")),
    200,
  );
});
