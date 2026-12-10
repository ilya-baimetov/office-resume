import assert from "node:assert/strict";
import { createHash, createHmac } from "node:crypto";
import { readFileSync, readdirSync } from "node:fs";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { convertV4MiniflareOptions, Miniflare, Response } from "miniflare";
import { unstable_splitSqlQuery } from "wrangler";
import officeWorker from "../worker.js";

const origin = "https://officeresume.test";
const email = "worker-smoke@example.test";
const webhookSecret = "mock-stripe-webhook";
const config = JSON.parse(readFileSync(new URL("../wrangler.jsonc", import.meta.url), "utf8"));

test("the Worker signs in, records a lifetime payment once, and reads the entitlement through D1", async t => {
  let code;
  let checkout;
  let charge;
  let disputeReadDenied = false;
  const root = new URL("../", import.meta.url);
  const sources = readdirSync(new URL("src/", root)).filter(name => name.endsWith(".js")).map(name => "src/" + name);
  const backoffice = readdirSync(new URL("src/backoffice/", root)).filter(name => name.endsWith(".js")).map(name => "src/backoffice/" + name);
  let receivedChange;
  const changes = [];
  const signInChange = new Promise(resolve => { receivedChange = resolve; });
  const destination = "https://reporting.example.test/changes";
  const worker = new Miniflare(convertV4MiniflareOptions({
    rootPath: fileURLToPath(root),
    modules: [config.main, ...sources, ...backoffice].map(name => ({
      type: "ESModule", path: fileURLToPath(new URL(name, root)), contents: readFileSync(new URL(name, root), "utf8"),
    })),
    compatibilityDate: config.compatibility_date,
    compatibilityFlags: config.compatibility_flags ?? [],
    d1Databases: { ENTITLEMENTS_DB: "worker-smoke" },
    bindings: {
      SITE_ORIGIN: origin,
      BACKOFFICE_WEBHOOK_URL: destination,
      BACKOFFICE_WEBHOOK_TOKEN: "mock-notification",
      RESEND_API_KEY: "mock-resend",
      RESEND_FROM_EMAIL: "sign-in@example.test",
      STRIPE_SECRET_KEY: "sk_test_worker_smoke",
      STRIPE_TEST_MODE_ONLY: "true",
      STRIPE_WEBHOOK_SECRET: webhookSecret,
      STRIPE_LAUNCH_PRICE_MONTHLY: "price_monthly",
      STRIPE_LAUNCH_COUPON_MONTHLY: "coupon_monthly",
      STRIPE_LAUNCH_PRICE_YEARLY: "price_yearly",
      STRIPE_LAUNCH_COUPON_YEARLY: "coupon_yearly",
      STRIPE_LAUNCH_PRICE_LIFETIME: "price_lifetime",
      STRIPE_LAUNCH_COUPON_LIFETIME: "coupon_lifetime",
    },
    async outboundService(request) {
      const url = new URL(request.url);
      if (url.href === destination) {
        assert.equal(request.headers.get("Authorization"), "Bearer mock-notification");
        const event = await request.json();
        changes.push(event);
        assert.equal(event.type, "records.changed");
        assert.equal(event.version, 1);
        assert.ok(!JSON.stringify(event).includes(email));
        if (event.tables.includes("accounts")) receivedChange(event);
        return new Response(null, { status: 202 });
      }
      if (url.href === "https://api.resend.com/emails") {
        const message = await request.json();
        assert.deepEqual(message.to, [email]);
        code = /[?&]code=([a-f0-9]{64})/.exec(message.html)?.[1];
        return Response.json({ id: "dc564651-34c7-451b-9c36-431245a66811" });
      }
      if (url.origin !== "https://api.stripe.com") throw new Error("Unexpected outbound origin");
      const catalog = { monthly: [299, 200, "month"], yearly: [1999, 1000, "year"], lifetime: [2999, 1000, null] };
      const price = /^\/v1\/prices\/price_(monthly|yearly|lifetime)$/.exec(url.pathname)?.[1];
      if (price) {
        const [amount, , interval] = catalog[price];
        return Response.json({ id: "price_" + price, livemode: false, active: true, currency: "usd", unit_amount: amount,
          type: interval ? "recurring" : "one_time",
          recurring: interval && { interval, interval_count: 1, usage_type: "licensed" } });
      }
      const coupon = /^\/v1\/coupons\/coupon_(monthly|yearly|lifetime)$/.exec(url.pathname)?.[1];
      if (coupon) return Response.json({ id: "coupon_" + coupon, livemode: false, valid: coupon !== "lifetime",
        currency: "usd", amount_off: catalog[coupon][1], max_redemptions: 100, times_redeemed: 0,
        duration: coupon === "monthly" ? "repeating" : "once", duration_in_months: coupon === "monthly" ? 12 : null });
      if (request.method === "GET" && ["/v1/checkout/sessions", "/v1/subscriptions", "/v1/payment_intents", "/v1/disputes"].includes(url.pathname)) {
        if (disputeReadDenied && url.pathname === "/v1/disputes") {
          return Response.json({ error: { message: "provider-only detail" } }, { status: 403 });
        }
        return Response.json({ object: "list", data: [] });
      }
      if (url.pathname === "/v1/checkout/sessions" && request.method === "POST") {
        const fields = new URLSearchParams(await request.text());
        assert.equal(fields.get("customer_email"), email);
        assert.equal(fields.get("line_items[0][price]"), "price_lifetime");
        checkout = {
          id: "cs_test_worker", status: "open", payment_status: "unpaid", currency: "usd",
          amount_subtotal: 2999, amount_total: 2999, mode: "payment", payment_intent: "pi_test_worker",
          url: "https://checkout.stripe.com/mock", created: Math.floor(Date.now() / 1000) - 60,
          metadata: { office_resume_checkout: fields.get("metadata[office_resume_checkout]") },
          client_reference_id: fields.get("client_reference_id"),
          line_items: { data: [{ quantity: 1, price: { id: "price_lifetime" } }] },
        };
        return Response.json(checkout);
      }
      if (url.pathname === "/v1/checkout/sessions/cs_test_worker") return Response.json(checkout);
      if (url.pathname === "/v1/payment_intents/pi_test_worker") {
        return Response.json({ id: checkout.payment_intent, status: "succeeded",
          metadata: checkout.metadata, latest_charge: charge });
      }
      throw new Error("Unexpected Stripe test request");
    },
  }));
  t.after(() => worker.dispose());
  const db = await worker.getD1Database("ENTITLEMENTS_DB");
  const migrations = new URL("../migrations/", import.meta.url);
  for (const name of readdirSync(migrations).filter(name => name.endsWith(".sql")).sort()) {
    const statements = unstable_splitSqlQuery(readFileSync(new URL(name, migrations), "utf8"));
    await db.batch(statements.map(sql => db.prepare(sql)));
  }
  assert.deepEqual((await db.prepare("PRAGMA foreign_key_check").all()).results, []);

  const call = (path, options) => worker.dispatchFetch(origin + path, { redirect: "manual", ...options });
  const post = (path, body) => call(path, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
  });
  assert.equal((await call("/admin/v1/summary")).status, 401);
  assert.equal((await call("/admin/")).status, 303);
  const verifier = "a".repeat(64);
  const challenge = createHash("sha256").update(verifier).digest("hex");
  assert.equal((await post("/api/auth/device/start", { email, challenge })).status, 202);
  assert.match(code, /^[a-f0-9]{64}$/);
  assert.equal((await call("/api/auth/device/verify?code=" + code)).status, 200);
  assert.equal((await post("/api/auth/device/exchange", { code, verifier })).status, 401);
  assert.equal((await post("/api/auth/device/verify", { code })).status, 200);
  const exchange = await post("/api/auth/device/exchange", { code, verifier });
  assert.equal(exchange.status, 200);
  const { sessionToken } = await exchange.json();
  assert.equal((await post("/api/auth/device/exchange", { code, verifier })).status, 401);
  const auth = { headers: { authorization: "Bearer " + sessionToken } };
  assert.equal((await (await call("/api/entitlements/current", auth)).json()).plan, "trial");

  const event = await Promise.race([
    signInChange,
    new Promise((_, reject) => AbortSignal.timeout(5000).addEventListener("abort", () => reject(new Error("No reporting webhook")), { once: true })),
  ]);
  assert.ok(event.tables.includes("accounts"));

  const handoff = await call("/api/billing/entry", auth);
  assert.equal(handoff.status, 200);
  const entry = new URL((await handoff.json()).url).searchParams.get("entry");
  const start = await call("/api/billing/checkout", {
    method: "POST", body: new URLSearchParams({ entry, plan: "lifetime" }),
    headers: { "content-type": "application/x-www-form-urlencoded" },
  });
  assert.equal(start.status, 303);
  const paid = checkout.created + 30;
  charge = {
    id: "ch_test_worker", payment_intent: checkout.payment_intent, created: paid, paid: true,
    captured: true, status: "succeeded", currency: "usd", amount_captured: 2999, amount_refunded: 0,
  };
  checkout = { ...checkout, status: "complete", payment_status: "paid" };
  const payload = JSON.stringify({ id: "evt_worker", type: "checkout.session.completed", livemode: false,
    created: paid + 20, data: { object: checkout } });
  const timestamp = Math.floor(Date.now() / 1000);
  const signature = createHmac("sha256", webhookSecret).update(timestamp + "." + payload).digest("hex");
  const deliver = () => call("/api/webhooks/stripe", { method: "POST", body: payload,
    headers: { "stripe-signature": `t=${timestamp},v1=${signature}` } });
  assert.equal((await deliver()).status, 200);
  assert.equal((await deliver()).status, 200);
  assert.equal((await (await call("/api/entitlements/current", auth)).json()).plan, "lifetime");
  assert.deepEqual((await db.prepare("SELECT paid_at FROM checkouts WHERE state = 'paid'").all()).results,
    [{ paid_at: paid * 1000 }]);

  const adminToken = "b".repeat(64);
  const buyer = await db.prepare("SELECT id FROM accounts WHERE email = ?").bind(email).first();
  const admin = await db.prepare("INSERT INTO accounts (email, created_at, is_admin) VALUES (?, ?, 1) RETURNING id")
    .bind("worker-admin@example.test", Date.now()).first();
  await db.prepare("INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at) VALUES (?, ?, 'admin', ?, ?)")
    .bind(createHash("sha256").update(adminToken).digest("hex"), admin.id, Date.now(), Date.now() + 300_000).run();
  const adminCall = (path, body, headers = {}) => call("/admin/v1" + path, {
    ...body !== undefined && { method: "POST", body: JSON.stringify(body) },
    headers: { origin, cookie: "__Host-office-resume-admin=" + adminToken, "Content-Type": "application/json", ...headers },
  });
  const command = (type, args) => adminCall("/commands", { commands: [{ type, args }] }, { "Idempotency-Key": type });
  const account = "/accounts/" + buyer.id;
  assert.equal((await call("/admin/accounts/recheck", { method: "POST" })).status, 404);
  assert.equal((await call("/admin/v1" + account + "/details")).status, 401);
  assert.equal((await call("/admin/v1/billing-check", { method: "POST" })).status, 401);
  assert.equal((await adminCall("/billing-check", {}, { origin: "https://other.test" })).status, 403);
  const adminHome = await call("/admin");
  assert.equal(adminHome.status, 303);
  assert.equal(adminHome.headers.get("Location"), "/admin/sign-in");
  const authedAdminHome = await call("/admin", { headers: { cookie: "__Host-office-resume-admin=" + adminToken } });
  assert.equal(authedAdminHome.status, 308);
  assert.equal(authedAdminHome.headers.get("Location"), "/admin/");
  assert.equal((await call("/admin/sign-in")).status, 200);
  assert.equal((await worker.dispatchFetch("https://office-resume.ilya-baimetov.workers.dev/admin", { redirect: "manual" })).status, 404);
  assert.equal((await worker.dispatchFetch("https://office-resume.ilya-baimetov.workers.dev/admin/v1/summary", { redirect: "manual" })).status, 404);
  const fakeAssets = { fetch: async () => new Response("Not found.", { status: 404 }) };
  assert.equal((await officeWorker.fetch(new Request(origin + "/backoffice/"), { ENTITLEMENTS_DB: db, SITE_ORIGIN: origin, ASSETS: fakeAssets })).status, 404);
  assert.equal((await officeWorker.fetch(new Request(origin + "/control-panel"), { ENTITLEMENTS_DB: db, SITE_ORIGIN: origin, ASSETS: fakeAssets })).status, 404);
  assert.equal((await officeWorker.fetch(new Request("https://staging.previews.officeresume.com/admin"), {
    ENTITLEMENTS_DB: db, SITE_ORIGIN: "https://staging.previews.officeresume.com", ADMIN_DISABLED: "true", ASSETS: fakeAssets,
  })).status, 404);
  assert.equal((await (await adminCall(account + "/details")).json()).access, "Lifetime");
  assert.equal((await (await adminCall(account + "/details")).json()).sessions.length, 1);
  const stripeCheck = await adminCall("/billing-check", {});
  assert.equal(stripeCheck.status, 200);
  assert.ok((await stripeCheck.json()).checks.some(check => check.detail === "Promotion unavailable"));
  disputeReadDenied = true;
  const blocked = await adminCall("/billing-check", {});
  assert.equal(blocked.status, 200);
  const checks = await blocked.json();
  assert.deepEqual(checks.checks.find(check => check.name === "Payment Disputes"),
    { name: "Payment Disputes", ok: false, detail: "Stripe HTTP 403" });
  assert.doesNotMatch(JSON.stringify(checks), /provider-only detail/);
  const deletion = await adminCall(account + "/deletion-preview");
  assert.equal(deletion.status, 200);
  assert.equal((await deletion.json()).receipts, 1);
  assert.equal((await (await call("/api/entitlements/current", auth)).json()).plan, "lifetime");
  charge.amount_refunded = charge.amount_captured;
  const recheckPath = account + "/stripe-recheck";
  const receipt = { checkout_id: checkout.metadata.office_resume_checkout };
  assert.equal((await adminCall(recheckPath, receipt, { origin: "https://other.test" })).status, 403);
  const repair = await adminCall(recheckPath, receipt);
  assert.equal(repair.status, 200);
  assert.deepEqual(await repair.json(), { checked: true });
  assert.equal((await (await call("/api/entitlements/current", auth)).json()).plan, "trial");
  assert.equal((await command("sessions.revoke_all", { account_id: buyer.id })).status, 200);
  assert.equal((await call("/api/entitlements/current", auth)).status, 401);

  const incidentID = "b4765840-b1df-4a83-8bbe-e1fa17f18141";
  assert.equal((await post("/api/support/incidents", { incidentID,
    report: { format: 2, appVersion: "0.5.0", appBuild: "60", macOS: "15.3.0", officeVersions: {}, events: [] },
  })).status, 201);
  const incident = await db.prepare("SELECT received_at, log_expires_at FROM incidents WHERE id = ?").bind(incidentID).first();
  assert.equal(incident.log_expires_at - incident.received_at, 30 * 86400_000);
  const incidentPath = "/incidents/" + incidentID;
  const detail = await adminCall(incidentPath + "/details");
  assert.equal(detail.status, 200);
  assert.equal((await detail.json()).log_available, 1);
  const log = await adminCall(incidentPath + "/log.txt");
  assert.equal(log.status, 200);
  assert.match(log.headers.get("Content-Disposition"), /attachment/);
  assert.equal((await call("/admin/incidents/" + incidentID)).status, 404);
  assert.equal((await command("incidents.resolve", { id: incidentID })).status, 200);
  assert.equal((await db.prepare("SELECT outcome FROM admin_audit_log WHERE operation = 'incidents.resolve'").first()).outcome, "applied");
  assert.equal((await command("complimentary.grant", { email })).status, 200);
  assert.equal((await db.prepare("SELECT complimentary_enabled FROM accounts WHERE id = ?").bind(buyer.id).first()).complimentary_enabled, 1);
  assert.equal((await command("complimentary.revoke", { email })).status, 200);
  assert.equal((await db.prepare("SELECT complimentary_enabled FROM accounts WHERE id = ?").bind(buyer.id).first()).complimentary_enabled, 0);

  const downloadID = crypto.randomUUID();
  await db.prepare("INSERT INTO downloads (id, downloaded_at) VALUES (?, ?)").bind(downloadID, Date.now()).run();
  assert.equal((await post("/api/downloads/installed", { downloadID })).status, 204);
  assert.ok((await db.prepare("SELECT installed_at FROM downloads WHERE id = ?").bind(downloadID).first()).installed_at);
  await db.prepare(`INSERT INTO checkouts (id, account_id, created_at, handoff_expires_at)
    VALUES ('expired-test-draft', ?, 0, 1)`).bind(buyer.id).run();
  await db.prepare("INSERT INTO limits (key, window_started_at, request_count, expires_at) VALUES ('expired-test-limit', 0, 1, 1)").run();
  const changesBeforeCleanup = changes.length;
  const scheduledNotifications = t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 202 }));
  await officeWorker.scheduled(null, { ENTITLEMENTS_DB: db, BACKOFFICE_WEBHOOK_URL: destination, BACKOFFICE_WEBHOOK_TOKEN: "test" });
  // Outbox triggers also capture draft deletion. It is harmless to consumers
  // and the webhook now carries a real checkouts change.
  assert.equal(scheduledNotifications.mock.callCount(), 1);
  scheduledNotifications.mock.restore();
  assert.equal(await db.prepare("SELECT id FROM checkouts WHERE id = 'expired-test-draft'").first(), null);
  assert.equal(await db.prepare("SELECT key FROM limits WHERE key = 'expired-test-limit'").first(), null);
  assert.equal(changes.slice(changesBeforeCleanup).some(change => change.tables.includes("checkouts")), false);
  const retired = await post("/api/auth/request-link", { email });
  assert.equal(retired.status, 404);
});
