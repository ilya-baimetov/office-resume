import { LaunchCheckouts, launchCatalog, plans, stripeKeyFromEnvironment, subscriptionFields } from "./launch-checkouts.js";
import { createDeviceRoutes, DeviceLoginStore, digest } from "./device-login.js";
import { isDownloadID, markDownloadInstalled, recordInstallations } from "./downloads.js";
import { createAdminRoutes, isAdminPath } from "./admin.js";
import { TRIAL_MILLIS, randomToken } from "./accounts.js";
import { D1EntitlementStore } from "./entitlements.js";
import { receiveIncident } from "./incidents.js";
import { escapeHTML, renderBrandPage, siteURL } from "./brand-page.js";
import { logFailure } from "./operations.js";

export { D1EntitlementStore };

const JSON_HEADERS = { "content-type": "application/json", "cache-control": "no-store" };
const HTML_HEADERS = { "content-type": "text/html; charset=utf-8", "cache-control": "no-store", "referrer-policy": "no-referrer", "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'" };
const SESSION_TTL_SECONDS = 90 * 24 * 60 * 60;
const MAGIC_LINK_TTL_SECONDS = 15 * 60;
const BILLING_ENTRY_TTL_SECONDS = 15 * 60;
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: JSON_HEADERS,
  });
}

function privateRedirect(location, status) {
  return new Response(null, { status, headers: { location, "cache-control": "no-store", "referrer-policy": "no-referrer" } });
}

function htmlResponse(body, status = 200) {
  return new Response(body, {
    status,
    headers: HTML_HEADERS,
  });
}

function parseBearerToken(request) {
  const header = request.headers.get("authorization") ?? "";
  if (!header.toLowerCase().startsWith("bearer ")) {
    return null;
  }
  return header.slice(7).trim();
}

function hex(buffer) {
  const bytes = new Uint8Array(buffer);
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function timingSafeEqual(left, right) {
  if (left.length !== right.length) {
    return false;
  }

  let result = 0;
  for (let index = 0; index < left.length; index += 1) {
    result |= left.charCodeAt(index) ^ right.charCodeAt(index);
  }

  return result === 0;
}

function normalize(value) {
  return typeof value === "string" ? value.trim().toLowerCase() : "";
}

function csvSet(value) {
  if (!value) {
    return new Set();
  }

  return new Set(
    String(value)
      .split(",")
      .map((part) => normalize(part))
      .filter(Boolean),
  );
}

async function parseRequestBody(request) {
  const contentType = (request.headers.get("content-type") ?? "").toLowerCase();

  if (contentType.includes("application/json")) {
    const value = await request.json().catch(() => null);
    return value && typeof value === "object" && !Array.isArray(value) ? value : {};
  }

  if (contentType.includes("application/x-www-form-urlencoded")) {
    const text = await request.text();
    const params = new URLSearchParams(text);
    return Object.fromEntries(params.entries());
  }

  return {};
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

function extractCustomerEmail(object) {
  return normalize(
    object.customer_email ??
      object.customer_details?.email ??
      object.metadata?.email ??
      object.customer?.email,
  );
}

function isPaidSubscription(subscription) {
  if (!subscription) {
    return false;
  }
  return subscription.status === "active" || subscription.status === "trialing";
}

function hasOpenSubscription(subscription) {
  return ["active", "trialing", "past_due", "unpaid", "paused", "incomplete"].includes(subscription?.status);
}

function lifetimeEntitlement(now, coverage, request) {
  // CFNetwork includes CFBundleVersion in the native UA. Every direct build before 47
  // was published before lifetime sales began, and understands only recurring access.
  const build = /^Office%20Resume\/(\d+) CFNetwork\//.exec(request.headers.get("user-agent") || "");
  const legacy = build && Number(build[1]) >= 1 && Number(build[1]) < 47;
  return {
    ...inactiveEntitlement(now), ...coverage, isActive: true, plan: legacy ? "yearly" : "lifetime",
    ...(legacy ? { validUntil: new Date(now + 24 * 60 * 60 * 1000).toISOString(), freePass: false } : {}),
  };
}

function inactiveEntitlement(nowMillis) {
  return {
    isActive: false,
    plan: "none",
    validUntil: null,
    trialEndsAt: null,
    lastValidatedAt: new Date(nowMillis).toISOString(),
  };
}

function activeTrialEntitlement(trialEndsMillis, nowMillis) {
  const trialEndsAt = new Date(trialEndsMillis).toISOString();
  if (nowMillis >= trialEndsMillis) {
    return {
      isActive: false,
      plan: "none",
      validUntil: trialEndsAt,
      trialEndsAt,
      lastValidatedAt: new Date(nowMillis).toISOString(),
    };
  }

  return {
    isActive: true,
    plan: "trial",
    validUntil: trialEndsAt,
    trialEndsAt,
    lastValidatedAt: new Date(nowMillis).toISOString(),
  };
}

function activeFreePassEntitlement(nowMillis) {
  // The app uses this as an offline refresh deadline. The D1 grant is perpetual.
  const validUntil = new Date(nowMillis + 86_400_000).toISOString();
  return {
    isActive: true,
    plan: "yearly",
    validUntil,
    trialEndsAt: null,
    freePass: true,
    lastValidatedAt: new Date(nowMillis).toISOString(),
  };
}

function subscriptionToEntitlement(subscription, nowMillis) {
  if (!subscription) {
    return inactiveEntitlement(nowMillis);
  }

  return {
    isActive: isPaidSubscription(subscription) && Date.parse(subscription.validUntil) > nowMillis,
    plan: subscription.plan,
    validUntil: subscription.validUntil,
    trialEndsAt: subscription.trialEndsAt ?? null,
    lastValidatedAt: new Date(nowMillis).toISOString(),
  };
}

function callbackBaseURL(options) {
  const scheme = String(options.callbackScheme ?? "officeresume-direct").trim() || "officeresume-direct";
  const host = String(options.callbackHost ?? "auth").trim() || "auth";
  const path = String(options.callbackPath ?? "/complete").trim() || "/complete";
  return new URL(`${scheme}://${host}${path.startsWith("/") ? path : `/${path}`}`);
}

function normalizeAPIBasePath(value) {
  const trimmed = String(value ?? "").trim();
  if (!trimmed || trimmed === "/") {
    return "";
  }

  const normalized = trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
  return normalized.endsWith("/") ? normalized.slice(0, -1) : normalized;
}

function apiPath(path, options) {
  const suffix = path.startsWith("/") ? path : `/${path}`;
  return `${normalizeAPIBasePath(options.apiBasePath)}${suffix}`;
}

function apiURL(path, origin, options) {
  return new URL(apiPath(path, options), origin);
}

function callbackURLForSession(email, sessionToken, options) {
  const url = callbackBaseURL(options);
  url.searchParams.set("sessionToken", sessionToken);
  url.searchParams.set("email", email);
  return url.toString();
}

function callbackURLForBillingRefresh() {
  const url = new URL("office-resume://account/complete");
  url.searchParams.set("action", "billingRefresh");
  return url.toString();
}

async function sendMagicLinkEmail({ email, verifyURL, options, deviceSignIn = false }) {
  if (typeof options.emailSender === "function") {
    await options.emailSender({ email, verifyURL });
    return;
  }

  const apiKey = String(options.resendApiKey ?? "").trim();
  const fromEmail = String(options.resendFromEmail ?? "").trim();
  if (!apiKey || !fromEmail) {
    throw new Error("Resend is not configured");
  }

  const instructions = deviceSignIn
    ? "If you confirm on another device, reopen this link on the Mac where you started sign-in. The link expires in 15 minutes and can complete one sign-in."
    : "Open this link on your Mac to sign in. It expires in 15 minutes and can only be opened once.";
  const response = await options.fetchImpl("https://api.resend.com/emails", {
    method: "POST", redirect: "manual", signal: AbortSignal.timeout(10000),
    headers: {
      authorization: `Bearer ${apiKey}`,
      "content-type": "application/json",
    },
    body: JSON.stringify({
      from: fromEmail,
      to: [email],
      subject: "Sign in to Office Resume",
      html: `<div style="background:#f7f7f6;padding:32px 16px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#0a0a0a;">
  <div style="max-width:480px;margin:0 auto;background:#ffffff;border:1px solid #0a0a0a;border-top:4px solid #e84057;border-radius:12px;padding:28px 24px;">
    <p style="margin:0 0 12px;font-family:'SF Mono',Menlo,Consolas,monospace;font-size:11px;font-weight:700;letter-spacing:0.12em;text-transform:uppercase;color:#b92e47;">Office Resume for Mac</p>
    <h1 style="margin:0 0 12px;font-size:22px;font-weight:800;letter-spacing:-0.03em;color:#0a0a0a;">Sign in to Office Resume</h1>
    <p style="margin:0 0 22px;font-size:15px;line-height:1.6;color:#383838;">${instructions}</p>
    <p style="margin:0 0 22px;"><a href="${escapeHTML(verifyURL)}" style="display:inline-block;background:#0a0a0a;color:#ffffff;text-decoration:none;font-size:15px;font-weight:600;padding:12px 22px;border-radius:8px;">Sign in to Office Resume</a></p>
    <p style="margin:0;padding-top:16px;border-top:1px solid #e4e2dd;font-size:13px;line-height:1.5;color:#666666;">If you didn’t request this email, you can ignore it.</p>
  </div>
</div>`,
    }),
  });

  if (!response.ok) {
    throw new Error(`Resend request failed with status ${response.status}`);
  }
}

async function createStripeBillingPortalURL({ customerID, options }) {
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

function hasCheckoutConfiguration(options) {
  if (typeof options.checkoutSessionFactory === "function") {
    return true;
  }

  return Boolean(options.stripeSecretKey && Object.values(options.catalog).every(offer => offer.price && offer.coupon));
}

function renderPricingPage({ entryToken, checkoutPath, offers, cancelled = false, siteOrigin = "" }) {
  const escapedEntry = escapeHTML(entryToken);
  const escapedCheckoutPath = escapeHTML(checkoutPath);
  const termsHref = escapeHTML(siteURL(siteOrigin, "/terms"));
  const notice = cancelled
    ? '<p class="notice" role="status">Checkout was canceled. You can choose a plan again below.</p>'
    : "";

  const planCards = Object.entries(plans).map(([key, plan]) => {
    const remaining = offers[key].remaining;
    const intro = remaining > 0;
    const featured = key === "yearly";
    const pill = key === "yearly" ? "Best value" : key === "lifetime" ? "One-time" : intro ? "Launch offer" : "";
    const slots = intro
      ? `<div class="plan-slots">${remaining === 1 ? "1 of 100 launch discounts left" : `${remaining} of 100 launch discounts left`}</div>`
      : "";
    return `<form class="plan-form${featured ? " is-featured" : ""}" method="POST" action="${escapedCheckoutPath}">
      <input type="hidden" name="entry" value="${escapedEntry}" />
      <input type="hidden" name="plan" value="${key}" />
      ${intro ? '<input type="hidden" name="offer" value="intro" />' : ""}
      <div class="plan-top">
        <strong class="plan-name">${plan.label}</strong>
        ${pill ? `<span class="plan-pill">${pill}</span>` : ""}
      </div>
      <div class="plan-price-wrap">
        <div class="price${intro ? " is-intro" : ""}">${intro ? plan.introductory : plan.regular}</div>
        ${intro ? `<span class="price-was">Regular ${plan.regular}</span>` : ""}
      </div>
      <div class="plan-terms">${plan.terms}</div>
      ${slots}
      <button type="submit" class="btn ${featured ? "btn-primary" : "btn-secondary"} btn-block">Continue with ${plan.label}</button>
    </form>`;
  }).join("");

  return renderBrandPage({
    title: "Choose a plan | Office Resume",
    eyebrow: "Choose a plan",
    heading: "Upgrade Office Resume",
    wide: true,
    siteOrigin,
    bodyHTML: `<p>Choose a plan when you are ready. Your 15-day trial requires no card and ends automatically.</p>
      <p class="caption">Payment starts at Stripe Checkout. Each launch discount is limited to 100 paid purchases per plan and one plan per verified account.</p>
      ${notice}
      <section class="plans" aria-label="Available plans">${planCards}</section>`,
    footerHTML: `<span>Prices in USD · Secure checkout via Stripe</span><a href="${termsHref}">Purchase terms</a>`,
  });
}

function renderFailurePage({ title, message, status = 400, siteOrigin = "" }) {
  const safeTitle = title ?? "";
  return htmlResponse(renderBrandPage({
    title: safeTitle ? `${safeTitle} | Office Resume` : "Office Resume",
    eyebrow: "Account & billing",
    heading: safeTitle,
    siteOrigin,
    bodyHTML: `<p>${escapeHTML(message)}</p>
      <div class="actions"><a class="btn btn-secondary btn-block" href="${escapeHTML(callbackURLForBillingRefresh())}">Open Office Resume</a></div>`,
    footerHTML: `<span>Need billing help?</span><a href="mailto:billing@officeresume.com">billing@officeresume.com</a>`,
  }), status);
}

function renderCheckoutReturnPage({ callbackURL, siteOrigin = "" }) {
  const escapedURL = escapeHTML(callbackURL);
  const termsHref = escapeHTML(siteURL(siteOrigin, "/terms"));
  return htmlResponse(renderBrandPage({
    title: "Return to Office Resume",
    eyebrow: "Account & billing",
    heading: "Return to Office Resume",
    siteOrigin,
    bodyHTML: `<p>Open Office Resume to refresh your account and see your current plan.</p>
      <div class="actions"><a class="btn btn-primary btn-block" href="${escapedURL}">Open Office Resume</a></div>`,
    footerHTML: `<a href="${termsHref}">Purchase terms</a>`,
  }));
}

export class InMemoryEntitlementStore {
  constructor(now = Date.now) {
    this.now = now;
    this.magicLinks = new Map();
    this.sessions = new Map();
    this.subscriptions = new Map();
    this.trials = new Map();
    this.billingEntries = new Map();
  }

  async createMagicLink(email) {
    const normalized = normalize(email);
    const token = randomToken();
    const expiresAt = this.now() + MAGIC_LINK_TTL_SECONDS * 1000;
    this.magicLinks.set(token, { email: normalized, expiresAt });
    return token;
  }

  async consumeMagicLink(token) {
    const record = this.magicLinks.get(token);
    if (!record) {
      return null;
    }
    this.magicLinks.delete(token);
    if (record.expiresAt < this.now()) {
      return null;
    }
    return normalize(record.email);
  }

  async createSession(email) {
    const normalized = normalize(email);
    const token = randomToken();
    this.sessions.set(token, { email: normalized, createdAt: this.now() });
    return token;
  }

  async sessionByToken(token) {
    const record = this.sessions.get(token) ?? null;
    if (!record) {
      return null;
    }
    if (record.createdAt + SESSION_TTL_SECONDS * 1000 < this.now()) {
      this.sessions.delete(token);
      return null;
    }
    return record;
  }

  async revokeSession(token) {
    this.sessions.delete(token);
  }

  async upsertSubscription(email, subscription) {
    this.subscriptions.set(normalize(email), {
      status: subscription.status ?? "inactive",
      plan: subscription.plan ?? "monthly",
      validUntil: subscription.validUntil ?? null,
      trialEndsAt: subscription.trialEndsAt ?? null,
      customerID: subscription.customerID ?? null,
    });
  }

  async subscriptionByEmail(email) {
    return this.subscriptions.get(normalize(email)) ?? null;
  }

  async ensureTrialStart(email) {
    const normalized = normalize(email);
    if (!this.trials.has(normalized)) {
      this.trials.set(normalized, this.now());
    }
    return this.trials.get(normalized);
  }

  async trialStartByEmail(email) {
    return this.trials.get(normalize(email)) ?? null;
  }

  async createBillingEntry(email) {
    const normalized = normalize(email);
    const token = randomToken();
    const expiresAt = this.now() + BILLING_ENTRY_TTL_SECONDS * 1000;
    this.billingEntries.set(token, { email: normalized, expiresAt, usedAt: null });
    return token;
  }

  async billingEntryByToken(token, { allowUsed = false } = {}) {
    const record = this.billingEntries.get(token) ?? null;
    if (!record) {
      return null;
    }
    if (record.expiresAt < this.now()) {
      this.billingEntries.delete(token);
      return null;
    }
    if (record.usedAt && !allowUsed) {
      return null;
    }
    return {
      email: normalize(record.email),
      expiresAt: Number(record.expiresAt),
      usedAt: record.usedAt ? Number(record.usedAt) : null,
    };
  }

  async markBillingEntryUsed(token) {
    const record = this.billingEntries.get(token);
    if (!record || record.usedAt !== null || record.expiresAt <= this.now()) return false;
    this.billingEntries.set(token, { ...record, usedAt: this.now() });
    return true;
  }
}

function createStoreFromEnvironment(env, options) {
  const d1 = options.d1 ?? env?.ENTITLEMENTS_DB ?? env?.DB ?? null;
  return d1 ? new D1EntitlementStore({ d1, now: options.now ?? Date.now }) : new InMemoryEntitlementStore(options.now ?? Date.now);
}

export function createApp(store = null, options = {}) {
  const nowMillis = options.now ?? Date.now;
  const fetchImpl = options.fetchImpl ?? fetch.bind(globalThis);
  const stripeWebhookSecret = String(
    options.stripeWebhookSecret ?? options.env?.STRIPE_WEBHOOK_SECRET ?? "",
  ).trim();
  const parsedToleranceSeconds = Number.parseInt(
    options.webhookToleranceSeconds ?? options.env?.STRIPE_WEBHOOK_TOLERANCE_SECONDS ?? "300",
    10,
  );
  const webhookToleranceSeconds = Number.isFinite(parsedToleranceSeconds)
    ? parsedToleranceSeconds
    : 300;

  const freePassEmails = csvSet(options.freePassEmails ?? "");

  const resolvedOptions = {
    nowMillis,
    fetchImpl,
    stripeWebhookSecret,
    webhookToleranceSeconds,
    resendApiKey: options.resendApiKey ?? options.env?.RESEND_API_KEY ?? "",
    resendFromEmail: options.resendFromEmail ?? options.env?.RESEND_FROM_EMAIL ?? "",
    callbackScheme: options.callbackScheme ?? options.env?.DIRECT_APP_CALLBACK_SCHEME ?? "officeresume-direct",
    callbackHost: options.callbackHost ?? options.env?.DIRECT_VERIFY_REDIRECT_HOST ?? "auth",
    callbackPath: options.callbackPath ?? options.env?.DIRECT_VERIFY_REDIRECT_PATH ?? "/complete",
    stripeSecretKey: stripeKeyFromEnvironment(options.env, options.stripeSecretKey),
    stripePortalConfiguration: options.env?.STRIPE_PORTAL_CONFIGURATION ?? "",
    stripeBillingReturnURL: options.stripeBillingReturnURL ?? options.env?.STRIPE_BILLING_RETURN_URL ?? "",
    stripePriceMonthly: options.stripePriceMonthly ?? options.env?.STRIPE_PRICE_MONTHLY ?? "",
    stripePriceYearly: options.stripePriceYearly ?? options.env?.STRIPE_PRICE_YEARLY ?? "",
    catalog: launchCatalog(options.env),
    apiBasePath: normalizeAPIBasePath(options.apiBasePath ?? options.env?.DIRECT_API_BASE_PATH ?? ""),
    siteOrigin: options.siteOrigin ?? options.env?.SITE_ORIGIN ?? "",
    emailSender: options.emailSender,
    billingPortalFactory: options.billingPortalFactory,
    checkoutSessionFactory: options.checkoutSessionFactory,
  };

  let resolvedStore = store;
  let launch;
  let deviceRoutes;
  let deviceStore;
  let adminRoutes;
  const hasComplimentary = email => resolvedStore.d1 ? resolvedStore.complimentary(email) : freePassEmails.has(email);
  const canSignIn = async email => options.env?.STAGING_OWNER_ONLY !== "true" ||
    Boolean(await resolvedStore.d1?.prepare("SELECT 1 FROM accounts WHERE email = ? AND is_admin = 1").bind(email).first());

  async function ensureSession(request) {
    const sessionToken = parseBearerToken(request);
    if (!sessionToken) {
      return { error: jsonResponse({ error: "missing bearer token" }, 401) };
    }

    const session = await resolvedStore.sessionByToken(sessionToken);
    if (!session) {
      return { error: jsonResponse({ error: "invalid session" }, 401) };
    }

    return { session };
  }

  return async function fetchHandler(request, env = {}) {
    if (!resolvedStore) {
      resolvedStore = createStoreFromEnvironment(env, options);
    }

    const url = new URL(request.url);
    const path = url.pathname;
    launch ??= new LaunchCheckouts(options.launchDB ?? resolvedStore.d1, resolvedOptions);
    if (isAdminPath(path)) {
      const settings = options.env ?? env;
      adminRoutes ??= createAdminRoutes({
        db: resolvedStore.d1, origin: options.adminOrigin ?? settings.SITE_ORIGIN ?? "https://officeresume.com",
        clientID: settings.ADMIN_GOOGLE_CLIENT_ID, clientSecret: settings.ADMIN_GOOGLE_CLIENT_SECRET,
        helpers: { nowMillis, fetchImpl, escapeHTML, normalize, parseRequestBody, randomToken, timingSafeEqual, digest },
      });
      return adminRoutes(request);
    }
    if (request.method === "POST" && path === "/support/incidents") {
      if (!resolvedStore.d1) return jsonResponse({ error: "Reports are temporarily unavailable." }, 503);
      try {
        const account = request.headers.has("Authorization") ? await ensureSession(request) : {};
        if (account.error) return account.error;
        deviceStore ??= new DeviceLoginStore(resolvedStore.d1, nowMillis);
        const ip = request.headers.get("CF-Connecting-IP") ?? "local";
        if (!await deviceStore.limit(await digest("support-report-ip:" + ip), 8)) {
          return jsonResponse({ error: "Try again later." }, 429);
        }
        return await receiveIncident(request, { db: resolvedStore.d1, accountID: account.session?.id ?? null,
          now: nowMillis(), json: jsonResponse });
      } catch (error) {
        logFailure("support.incident", error);
        return jsonResponse({ error: "Reports are temporarily unavailable." }, 503);
      }
    }
    if (request.method === "POST" && path === "/downloads/installed") {
      const { downloadID } = await parseRequestBody(request);
      if (!isDownloadID(downloadID)) return jsonResponse({ error: "Invalid download ID." }, 400);
      try {
        await markDownloadInstalled(resolvedStore.d1, downloadID);
      } catch {
        return jsonResponse({ error: "Installation status temporarily unavailable." }, 503);
      }
      return new Response(null, { status: 204 });
    }
    if (request.method === "POST" && path === "/installations/record") {
      const auth = await ensureSession(request);
      if (auth.error) return auth.error;
      const { installationID, builds, downloadID, downloadIDs = [] } = (await parseRequestBody(request)) ?? {};
      if (!isDownloadID(installationID) || !Array.isArray(builds) || builds.length > 20 ||
          builds.some(build => !Number.isSafeInteger(build) || build < 1 || build > 2_147_483_647) ||
          !Array.isArray(downloadIDs) || downloadIDs.length > 20 || downloadIDs.some(id => !isDownloadID(id)) ||
          (downloadID !== undefined && !isDownloadID(downloadID)) || (!builds.length && !downloadID && !downloadIDs.length)) {
        return jsonResponse({ error: "Invalid installation report." }, 400);
      }
      try {
        const ids = new Set(downloadIDs);
        if (downloadID) ids.add(downloadID);
        await recordInstallations(resolvedStore.d1, installationID, [...new Set(builds)], ids, auth.session.id, nowMillis());
      } catch {
        return jsonResponse({ error: "Installation status temporarily unavailable." }, 503);
      }
      return new Response(null, { status: 204, headers: { "cache-control": "no-store" } });
    }
    if (path.startsWith("/auth/device/")) {
      // The production handler shares the existing D1 identity and trial tables.
      deviceStore ??= new DeviceLoginStore(resolvedStore.d1, nowMillis);
      deviceRoutes ??= createDeviceRoutes({
        store: () => resolvedStore,
        devices: deviceStore,
        canSignIn,
        options: resolvedOptions,
        helpers: { json: jsonResponse, html: htmlResponse, body: parseRequestBody,
          send: message => sendMagicLinkEmail({ ...message, deviceSignIn: true }), random: randomToken, url: apiURL },
      });
      const outcome = await deviceRoutes(request, path);
      if (outcome) return outcome;
    }

    if (request.method === "POST" && path === "/auth/request-link") {
      const body = await parseRequestBody(request);
      const email = normalize(body.email);
      if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
        return jsonResponse({ error: "A valid email is required." }, 400);
      }
      deviceStore ??= new DeviceLoginStore(resolvedStore.d1, nowMillis);
      const allowedEmail = await deviceStore.limit(await digest("email:" + email), 3);
      const allowedIP = await deviceStore.limit(await digest("IP:" + (request.headers.get("CF-Connecting-IP") ?? "local")), 18);
      if (!allowedEmail || !allowedIP) return jsonResponse({ error: "Try again in 15 minutes." }, 429);

      if (!await canSignIn(email)) return jsonResponse({ ok: true }, 202);
      const token = await resolvedStore.createMagicLink(email);
      const verifyURL = apiURL("/auth/verify", url.origin, resolvedOptions);
      verifyURL.searchParams.set("token", token);

      try {
        await sendMagicLinkEmail({
          email,
          verifyURL: verifyURL.toString(),
          options: { ...resolvedOptions, fetchImpl },
        });
      } catch {
        return jsonResponse({ error: "Sign-in email is temporarily unavailable." }, 503);
      }

      return jsonResponse({ ok: true }, 202);
    }

    if (path === "/auth/verify" && ["GET", "POST"].includes(request.method)) {
      const token = request.method === "GET" ? url.searchParams.get("token") : (await parseRequestBody(request)).token;
      if (typeof token !== "string" || !/^[a-f0-9]{64}$/.test(token)) {
        return jsonResponse({ error: "invalid token" }, 401);
      }
      if (request.method === "GET") {
        return htmlResponse(renderBrandPage({
          title: "Confirm your sign-in", heading: "Confirm your sign-in", siteOrigin: resolvedOptions.siteOrigin,
          bodyHTML: `<form method="post" action="${escapeHTML(apiPath(path, resolvedOptions))}"><input type="hidden" name="token" value="${token}"><button class="btn btn-primary" type="submit">Confirm email</button></form>`,
        }));
      }
      let result;
      if (resolvedStore.d1) {
        result = await resolvedStore.exchangeMagicLink(token);
      } else {
        const email = await resolvedStore.consumeMagicLink(token);
        if (email) {
          await resolvedStore.ensureTrialStart(email);
          result = { email, sessionToken: await resolvedStore.createSession(email) };
        }
      }
      if (!result) return jsonResponse({ error: "invalid token" }, 401);
      return privateRedirect(callbackURLForSession(result.email, result.sessionToken, resolvedOptions), 302);
    }

    if (request.method === "POST" && path === "/auth/sign-out") {
      const token = parseBearerToken(request);
      if (!/^[a-f0-9]{64}$/.test(token ?? "")) return jsonResponse({ error: "invalid session" }, 401);
      await resolvedStore.revokeSession(token);
      return new Response(null, { status: 204, headers: { "cache-control": "no-store" } });
    }

    if (request.method === "GET" && path === "/entitlements/current") {
      const now = nowMillis();
      if (resolvedStore.d1) {
        const token = parseBearerToken(request);
        if (!token) return jsonResponse({ error: "missing bearer token" }, 401);
        const access = await resolvedStore.accessByToken(token);
        if (!access) return jsonResponse({ error: "invalid session" }, 401);
        const coverage = access.updatesUntil ? { updatesUntil: access.updatesUntil } : {};
        if (access.complimentary) return jsonResponse({ ...activeFreePassEntitlement(now), ...coverage });
        const paid = subscriptionToEntitlement(access.subscription, now);
        if (paid.isActive) return jsonResponse({ ...paid, ...coverage });
        if (access.updatesUntil) return jsonResponse(lifetimeEntitlement(now, coverage, request));
        return jsonResponse(access.trialEndsAt === null ? inactiveEntitlement(now) : activeTrialEntitlement(access.trialEndsAt, now));
      }

      const authResult = await ensureSession(request);
      if (authResult.error) return authResult.error;
      const email = authResult.session.email;
      if (await hasComplimentary(email)) return jsonResponse(activeFreePassEntitlement(now));
      const paid = subscriptionToEntitlement(await resolvedStore.subscriptionByEmail(email), now);
      if (paid.isActive) return jsonResponse(paid);
      const trialStart = await resolvedStore.ensureTrialStart(email);
      return jsonResponse(activeTrialEntitlement(trialStart + TRIAL_MILLIS, now));
    }

    if (request.method === "GET" && path === "/billing/intro-offer") {
      // The previous annual offer has ended. Older website copies request this endpoint.
      return jsonResponse({ available: false });
    }
    if (request.method === "GET" && path === "/billing/offers") {
      try {
        return Response.json({ offers: await launch.offers() }, { headers: { "cache-control": "public, max-age=30" } });
      } catch {
        return jsonResponse({ error: "Launch availability temporarily unavailable." }, 503);
      }
    }

    if (request.method === "GET" && path === "/billing/entry") {
      const authResult = await ensureSession(request);
      if (authResult.error) {
        return authResult.error;
      }

      const email = normalize(authResult.session.email);
      const subscription = await resolvedStore.subscriptionByEmail(email);
      if (hasOpenSubscription(subscription)) {
        if (subscription?.customerID) {
          try {
            const portalURL = await createStripeBillingPortalURL({
              customerID: subscription.customerID,
              options: { ...resolvedOptions, fetchImpl },
            });
            if (portalURL) {
              return jsonResponse({ kind: "manageSubscription", title: "Manage Subscription", url: portalURL }, 200);
            }
          } catch {
            return jsonResponse({ error: "Billing portal is temporarily unavailable." }, 503);
          }
        }
        return new Response(null, { status: 204 });
      }

      if (await hasComplimentary(email)) {
        return new Response(null, { status: 204 });
      }

      if (await launch.lifetime(email) || !hasCheckoutConfiguration(resolvedOptions)) {
        return new Response(null, { status: 204 });
      }

      const entryToken = await resolvedStore.createBillingEntry(email);
      const pricingURL = apiURL("/billing/pricing", url.origin, resolvedOptions);
      pricingURL.searchParams.set("entry", entryToken);
      return jsonResponse({ kind: "subscribe", title: "Choose Plan…", url: pricingURL.toString() }, 200);
    }

    const failure = (args) => renderFailurePage({ ...args, siteOrigin: resolvedOptions.siteOrigin });

    if (request.method === "GET" && path === "/billing/pricing") {
      const entryToken = (url.searchParams.get("entry") ?? "").trim();
      if (!entryToken) {
        return failure({
          title: "Pricing link unavailable",
          message: "Return to Office Resume and choose a plan again.",
          status: 400,
        });
      }

      const entryRecord = await resolvedStore.billingEntryByToken(entryToken);
      if (!entryRecord) {
        return failure({
          title: "Pricing link expired",
          message: "Return to Office Resume and choose a plan again.",
          status: 401,
        });
      }

      const cancelled = (url.searchParams.get("cancelled") ?? "") === "1";
      let offers;
      try {
        offers = await launch.offers(entryRecord.email);
      } catch {
        return failure({ title: "Pricing unavailable", message: "Please try again shortly.", status: 503 });
      }
      return htmlResponse(
        renderPricingPage({
          entryToken,
          checkoutPath: apiPath("/billing/checkout", resolvedOptions),
          offers,
          cancelled,
          siteOrigin: resolvedOptions.siteOrigin,
        }),
        200,
      );
    }

    if (request.method === "POST" && path === "/billing/checkout") {
      const body = await parseRequestBody(request);
      const entryToken = typeof body.entry === "string" ? body.entry.trim() : "";
      const plan = normalize(body.plan);
      const wantsIntro = body.offer === "intro";
      if (!entryToken || !Object.hasOwn(plans, plan) || (body.offer && !wantsIntro)) {
        return failure({
          title: "Checkout unavailable",
          message: "Return to Office Resume and choose a plan again.",
          status: 400,
        });
      }

      const entryRecord = await resolvedStore.billingEntryByToken(entryToken, { allowUsed: Boolean(launch.db) });
      if (!entryRecord) {
        return failure({
          title: "Checkout link expired",
          message: "Return to Office Resume and choose a plan again.",
          status: 401,
        });
      }

      const email = normalize(entryRecord.email);
      if (await hasComplimentary(email)) {
        return failure({
          title: "Subscription not required",
          message: "This account already has free-pass access.",
          status: 409,
        });
      }

      const subscription = await resolvedStore.subscriptionByEmail(email);
      if (hasOpenSubscription(subscription)) {
        return failure({
          title: "Existing subscription",
          message: "Return to Office Resume and use Manage Subscription instead.",
          status: 409,
        });
      }

      if (await launch.lifetime(email)) {
        return failure({ title: "Lifetime license already owned", message: "Return to Office Resume to see your update coverage.", status: 409 });
      }

      if (!launch.db && !(await resolvedStore.markBillingEntryUsed(entryToken))) {
        return failure({
          title: "Checkout already opened",
          message: "Use the open Checkout tab or request a new link from Office Resume.",
          status: 409,
        });
      }
      const successURL = apiURL("/billing/checkout/success", url.origin, resolvedOptions);
      const cancelURL = apiURL("/billing/checkout/cancel", url.origin, resolvedOptions);
      cancelURL.searchParams.set("entry", entryToken);

      let checkoutURL;
      try {
        if (resolvedOptions.checkoutSessionFactory) {
          checkoutURL = await resolvedOptions.checkoutSessionFactory({ email, plan, successURL: successURL.toString(), cancelURL: cancelURL.toString() });
        } else {
          const hold = await launch.reserve(entryRecord, plan, wantsIntro);
          if (!hold) return failure({ title: "Checkout unavailable",
            message: "An existing checkout or a change in availability prevents this purchase. Finish or cancel any open checkout, then check pricing again.", status: 409 });
          checkoutURL = await launch.createSession(hold, successURL.toString(), cancelURL.toString());
        }
      } catch {
        return failure({
          title: "Checkout unavailable",
          message: wantsIntro ? "The introductory price could not be applied. Return to Office Resume and choose a plan again." :
            "Stripe Checkout is unavailable right now.",
          status: 503,
        });
      }

      if (!checkoutURL) {
        return failure({
          title: "Checkout unavailable",
          message: "Stripe Checkout is not configured for this environment.",
          status: 503,
        });
      }

      return privateRedirect(checkoutURL, 303);
    }

    if (request.method === "GET" && path === "/billing/checkout/success") {
      const callbackURL = callbackURLForBillingRefresh();
      return renderCheckoutReturnPage({ callbackURL, siteOrigin: resolvedOptions.siteOrigin });
    }

    if (request.method === "GET" && path === "/billing/checkout/cancel") {
      const entryToken = (url.searchParams.get("entry") ?? "").trim();
      if (!entryToken) {
        return failure({
          title: "Checkout canceled",
          message: "Return to Office Resume and choose a plan again.",
          status: 200,
        });
      }

      let replacementEntry;
      if (launch.db) {
        const row = await resolvedStore.billingEntryByToken(entryToken, { allowUsed: true, forCancel: true });
        try {
          if (row && row.reservation_expires_at > nowMillis() && await launch.cancel(row)) {
            replacementEntry = await resolvedStore.replaceBillingEntry(row.id);
          }
        } catch {
          return failure({ title: "Checkout could not be closed", message: "Return to your Checkout tab or try again shortly.", status: 503 });
        }
      } else {
        const row = await resolvedStore.billingEntryByToken(entryToken, { allowUsed: true });
        if (row?.usedAt) replacementEntry = await resolvedStore.createBillingEntry(row.email);
      }
      if (!replacementEntry) {
        return failure({ title: "Return to Office Resume", message: "Open Account to check your access or choose a plan again.", status: 200 });
      }
      const pricingURL = apiURL("/billing/pricing", url.origin, resolvedOptions);
      pricingURL.searchParams.set("entry", replacementEntry);
      pricingURL.searchParams.set("cancelled", "1");
      return privateRedirect(pricingURL.toString(), 302);
    }

    if (request.method === "POST" && path === "/webhooks/stripe") {
      const payload = await request.text();
      const isValidSignature = await verifyStripeWebhook(request, payload, {
        stripeWebhookSecret,
        webhookToleranceSeconds,
        nowMillis,
      });
      if (!isValidSignature) {
        return jsonResponse({ error: "invalid stripe signature" }, 401);
      }

      let event = null;
      try {
        event = JSON.parse(payload || "null");
      } catch {
        return jsonResponse({ error: "invalid webhook payload" }, 400);
      }
      if (!event || typeof event.type !== "string") {
        return jsonResponse({ error: "invalid webhook payload" }, 400);
      }

      if (options.env?.STRIPE_TEST_MODE_ONLY === "true" && event.livemode !== false) {
        return jsonResponse({ error: "Test-mode Stripe events required." }, 400);
      }

      const object = event.data?.object ?? {};
      if (launch.db) {
        try {
          if (["checkout.session.completed", "checkout.session.expired", "checkout.session.async_payment_succeeded",
               "checkout.session.async_payment_failed"].includes(event.type)) {
            await launch.webhook(event);
          } else if (event.type.startsWith("customer.subscription.")) {
            await launch.subscriptionWebhook(object);
          } else if (["charge.refunded", "charge.dispute.created", "charge.dispute.updated", "charge.dispute.closed"].includes(event.type)) {
            await launch.paymentAdjustment(event);
          }
        } catch (error) {
          logFailure("stripe.webhook", error, {
            eventType: event.type,
            ...(/^evt_[A-Za-z0-9]+$/.test(event.id ?? "") && { stripeEvent: event.id }),
          });
          return jsonResponse({ error: "Payment verification temporarily unavailable." }, 503);
        }
      } else if (event.type.startsWith("customer.subscription.")) {
        const prices = new Map([
          [resolvedOptions.stripePriceMonthly, "monthly"], [resolvedOptions.stripePriceYearly, "yearly"],
        ].filter(([price]) => price));
        const price = object.items?.data?.map(item => item.price?.id).find(id => prices.has(id));
        const email = extractCustomerEmail(object);
        if (price && email) await resolvedStore.upsertSubscription(email, subscriptionFields(prices.get(price), price, object));
      }

      return jsonResponse({ received: true }, 200);
    }

    return jsonResponse({ error: "not found" }, 404);
  };
}

export default {
  async fetch(request, env, context) {
    return createApp(null, { env })(request, env, context);
  },
};
