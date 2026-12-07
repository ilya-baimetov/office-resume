import test from "node:test";
import assert from "node:assert/strict";

import { createApp, D1KVEntitlementStore, InMemoryEntitlementStore } from "../src/billing.js";

function hex(buffer) {
  const bytes = new Uint8Array(buffer);
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function stripeSignature(secret, timestamp, payload) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );

  const signedPayload = `${timestamp}.${payload}`;
  const digest = await crypto.subtle.sign("HMAC", key, encoder.encode(signedPayload));
  return hex(digest);
}

function createMagicLinkApp(store, options = {}) {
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

async function signInWithMagicLink(app, sent, email, options = {}) {
  const linkResponse = await app(new Request("https://example.com/auth/request-link", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email }),
  }));
  const linkBody = await linkResponse.json();

  assert.equal(linkResponse.status, 202);
  assert.equal(linkBody.ok, true);
  assert.equal("debugToken" in linkBody, false);
  assert.ok(sent.length > 0);

  const verifyURL = sent[sent.length - 1].verifyURL;
  const verifyResponse = await app(new Request(backendRequestURL(verifyURL, options)));
  assert.equal(verifyResponse.status, 302);
  const location = verifyResponse.headers.get("location");
  const callbackURL = new URL(location);
  const verifyBody = {
    ok: true,
    sessionToken: callbackURL.searchParams.get("sessionToken"),
    email: callbackURL.searchParams.get("email"),
  };
  return { linkBody, verifyBody, location };
}

test("request-link sends email and does not expose the raw token", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store);

  const response = await app(new Request("https://example.com/auth/request-link", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email: "debug@example.com" }),
  }));

  assert.equal(response.status, 202);
  const body = await response.json();
  assert.equal(body.ok, true);
  assert.equal("debugToken" in body, false);
  assert.equal(sent.length, 1);
  assert.match(sent[0].verifyURL, /\/auth\/verify\?token=/);
});

test("device sign-in calls Resend with the Workers fetch receiver", async (t) => {
  const email = "customer@example.test";
  const from = "Office Resume <no-reply@notify.officeresume.com>";
  const send = t.mock.method(globalThis, "fetch", async function (url, request) {
    assert.equal(this, globalThis);
    assert.equal(url, "https://api.resend.com/emails");
    assert.equal(request.headers.authorization, "Bearer re_test_fixture");
    const message = JSON.parse(request.body);
    assert.equal(message.from, from);
    assert.deepEqual(message.to, [email]);
    assert.match(message.html, /https:\/\/officeresume\.com\/api\/auth\/device\/verify\?code=[a-f0-9]{64}/);
    return Response.json({ id: "message_fixture" });
  });
  const app = createApp(new InMemoryEntitlementStore(), {
    apiBasePath: "/api",
    env: { RESEND_API_KEY: "re_test_fixture", RESEND_FROM_EMAIL: from },
  });

  const response = await app(new Request("https://officeresume.com/auth/device/start", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email, challenge: "0".repeat(64) }),
  }));

  assert.equal(response.status, 202);
  assert.deepEqual(await response.json(), { ok: true });
  assert.equal(send.mock.callCount(), 1);
});

test("api base path prefixes generated auth and billing URLs", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store, {
    apiBasePath: "/api",
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "prefixed@example.com", {
    apiBasePath: "/api",
  });
  assert.match(sent[0].verifyURL, /^https:\/\/example\.com\/api\/auth\/verify\?token=/);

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
  assert.match(pricingBody, /action="\/api\/billing\/checkout"/);

  await store.markBillingEntryUsed(entryToken);
  const cancelResponse = await app(new Request(`https://example.com/billing/checkout/cancel?entry=${entryToken}`));
  assert.equal(cancelResponse.status, 302);
  assert.match(cancelResponse.headers.get("location"), /^https:\/\/example\.com\/api\/billing\/pricing\?entry=/);
});

test("auth flow returns a persistent 30-day trial window", async () => {
  let now = Date.UTC(2026, 0, 1);
  const store = new InMemoryEntitlementStore(() => now);
  const { app, sent } = createMagicLinkApp(store, { now: () => now });

  const { verifyBody } = await signInWithMagicLink(app, sent, "user@example.com");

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

  now += 25 * 24 * 60 * 60 * 1000;
  entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  entitlement = await entitlementResponse.json();
  assert.equal(entitlement.isActive, false);
  assert.equal(entitlement.plan, "none");
  assert.equal(entitlement.trialEndsAt, originalTrialEndsAt);
});

test("free pass email bypasses billing checks only after verified auth", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store, {
    freePassEmails: "vip@example.com",
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "vip@example.com");

  const entitlementResponse = await app(new Request("https://example.com/entitlements/current", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));
  const entitlement = await entitlementResponse.json();

  assert.equal(entitlement.isActive, true);
  assert.equal(entitlement.plan, "yearly");
  assert.equal(entitlement.freePass, true);
});

test("billing entry requires a valid session and returns a pricing page URL for signed-in non-paid users", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const unauthorizedResponse = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
  }));
  assert.equal(unauthorizedResponse.status, 401);

  const { verifyBody } = await signInWithMagicLink(app, sent, "billable@example.com");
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

test("billing entry returns no action for free-pass users", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store, {
    freePassEmails: "vip@example.com",
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "vip@example.com");
  const response = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));

  assert.equal(response.status, 204);
});

test("pricing page requires a valid entry token and renders both plans", async () => {
  const store = new InMemoryEntitlementStore();
  const entryToken = await store.createBillingEntry("pricing@example.com");
  const app = createApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_test",
  });

  const response = await app(new Request(`https://example.com/billing/pricing?entry=${entryToken}`));
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.match(body, /Continue with Monthly/);
  assert.match(body, /Continue with Yearly/);

  const invalidResponse = await app(new Request("https://example.com/billing/pricing?entry=bad-token"));
  assert.equal(invalidResponse.status, 401);
});

test("checkout endpoint rejects invalid or expired billing entries", async () => {
  const store = new InMemoryEntitlementStore();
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

test("checkout endpoint creates a checkout session with verified email and immediate paid billing", async () => {
  let now = Date.UTC(2026, 0, 1);
  const store = new InMemoryEntitlementStore(() => now);
  const captured = [];
  const { app, sent } = createMagicLinkApp(store, {
    now: () => now,
    checkoutSessionFactory: async (payload) => {
      captured.push(payload);
      return "https://checkout.stripe.com/pay/cs_test_123";
    },
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "trialing@example.com");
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

test("checkout endpoint stays paid near the end of the no-card trial", async () => {
  let now = Date.UTC(2026, 0, 1);
  const store = new InMemoryEntitlementStore(() => now);
  const captured = [];
  const { app, sent } = createMagicLinkApp(store, {
    now: () => now,
    checkoutSessionFactory: async (payload) => {
      captured.push(payload);
      return "https://checkout.stripe.com/pay/cs_short_trial";
    },
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "almostdone@example.com");
  now += 29.5 * 24 * 60 * 60 * 1000;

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

test("checkout success page deep-links back into the app", async () => {
  const store = new InMemoryEntitlementStore();
  const app = createApp(store, {
    callbackScheme: "officeresume-direct",
    callbackHost: "auth",
    callbackPath: "/complete",
  });

  const response = await app(new Request("https://example.com/billing/checkout/success"));
  assert.equal(response.status, 200);
  const body = await response.text();
  assert.match(body, /office-resume:\/\/account\/complete\?action=billingRefresh/);
});

test("the capped annual offer uses the regular renewal price and cannot fall through to a full-price charge", async () => {
  const now = () => Date.UTC(2026, 11, 7);
  const store = new InMemoryEntitlementStore(now);
  const email = "new-buyer@example.test";
  const origin = "https://example.test";
  const coupon = { id: "launch", amount_off: 4000, currency: "usd", duration: "once",
    max_redemptions: 100, times_redeemed: 99, valid: true };
  const posted = [];
  let stripeRejects = false;
  const app = createApp(store, { now, stripeSecretKey: "fixture-only", stripePriceMonthly: "price_monthly",
    stripePriceYearly: "price_yearly", stripeAnnualIntroCoupon: "launch",
    fetchImpl: async (url, init) => {
      if (url.endsWith("/coupons/launch")) return Response.json(coupon);
      assert.equal(url, "https://api.stripe.com/v1/checkout/sessions");
      posted.push(new URLSearchParams(init.body));
      if (stripeRejects) return Response.json({}, { status: 400 });
      return Response.json({ url: "https://checkout.stripe.com/pay/cs_test", amount_subtotal: 5000,
        amount_total: 1000, currency: "usd" });
    },
  });
  const post = (entry, plan = "yearly") => app(new Request(origin + "/billing/checkout", {
    method: "POST", body: new URLSearchParams({ entry, plan, offer: "intro" }),
  }));
  const pricing = entry => app(new Request(`${origin}/billing/pricing?entry=${entry}`));
  const first = await store.createBillingEntry(email);
  assert.match(await (await pricing(first)).text(), /\$10 USD.*first year/s);
  assert.equal((await post(first, "monthly")).status, 400);
  assert.equal((await post(first)).status, 303);
  assert.equal(posted[0].get("line_items[0][price]"), "price_yearly");
  assert.equal(posted[0].get("discounts[0][coupon]"), "launch");
  assert.equal(posted[0].has("subscription_data[trial_period_days]"), false);

  const second = await store.createBillingEntry(email);
  stripeRejects = true;
  assert.equal((await post(second)).status, 503);
  assert.equal(posted.length, 2);
  assert.equal(posted[1].get("discounts[0][coupon]"), "launch");

  coupon.times_redeemed = 100;
  const third = await store.createBillingEntry(email);
  assert.doesNotMatch(await (await pricing(third)).text(), /\$10 USD/);
  assert.equal((await post(third)).status, 409);
  assert.equal(posted.length, 2);
  assert.deepEqual(await (await app(new Request(origin + "/billing/intro-offer"))).json(), { available: false });
});

test("checkout cancel route redirects back to pricing with a fresh token and cancel state", async () => {
  const store = new InMemoryEntitlementStore();
  const app = createApp(store, {
    checkoutSessionFactory: async () => "https://checkout.stripe.com/pay/cs_cancel",
  });

  const originalEntry = await store.createBillingEntry("cancel@example.com");
  await store.markBillingEntryUsed(originalEntry);

  const response = await app(new Request(`https://example.com/billing/checkout/cancel?entry=${originalEntry}`));
  assert.equal(response.status, 302);
  const location = response.headers.get("location");
  assert.match(location, /^https:\/\/example\.com\/billing\/pricing\?entry=/);
  assert.match(location, /cancelled=1/);
  assert.ok(!location.includes(originalEntry));
});

test("paid users receive a manage-subscription billing action backed by the portal", async () => {
  const store = new InMemoryEntitlementStore();
  await store.upsertSubscription("paid@example.com", {
    status: "active",
    plan: "monthly",
    validUntil: new Date(Date.UTC(2026, 0, 20)).toISOString(),
    customerID: "cus_paid_123",
  });

  const { app, sent } = createMagicLinkApp(store, {
    billingPortalFactory: async () => "https://billing.stripe.com/session/test_portal",
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "paid@example.com");
  const response = await app(new Request("https://example.com/billing/entry", {
    method: "GET",
    headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
  }));

  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.kind, "manageSubscription");
  assert.equal(body.title, "Manage Subscription");
  assert.equal(body.url, "https://billing.stripe.com/session/test_portal");
});

test("stripe webhook rejects invalid signatures when secret is configured", async () => {
  const store = new InMemoryEntitlementStore();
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

test("stripe webhook accepts valid signatures and updates entitlement", async () => {
  const fixedNow = Date.now();
  const store = new InMemoryEntitlementStore(() => fixedNow);
  const webhookSecret = "whsec_test_valid";
  const { app, sent } = createMagicLinkApp(store, {
    stripeWebhookSecret: webhookSecret,
    now: () => fixedNow,
  });

  const { verifyBody } = await signInWithMagicLink(app, sent, "sig@example.com");

  const nowUnix = Math.floor(fixedNow / 1000);
  const payload = JSON.stringify({
    type: "customer.subscription.updated",
    data: {
      object: {
        metadata: { email: "sig@example.com" },
        customer: "cus_123",
        status: "active",
        items: {
          data: [
            {
              price: {
                recurring: {
                  interval: "year",
                },
              },
            },
          ],
        },
        current_period_end: nowUnix + 30 * 24 * 60 * 60,
      },
    },
  });

  const signature = await stripeSignature(webhookSecret, nowUnix, payload);
  const webhookResponse = await app(
    new Request("https://example.com/webhooks/stripe", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "stripe-signature": `t=${nowUnix},v1=${signature}`,
      },
      body: payload,
    }),
  );
  assert.equal(webhookResponse.status, 200);

  const entitlementResponse = await app(
    new Request("https://example.com/entitlements/current", {
      method: "GET",
      headers: { authorization: `Bearer ${verifyBody.sessionToken}` },
    }),
  );
  const entitlement = await entitlementResponse.json();

  assert.equal(entitlement.isActive, true);
  assert.equal(entitlement.plan, "yearly");
  assert.ok(entitlement.validUntil);
});

test("magic link verify endpoint redirects to app callback URL", async () => {
  const store = new InMemoryEntitlementStore();
  const { app, sent } = createMagicLinkApp(store, {
    callbackScheme: "officeresume-direct",
    callbackHost: "auth",
    callbackPath: "/complete",
  });

  const { location } = await signInWithMagicLink(app, sent, "callback@example.com");
  assert.match(location, /^officeresume-direct:\/\/auth\/complete\?/);
  assert.match(location, /sessionToken=/);
  assert.match(location, /email=callback%40example.com/);
});

test("d1 schema bootstrap executes individual create table statements", async () => {
  const executed = [];
  const d1 = {
    async exec(statement) {
      executed.push(String(statement).trim());
    },
    prepare() {
      return {
        bind() {
          return {
            async run() {
              return { success: true };
            },
          };
        },
      };
    },
  };

  const store = new D1KVEntitlementStore({ d1 });
  await store.createMagicLink("d1@example.com");

  assert.equal(executed.length, 7);
  assert.match(executed[0], /^CREATE TABLE IF NOT EXISTS magic_links/);
  assert.match(executed[4], /^CREATE TABLE IF NOT EXISTS billing_entries/);
});

test("device sign-in requires both email approval and the original device verifier; trial lasts exactly 30 days", async () => {
  const { digest } = await import("../src/device-login.js");
  let now = Date.UTC(2026, 8, 1);
  const start = now;
  const requests = [];
  const app = createApp(new InMemoryEntitlementStore(() => now), {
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
    assert.equal((await post("/auth/device/exchange", { code, verifier: "2".repeat(64) })).status, 401);
    const approved = await post("/auth/device/exchange", { code, verifier });
    assert.equal(approved.status, 200);
    assert.equal((await post("/auth/device/exchange", { code, verifier })).status, 401, "Code is single-use");
    return (await approved.json()).sessionToken;
  };
  const first = await signIn();
  const expires = start + 30 * 24 * 60 * 60_000;
  assert.equal((await trial(first)).trialEndsAt, new Date(expires).toISOString());
  now = expires - 1;
  assert.equal((await trial(first)).isActive, true);
  now = expires;
  const later = await signIn();
  assert.equal((await trial(later)).isActive, false);
  assert.equal((await trial(later)).trialEndsAt, new Date(expires).toISOString());
});

test("paid checkout form sends no Stripe trial fields and picks the server's selected USD price", async () => {
  const now = Date.UTC(2026, 8, 1);
  const store = new InMemoryEntitlementStore(() => now);
  let StripeBody;
  const { app, sent } = createMagicLinkApp(store, {
    now: () => now,
    stripeSecretKey: "test-fixture",
    stripePriceMonthly: "price_monthly",
    stripePriceYearly: "price_yearly",
    fetchImpl: async (url, request) => {
      assert.equal(url, "https://api.stripe.com/v1/checkout/sessions");
      StripeBody = new URLSearchParams(request.body);
      return Response.json({ url: "https://checkout.stripe.com/pay/cs_test" });
    },
  });
  const { verifyBody } = await signInWithMagicLink(app, sent, "person@example.test");
  const entry = await store.createBillingEntry("person@example.test");
  const response = await app(new Request("https://example.com/billing/checkout", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", authorization: "Bearer " + verifyBody.sessionToken },
    body: new URLSearchParams({ entry, plan: "yearly" }),
  }));
  assert.equal(response.status, 303);
  assert.equal(StripeBody.get("mode"), "subscription");
  assert.equal(StripeBody.get("line_items[0][price]"), "price_yearly");
  assert.equal(StripeBody.get("customer_email"), "person@example.test");
  assert.equal(Array.from(StripeBody.keys()).some(k => k.includes("trial")), false);
});

test("a signed cancellation ends paid access after the free trial", async () => {
  let now = Date.UTC(2026, 8, 1);
  const secret = "test-fixture-secret";
  const store = new InMemoryEntitlementStore(() => now);
  const { app, sent } = createMagicLinkApp(store, { stripeWebhookSecret: secret, now: () => now,
    stripePriceMonthly: "price_fixture", stripePriceYearly: "price_fixture_annual" });
  const email = "subscriber@example.test";
  const { verifyBody } = await signInWithMagicLink(app, sent, email);
  now += 31 * 24 * 60 * 60_000;
  const check = () => app(new Request("https://example.com/entitlements/current",
    { headers: { authorization: "Bearer " + verifyBody.sessionToken } })).then(r => r.json());
  const emit = async (type, status, price = "price_fixture") => {
    const stamp = Math.floor(now / 1000);
    const payload = JSON.stringify({ type, data: { object: { status, customer: "cus_fixture",
      metadata: { email }, items: { data: [{ current_period_end: stamp + 3600,
        price: { id: price, recurring: { interval: "month" } } }] } } } });
    const signature = await stripeSignature(secret, stamp, payload);
    return app(new Request("https://example.com/webhooks/stripe",
      { method: "POST", headers: { "stripe-signature": `t=${stamp},v1=${signature}` }, body: payload }));
  };
  assert.equal((await check()).isActive, false);
  assert.equal((await emit("customer.subscription.created", "active", "price_unrelated")).status, 200);
  assert.equal((await check()).isActive, false);
  assert.equal((await emit("customer.subscription.created", "active")).status, 200);
  assert.equal((await check()).isActive, true);
  assert.equal((await emit("customer.subscription.deleted", "canceled")).status, 200);
  assert.equal((await check()).isActive, false);
});

test("webhook fails closed when its Stripe signing secret has not been configured", async () => {
  const app = createApp(new InMemoryEntitlementStore());
  const response = await app(new Request("https://example.com/webhooks/stripe", {
    method: "POST", body: JSON.stringify({ type: "customer.subscription.updated" }),
  }));
  assert.equal(response.status, 401);
});

test("D1 SQL consumes approved sign-in codes once and preserves the original trial clock", async () => {
  const { DatabaseSync } = await import("node:sqlite");
  const { DeviceLoginStore, digest } = await import("../src/device-login.js");
  const sql = new DatabaseSync(":memory:");
  const db = {
    exec: async statement => sql.exec(statement),
    prepare: statement => ({
      bind: (...args) => ({
        first: async () => sql.prepare(statement).get(...args) ?? null,
        run: async () => sql.prepare(statement).run(...args),
      }),
    }),
    batch: async statements => Promise.all(statements.map(statement => statement.run())),
  };
  const start = Date.UTC(2026, 8, 1);
  let now = start;
  const store = new D1KVEntitlementStore({ d1: db, now: () => now });
  const login = new DeviceLoginStore(db, () => now);
  await Promise.all([store.ensureSchema(), store.ensureSchema()]);
  assert.equal(await login.limit("test-key", 1), true);
  assert.equal(await login.limit("test-key", 1), false);
  const token = "e".repeat(64);
  const verifier = "f".repeat(64);
  const email = "trial@example.test";
  await login.put(token, email, await digest(verifier));
  assert.equal(await login.approve(token), true);
  const results = await Promise.all([login.redeem(token, verifier), login.redeem(token, verifier)]);
  assert.deepEqual(results.filter(Boolean), [email]);
  assert.equal(await store.ensureTrialStart(email), start);
  now += 31 * 86400_000;
  assert.equal(await store.ensureTrialStart(email), start);
  assert.equal(await login.redeem(token, verifier), undefined);
  sql.close();
});
