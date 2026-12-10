export const tables = ["accounts", "checkouts", "subscriptions", "downloads", "installations", "incidents"];

// Publish explicit projections. Session hashes, handoff hashes, payment details
// and diagnostic logs stay behind their existing backend/admin routes.
const tableQueries = {
  accounts: `SELECT a.id, a.email, a.email_verified_at, a.trial_ends_at, a.complimentary_enabled, a.complimentary_version,
    s.plan AS subscription_plan, s.period_ends_at AS subscription_ends_at,
    (SELECT MAX(updates_until) FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
      AND state = 'paid' AND license_revoked_at IS NULL) AS updates_until,
    (SELECT plan FROM checkouts WHERE account_id = a.id AND intro_applied = 1 AND state = 'paid') AS discount,
    (SELECT COUNT(*) FROM downloads WHERE account_id = a.id) AS downloads,
    (SELECT COUNT(activated_at) FROM downloads WHERE account_id = a.id) AS activations,
    (SELECT MIN(activated_at) FROM downloads WHERE account_id = a.id) AS first_activated,
    (SELECT MAX(activated_at) FROM downloads WHERE account_id = a.id) AS last_activated,
    (SELECT COUNT(*) FROM installations WHERE account_id = a.id) AS installs,
    (SELECT MAX(build) FROM installations WHERE account_id = a.id) AS latest_build,
    MAX(COALESCE((SELECT MAX(recorded_at) FROM installations WHERE account_id = a.id), 0),
      COALESCE((SELECT MAX(installed_at) FROM downloads WHERE account_id = a.id), 0)) AS last_installed
    FROM accounts a LEFT JOIN subscriptions s ON s.stripe_subscription_id = (
      SELECT stripe_subscription_id FROM subscriptions WHERE account_id = a.id AND status IN ('active','trialing')
        AND period_ends_at > ? ORDER BY period_ends_at DESC LIMIT 1)`,
  checkouts: `SELECT c.id, c.account_id, a.email, c.state, c.plan, c.intro_applied, c.created_at,
    c.paid_at, c.updates_until, c.license_revoked_at, c.total_cents FROM checkouts c JOIN accounts a ON a.id = c.account_id`,
  subscriptions: `SELECT s.stripe_subscription_id AS id, s.account_id, a.email, s.checkout_id, s.plan, s.status, s.period_ends_at
    FROM subscriptions s JOIN accounts a ON a.id = s.account_id`,
  downloads: `SELECT d.id, d.source, d.downloaded_at, d.installed_at, d.activated_at, a.email
    FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id`,
  installations: `SELECT i.installation_id || '/' || CAST(i.build AS TEXT) AS id, i.installation_id, i.build, i.recorded_at,
    a.email FROM installations i LEFT JOIN accounts a ON a.id = i.account_id`,
  incidents: `SELECT i.id, i.received_at, a.email, i.app_version, i.build, i.resolved_at, i.resolved_at IS NOT NULL AS resolved, i.log_json IS NOT NULL AS has_log
    FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id`,
};

export function recordQuery(db, table, now, condition, args) {
  const query = tableQueries[table];
  return db.prepare(`SELECT * FROM (${query}) r ${condition}`).bind(...(table === "accounts" ? [now] : []), ...args);
}

export const record = (db, table, id, now) => recordQuery(db, table, now, "WHERE r.id = ?", [id]).first();

export async function list(db, table, after, limit, now) {
  const { results } = await recordQuery(db, table, now, "WHERE r.id > ? ORDER BY r.id LIMIT ?", [after, limit + 1]).all();
  const records = results.slice(0, limit);
  return { records, next: results.length > limit ? records.at(-1).id : null };
}
