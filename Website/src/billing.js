import { renderPricingPage, renderFailurePage, renderCheckoutReturnPage, billingRefreshURL } from "./billing-pages.js";
import { timingSafeEqual, jsonResponse, htmlResponse, privateRedirect, parseRequestBody, parseBearerToken } from "./http.js";
import { createStripeBillingPortalURL, handleStripeWebhook } from "./stripe.js";
import { LaunchCheckouts, checkStripeBilling, launchCatalog, plans, stripeKeyFromEnvironment } from "./launch-checkouts.js";
import { createDeviceRoutes, DeviceLoginStore } from "./device-login.js";
import { claimLimit, digest } from "./request-limits.js";
import { isDownloadID, markDownloadInstalled, recordInstallations } from "./downloads.js";
import { createAdminRoutes, isAdminPath } from "./admin.js";
import { randomToken } from "./accounts.js";
import { D1EntitlementStore } from "./entitlements.js";
import { receiveIncident } from "./incidents.js";
import { escapeHTML } from "./brand-page.js";
import { logFailure } from "./operations.js";

export { D1EntitlementStore };

function normalize(value) {
  return typeof value === "string" ? value.trim().toLowerCase() : "";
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

async function sendMagicLinkEmail({ email, verifyURL, options }) {
  if (typeof options.emailSender === "function") {
    await options.emailSender({ email, verifyURL });
    return;
  }

  const apiKey = String(options.resendApiKey ?? "").trim();
  const fromEmail = String(options.resendFromEmail ?? "").trim();
  if (!apiKey || !fromEmail) {
    throw Object.assign(new Error("Resend is not configured"), { name: "ResendConfigurationError" });
  }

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
    <p style="margin:0 0 22px;font-size:15px;line-height:1.6;color:#383838;">If you confirm on another device, reopen this link on the Mac where you started sign-in. The link expires in 15 minutes and can complete one sign-in.</p>
    <p style="margin:0 0 22px;"><a href="${escapeHTML(verifyURL)}" style="display:inline-block;background:#0a0a0a;color:#ffffff;text-decoration:none;font-size:15px;font-weight:600;padding:12px 22px;border-radius:8px;">Sign in to Office Resume</a></p>
    <p style="margin:0;padding-top:16px;border-top:1px solid #e4e2dd;font-size:13px;line-height:1.5;color:#666666;">If you didn’t request this email, you can ignore it.</p>
  </div>
</div>`,
    }),
  });

  if (!response.ok) {
    throw Object.assign(new Error("Resend request failed"), { status: response.status });
  }
  return (await response.json().catch(() => null))?.id;
}

function hasCheckoutConfiguration(options) {
  if (typeof options.checkoutSessionFactory === "function") {
    return true;
  }

  return Boolean(options.stripeSecretKey && Object.values(options.catalog).every(offer => offer.price && offer.coupon));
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

  const resolvedOptions = {
    nowMillis,
    fetchImpl,
    stripeWebhookSecret,
    webhookToleranceSeconds,
    resendApiKey: options.resendApiKey ?? options.env?.RESEND_API_KEY ?? "",
    resendFromEmail: options.resendFromEmail ?? options.env?.RESEND_FROM_EMAIL ?? "",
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
  const hasComplimentary = email => resolvedStore.complimentary(email);
  const canSignIn = async email => options.env?.STAGING_OWNER_ONLY !== "true" ||
    Boolean(await resolvedStore.d1.prepare("SELECT 1 FROM accounts WHERE email = ? AND is_admin = 1").bind(email).first());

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
      const d1 = options.d1 ?? env?.ENTITLEMENTS_DB ?? env?.DB;
      if (!d1) return jsonResponse({ error: "Account service unavailable." }, 503);
      resolvedStore = new D1EntitlementStore({ d1, now: nowMillis });
    }

    const url = new URL(request.url);
    const path = url.pathname;
    launch ??= new LaunchCheckouts(resolvedStore.d1, resolvedOptions);
    if (isAdminPath(path)) {
      const settings = options.env ?? env;
      adminRoutes ??= createAdminRoutes({
        db: resolvedStore.d1, origin: options.adminOrigin ?? settings.SITE_ORIGIN ?? "https://officeresume.com",
        clientID: settings.ADMIN_GOOGLE_CLIENT_ID, clientSecret: settings.ADMIN_GOOGLE_CLIENT_SECRET,
        checkBilling: () => checkStripeBilling(resolvedOptions, settings.STRIPE_TEST_MODE_ONLY === "true"),
        recheckLifetime: (accountID, checkoutID) => launch.recheckLifetime(accountID, checkoutID),
        recheckSubscription: (accountID, checkoutID) => launch.recheckSubscription(accountID, checkoutID),
        helpers: { nowMillis, fetchImpl, escapeHTML, normalize, parseRequestBody, randomToken, timingSafeEqual, digest },
      });
      return adminRoutes(request);
    }
    if (request.method === "POST" && path === "/support/incidents") {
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
      const { downloadID } = (await parseRequestBody(request)) ?? {};
      if (!isDownloadID(downloadID)) return jsonResponse({ error: "Invalid download ID." }, 400);
      try {
        const ip = request.headers.get("CF-Connecting-IP") ?? "local";
        if (!await claimLimit(resolvedStore.d1, await digest("download-installed-ip:" + ip), nowMillis(), 60, 15 * 60_000)) {
          return jsonResponse({ error: "Try again later." }, 429);
        }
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
        devices: deviceStore,
        canSignIn,
        options: resolvedOptions,
        helpers: { json: jsonResponse, html: htmlResponse, body: parseRequestBody,
          send: sendMagicLinkEmail, random: randomToken, url: apiURL },
      });
      const outcome = await deviceRoutes(request, path);
      if (outcome) return outcome;
    }

    if (request.method === "POST" && path === "/auth/sign-out") {
      const token = parseBearerToken(request);
      if (!/^[a-f0-9]{64}$/.test(token ?? "")) return jsonResponse({ error: "invalid session" }, 401);
      await resolvedStore.revokeSession(token);
      return new Response(null, { status: 204, headers: { "cache-control": "no-store" } });
    }

    if (request.method === "GET" && path === "/entitlements/current") {
      const now = nowMillis();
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

      const entryRecord = await resolvedStore.billingEntryByToken(entryToken, { allowUsed: true });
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
      const callbackURL = billingRefreshURL;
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
      const row = await resolvedStore.billingEntryByToken(entryToken, { allowUsed: true, forCancel: true });
      try {
        if (row && row.reservation_expires_at > nowMillis() && await launch.cancel(row)) {
          replacementEntry = await resolvedStore.replaceBillingEntry(row.id);
        }
      } catch {
        return failure({ title: "Checkout could not be closed", message: "Return to your Checkout tab or try again shortly.", status: 503 });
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
      return handleStripeWebhook(request, launch, resolvedOptions, options.env ?? env);
    }

    return jsonResponse({ error: "not found" }, 404);
  };
}

export default {
  async fetch(request, env, context) {
    return createApp(null, { env })(request, env, context);
  },
};
