const WEEK_MILLIS = 7 * 86_400_000;
const FUNNEL_WEEKS = 8;

function weeklyFunnelQuery(db, now) {
  const monday = new Date(now);
  monday.setUTCHours(0, 0, 0, 0);
  monday.setUTCDate(monday.getUTCDate() - (monday.getUTCDay() + 6) % 7);
  const oldest = monday.getTime() - (FUNNEL_WEEKS - 1) * WEEK_MILLIS;
  return db.prepare(`
    WITH RECURSIVE weeks(week) AS (
      SELECT ?1 UNION ALL SELECT week + ?2 FROM weeks WHERE week < ?3
    ), activity AS (
      SELECT downloaded_at - ((downloaded_at - ?1) % ?2) AS week,
        count(*) FILTER (WHERE source = 'website') AS website,
        count(*) FILTER (WHERE source = 'website' AND installed_at <= ?4) AS installed,
        count(*) FILTER (WHERE source = 'in_app') AS updater
      FROM downloads WHERE downloaded_at BETWEEN ?1 AND ?4 GROUP BY 1
    ), conversions AS (
      SELECT d.downloaded_at - ((d.downloaded_at - ?1) % ?2) AS week,
        count(*) AS trials,
        count(*) FILTER (WHERE EXISTS (
          SELECT 1 FROM checkouts c WHERE c.account_id = a.id AND c.state = 'paid'
            AND c.paid_at BETWEEN a.trial_started_at AND ?4
        )) AS paid
      FROM downloads d JOIN accounts a ON a.id = d.account_id
      WHERE d.source = 'website' AND d.downloaded_at BETWEEN ?1 AND ?4 AND d.activated_at <= ?4
        AND a.email_verified_at <= ?4 AND a.trial_started_at BETWEEN d.downloaded_at AND ?4
        AND NOT EXISTS (
          SELECT 1 FROM downloads earlier
          WHERE earlier.account_id = a.id AND earlier.source = 'website' AND earlier.activated_at <= ?4
            AND (earlier.downloaded_at, earlier.id) < (d.downloaded_at, d.id)
        )
      GROUP BY 1
    )
    SELECT weeks.week, COALESCE(activity.website, 0) AS website, COALESCE(activity.installed, 0) AS installed,
      COALESCE(conversions.trials, 0) AS trials, COALESCE(conversions.paid, 0) AS paid,
      COALESCE(activity.updater, 0) AS updater
    FROM weeks LEFT JOIN activity USING (week) LEFT JOIN conversions USING (week)
    ORDER BY weeks.week DESC
  `).bind(oldest, WEEK_MILLIS, monday.getTime(), now);
}

export async function weeklyLaunchFunnel(db, now) {
  return (await weeklyFunnelQuery(db, now).all()).results;
}

export async function readNotionReport(db, now, origin, views = null) {
  const queries = {
    users: () => db.prepare(`WITH users AS (
      SELECT id, email, email_verified_at, trial_ends_at, complimentary_enabled
      FROM accounts WHERE email_verified_at IS NOT NULL OR complimentary_version > 0
    )
  SELECT users.*, sub.plan AS subscription_plan,
    (SELECT MAX(updates_until) FROM checkouts WHERE account_id = users.id AND plan = 'lifetime'
      AND state = 'paid' AND license_revoked_at IS NULL) AS updates_until,
    (SELECT plan FROM checkouts WHERE account_id = users.id AND intro_applied = 1 AND state = 'paid') AS discount,
    (SELECT COUNT(*) FROM downloads WHERE account_id = users.id) AS downloads,
    (SELECT COUNT(activated_at) FROM downloads WHERE account_id = users.id) AS activations,
    (SELECT MIN(activated_at) FROM downloads WHERE account_id = users.id) AS first_activated,
    (SELECT MAX(activated_at) FROM downloads WHERE account_id = users.id) AS last_activated,
    (SELECT COUNT(*) FROM installations WHERE account_id = users.id) AS installs,
    (SELECT MAX(build) FROM installations WHERE account_id = users.id) AS latest_build,
    MAX(COALESCE((SELECT MAX(recorded_at) FROM installations WHERE account_id = users.id), 0),
      COALESCE((SELECT MAX(installed_at) FROM downloads WHERE account_id = users.id), 0)) AS last_installed
  FROM users LEFT JOIN subscriptions sub ON sub.stripe_subscription_id = (
    SELECT stripe_subscription_id FROM subscriptions WHERE account_id = users.id AND status IN ('active','trialing')
      AND period_ends_at > ? ORDER BY period_ends_at DESC LIMIT 1)`).bind(now),
    downloads: () => db.prepare(`SELECT d.id, d.source, d.downloaded_at, d.installed_at, d.activated_at, a.email
      FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id ORDER BY d.id`),
    installs: () => db.prepare(`SELECT i.installation_id, i.build, i.recorded_at, a.email
      FROM installations i LEFT JOIN accounts a ON a.id = i.account_id ORDER BY i.installation_id, i.build`),
    incidents: () => db.prepare(`SELECT i.id, i.received_at, a.email, i.app_version, i.build, i.resolved_at, i.log_json IS NOT NULL AS has_log
      FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id ORDER BY i.id`),
    metrics: () => db.prepare(`SELECT count(*) AS downloads, count(installed_at) AS installed, count(activated_at) AS activated,
    count(CASE WHEN source = 'website' THEN 1 END) AS website,
    count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app,
    (SELECT count(*) FROM installations) AS builds,
    (SELECT count(*) FROM accounts WHERE complimentary_enabled = 1) AS grants,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'monthly') AS monthly,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'yearly') AS yearly,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'lifetime') AS lifetime
    FROM downloads`),
    funnel: () => weeklyFunnelQuery(db, now),
  };
  const names = views ? [...views] : Object.keys(queries);
  const results = await db.batch(names.map(name => queries[name]()));
  return {
    version: 1, origin, generatedAt: now,
    ...Object.fromEntries(names.map((name, index) => [name, name === "metrics" ? results[index].results[0] : results[index].results])),
  };
}
