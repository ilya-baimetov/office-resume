import { jsonResponse, timingSafeEqual } from "./http.js";
import { logFailure } from "./operations.js";

function hex(buffer) {
  const bytes = new Uint8Array(buffer);
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function parseStripeSignature(headerValue) {
  const components = String(headerValue ?? "")
    .split(",")
    .map((part) => part.trim())
    .filter(Boolean);

  const parsed = { timestamp: null, signatures: [] };
  for (const component of components) {
    const [key, value] = component.split("=", 2);
    if (key === "t" && value) {
      parsed.timestamp = Number.parseInt(value, 10);
    } else if (key === "v1" && value) {
      parsed.signatures.push(value);
    }
  }

  return parsed;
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

  const body = `${timestamp}.${payload}`;
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(body));
  return hex(signature);
}

async function verifyStripeWebhook(request, payload, options) {
  const secret = options.stripeWebhookSecret;
  if (!secret) {
    return false;
  }

  const toleranceSeconds = options.webhookToleranceSeconds ?? 300;
  const nowMillis = options.nowMillis();
  const signatureHeader = request.headers.get("stripe-signature");
  const parsed = parseStripeSignature(signatureHeader);

  if (!Number.isFinite(parsed.timestamp) || parsed.signatures.length === 0) {
    return false;
  }

  const timestampMillis = parsed.timestamp * 1000;
  if (Math.abs(nowMillis - timestampMillis) > toleranceSeconds * 1000) {
    return false;
  }

  const expected = await stripeSignature(secret, parsed.timestamp, payload);
  return parsed.signatures.some((candidate) => timingSafeEqual(candidate, expected));
}

export async function createStripeBillingPortalURL({ customerID, options }) {
  if (typeof options.billingPortalFactory === "function") {
    return options.billingPortalFactory(customerID);
  }

  const stripeSecretKey = String(options.stripeSecretKey ?? "").trim();
  const returnURL = String(options.stripeBillingReturnURL ?? "").trim();
  if (!stripeSecretKey || !returnURL) {
    return null;
  }

  const body = new URLSearchParams();
  body.set("customer", customerID);
  body.set("return_url", returnURL);

  if (options.stripePortalConfiguration) body.set("configuration", options.stripePortalConfiguration);

  const response = await options.fetchImpl("https://api.stripe.com/v1/billing_portal/sessions", {
    method: "POST", redirect: "manual", signal: AbortSignal.timeout(10000),
    headers: {
      authorization: `Bearer ${stripeSecretKey}`,
      "content-type": "application/x-www-form-urlencoded",
    },
    body: body.toString(),
  });

  if (!response.ok) {
    throw new Error(`Stripe billing portal request failed with status ${response.status}`);
  }

  const payload = await response.json();
  return typeof payload?.url === "string" ? payload.url : null;
}


const checkoutEvents = new Set([
  "checkout.session.completed", "checkout.session.expired",
  "checkout.session.async_payment_succeeded", "checkout.session.async_payment_failed",
]);
const adjustments = new Set(["charge.refunded", "charge.dispute.created", "charge.dispute.updated", "charge.dispute.closed"]);

export async function handleStripeWebhook(request, launch, options, env) {
  const payload = await request.text();
  if (!await verifyStripeWebhook(request, payload, options)) {
    return jsonResponse({ error: "invalid stripe signature" }, 401);
  }

  let event;
  try { event = JSON.parse(payload); }
  catch { return jsonResponse({ error: "invalid webhook payload" }, 400); }
  if (typeof event?.type !== "string") return jsonResponse({ error: "invalid webhook payload" }, 400);
  if (env.STRIPE_TEST_MODE_ONLY === "true" && event.livemode !== false) {
    return jsonResponse({ error: "Test-mode Stripe events required." }, 400);
  }

  const subscription = event.type.startsWith("customer.subscription.");
  if (!checkoutEvents.has(event.type) && !adjustments.has(event.type) && !subscription) {
    return jsonResponse({ received: true });
  }
  const db = launch.db;
  const stripeEvent = typeof event.id === "string" && /^evt_[A-Za-z0-9_]{1,128}$/.test(event.id) ? event.id : null;
  const now = options.nowMillis();
  const claimUntil = now + 120_000;
  let claimed = false;
  try {
    if (stripeEvent) {
      claimed = Boolean(await db.prepare(`INSERT INTO stripe_events (id, type, received_at, claim_until)
        VALUES (?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET claim_until = excluded.claim_until,
          attempts = stripe_events.attempts + 1
        WHERE completed_at IS NULL AND stripe_events.claim_until <= excluded.received_at RETURNING id`)
        .bind(stripeEvent, event.type, now, claimUntil).first());
      if (!claimed) {
        const record = await db.prepare("SELECT completed_at FROM stripe_events WHERE id = ?").bind(stripeEvent).first();
        return record?.completed_at != null ? jsonResponse({ received: true })
          : jsonResponse({ error: "Payment verification is in progress." }, 503);
      }
    }
    if (checkoutEvents.has(event.type)) await launch.webhook(event);
    else if (subscription) await launch.subscriptionWebhook(event.data?.object ?? {});
    else await launch.paymentAdjustment(event);

    if (claimed) await db.prepare("UPDATE stripe_events SET completed_at = ?, claim_until = 0 WHERE id = ? AND claim_until = ?")
      .bind(options.nowMillis(), stripeEvent, claimUntil).run();
    return jsonResponse({ received: true });
  } catch (error) {
    if (claimed) {
      try { await db.prepare("UPDATE stripe_events SET claim_until = 0 WHERE id = ? AND claim_until = ?").bind(stripeEvent, claimUntil).run(); }
      catch (releaseError) { logFailure("stripe.webhook_release", releaseError); }
    }
    logFailure("stripe.webhook", error, { eventType: event.type, ...(stripeEvent && { stripeEvent }) });
    return jsonResponse({ error: "Payment verification temporarily unavailable." }, 503);
  }
}
