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

export async function readSummary(db, now) {
  const [metrics, funnel] = await db.batch([
    db.prepare(`SELECT count(*) AS downloads, count(installed_at) AS installed, count(activated_at) AS activated,
      count(CASE WHEN source = 'website' THEN 1 END) AS website,
      count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app,
      (SELECT count(*) FROM installations) AS builds,
      (SELECT count(*) FROM accounts WHERE complimentary_enabled = 1) AS grants,
      (SELECT count(*) FROM accounts WHERE email_verified_at IS NOT NULL) AS users,
      (SELECT count(DISTINCT account_id) FROM checkouts WHERE state = 'paid') AS paid_accounts,
      (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'monthly') AS monthly,
      (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'yearly') AS yearly,
      (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'lifetime') AS lifetime
      FROM downloads`),
    weeklyFunnelQuery(db, now),
  ]);
  return { generatedAt: now, metrics: metrics.results[0], funnel: funnel.results };
}
