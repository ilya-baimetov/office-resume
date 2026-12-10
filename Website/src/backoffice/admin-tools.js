import { isDownloadID } from "../downloads.js";
import { latestSubscription } from "../entitlements.js";
import { incidentText } from "../incidents.js";
import { checkStripeBilling, LaunchCheckouts, launchCatalog, stripeKeyFromEnvironment } from "../launch-checkouts.js";
import { logAdminAction } from "../operations.js";
import { invalid, Problem } from "./problems.js";

const missing = title => new Problem(404, "not-found", title);
const json = body => Response.json(body, { headers: { "Cache-Control": "private, no-store" } });
const incidentColumns = "i.id, i.received_at, a.email AS account_email, i.app_version, i.build, i.resolved_at, i.log_expires_at";

export const adminToolRoutes = [
  { parts: ["billing-check"], method: "POST", summary: "Run read-only Stripe release checks" },
  { parts: ["accounts", "{id}", "details"], method: "GET", summary: "Read account access, sessions and recent receipts" },
  { parts: ["accounts", "{id}", "deletion-preview"], method: "GET", summary: "Inventory records for an account deletion request" },
  { parts: ["accounts", "{id}", "stripe-recheck"], method: "POST", summary: "Recheck a Stripe checkout for this account" },
  { parts: ["incidents", "{id}", "details"], method: "GET", summary: "Read incident details and diagnostic availability" },
  { parts: ["incidents", "{id}", "log.txt"], method: "GET", summary: "Download the nonexpired diagnostic log" },
];

export function matchAdminTool(parts) {
  return adminToolRoutes.find(route => route.parts.length === parts.length &&
    route.parts.every((segment, index) => segment === "{id}" ? parts[index] : parts[index] === segment));
}

async function readAccount(db, id, now) {
  const account = await db.prepare(`SELECT a.id, a.email, a.email_verified_at, a.trial_ends_at,
    s.plan, s.status, s.period_ends_at, s.updated_at AS stripe_synced_at,
    (SELECT MAX(updates_until) FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
      AND state = 'paid' AND license_revoked_at IS NULL) AS updates_until,
    CASE WHEN a.complimentary_enabled = 1 THEN 'Complimentary'
      WHEN s.status IN ('active','trialing') AND s.period_ends_at > ?2 THEN 'Subscription'
      WHEN EXISTS (SELECT 1 FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
        AND state = 'paid' AND license_revoked_at IS NULL) THEN 'Lifetime'
      WHEN a.trial_ends_at > ?2 THEN 'Trial' ELSE 'None' END AS access
    FROM accounts a LEFT JOIN subscriptions s ON s.stripe_subscription_id = (${latestSubscription})
    WHERE a.id = ?1`).bind(id, now).first();
  if (!account) return null;
  const [sessions, checkouts] = await db.batch([
    db.prepare(`SELECT created_at, expires_at FROM sessions WHERE account_id = ? AND kind = 'app'
      AND expires_at > ? ORDER BY created_at DESC`).bind(account.id, now),
    db.prepare(`SELECT c.id, c.plan, c.state, c.paid_at, c.updates_until, c.refunded_cents, c.dispute_status, c.license_revoked_at,
      s.status AS subscription_status FROM checkouts c LEFT JOIN subscriptions s ON s.checkout_id = c.id
      WHERE c.account_id = ? AND c.stripe_session_id IS NOT NULL ORDER BY c.created_at DESC, c.id DESC LIMIT 10`).bind(account.id),
  ]);
  return { ...account, sessions: sessions.results, checkouts: checkouts.results };
}

async function readDeletionPreview(db, id) {
  return db.prepare(`SELECT a.email, a.is_admin,
    (SELECT COUNT(*) FROM sessions WHERE account_id = a.id) AS sessions,
    (SELECT COUNT(*) FROM challenges WHERE account_id = a.id OR email = a.email) AS challenges,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state = 'paid') AS receipts,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state IN ('reserved','payment_pending')) AS pending_checkouts,
    (SELECT COUNT(*) FROM checkouts WHERE account_id = a.id AND state IN ('draft','expired','canceled')) AS unused_checkouts,
    (SELECT COUNT(*) FROM subscriptions WHERE account_id = a.id) AS subscriptions,
    (SELECT COUNT(*) FROM downloads WHERE account_id = a.id) AS downloads,
    (SELECT COUNT(*) FROM installations WHERE account_id = a.id) AS installations,
    (SELECT COUNT(*) FROM incidents WHERE account_id = a.id) AS incidents,
    (SELECT COUNT(*) FROM incidents WHERE account_id = a.id AND log_json IS NOT NULL) AS incident_logs
    FROM accounts a WHERE a.id = ?`).bind(id).first();
}

function stripeOptions(env, clock) {
  return {
    nowMillis: clock,
    fetchImpl: fetch.bind(globalThis),
    stripeSecretKey: stripeKeyFromEnvironment(env),
    catalog: launchCatalog(env),
    stripePriceMonthly: env.STRIPE_PRICE_MONTHLY,
    stripePriceYearly: env.STRIPE_PRICE_YEARLY,
  };
}

async function recheck(db, env, clock, admin, id, body) {
  const checkout = body.checkout_id;
  if (Object.keys(body).length !== 1 || typeof checkout !== "string" || !checkout || checkout.length > 128) {
    throw invalid("checkout_id", "Provide a checkout ID.");
  }
  const row = await db.prepare("SELECT plan FROM checkouts WHERE account_id = ? AND id = ? AND stripe_session_id IS NOT NULL")
    .bind(id, checkout).first();
  if (!row?.plan) throw missing("Stripe checkout not found for this account");
  const launch = new LaunchCheckouts(db, stripeOptions(env, clock));
  const lifetime = row.plan === "lifetime";
  const checked = await (lifetime ? launch.recheckLifetime(id, checkout) : launch.recheckSubscription(id, checkout));
  await logAdminAction(db, lifetime ? "billing.recheck_lifetime" : "billing.recheck_subscription",
    admin.id, id, checked ? "completed" : "no_match", checked ? { checkout } : {});
  return json({ checked });
}

async function incident(db, id, operation, now) {
  if (!isDownloadID(id)) throw invalid("id", "Invalid incident ID.");
  if (operation === "log.txt") {
    const row = await db.prepare(`SELECT id, received_at, log_json FROM incidents WHERE id = ? AND log_json IS NOT NULL
      AND (log_expires_at IS NULL OR log_expires_at > ?)`).bind(id, now).first();
    if (!row) throw missing("Diagnostic log unavailable");
    return new Response(incidentText(row), { headers: {
      "Cache-Control": "private, no-store",
      "Content-Type": "text/plain; charset=utf-8",
      "Content-Disposition": `attachment; filename="OfficeResume-${id}.txt"`,
      "X-Content-Type-Options": "nosniff",
    } });
  }
  const row = await db.prepare(`SELECT ${incidentColumns}, (i.log_json IS NOT NULL AND
      (i.log_expires_at IS NULL OR i.log_expires_at > ?)) AS log_available
    FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id WHERE i.id = ?`).bind(now, id).first();
  if (!row) throw missing("Incident not found");
  return json(row);
}

export async function serveAdminTool(parts, { db, env, clock, admin, now, readBody }) {
  const [name, id, operation] = parts;
  if (name === "billing-check") {
    const checks = await checkStripeBilling(stripeOptions(env, clock), env.STRIPE_TEST_MODE_ONLY === "true");
    return json({ checks });
  }
  if (id.length > 128) throw invalid("id", "Invalid record ID.");
  if (name === "incidents") return incident(db, id, operation, now);
  if (operation === "stripe-recheck") return recheck(db, env, clock, admin, id, await readBody());

  const result = operation === "deletion-preview" ? await readDeletionPreview(db, id) : await readAccount(db, id, now);
  if (!result) throw missing("Account not found");
  return json(result);
}
