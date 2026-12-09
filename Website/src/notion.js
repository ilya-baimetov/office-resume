import { logAdminAction, logFailure } from "./operations.js";
import { NotionError, notionClient, richText, title, plain, updatePage, RUN_MILLIS } from "../notion-reports/src/notion-api.js";

const BATCH_SIZE = 3;
const RETRY_MILLIS = 10 * 60_000;
const ACTIVE_GRANT = "Perpetual · active until revoked";
const WEEK_MILLIS = 7 * 86_400_000;
const FUNNEL_WEEKS = 8;

async function upsertPage(notion, source, key, value, id, properties, lock = true) {
  if (id) {
    try {
      return await updatePage(notion, id, properties, lock);
    } catch (error) {
      if (!(error instanceof NotionError) || ![400, 404].includes(error.status)) throw error;
      if (error.status === 400) {
        const page = await notion("GET", `/pages/${id}`);
        if (!page.in_trash && !page.archived) throw error;
      }
    }
  }
  const matches = await notion("POST", `/data_sources/${source}/query`, {
    filter: { property: key, title: { equals: value } }, page_size: 2,
  });
  if (matches.results.length > 1) throw new Error("Duplicate Notion key");
  if (matches.results.length === 1) return updatePage(notion, matches.results[0].id, properties, lock);
  const page = await notion("POST", "/pages", { parent: { type: "data_source_id", data_source_id: source }, properties });
  return lock ? notion("PATCH", `/pages/${page.id}`, { is_locked: true }) : page;
}

async function syncRows(operation, rows, now, sync, retry) {
  for (const row of rows) {
    try {
      await sync(row);
    } catch (error) {
      const retryAt = error instanceof NotionError && error.retryAt !== null ? error.retryAt : now + RETRY_MILLIS;
      await retry(row, retryAt);
      if (error instanceof NotionError && error.retryAt !== null) throw error;
      logFailure("notion." + operation, error);
    }
  }
}

async function syncAccess(db, notion, source, now, roster = false) {
  const { results } = await db.prepare(`SELECT id, email, complimentary_enabled, complimentary_version, notion_grant_page_id
    FROM accounts WHERE complimentary_version > 0 AND complimentary_version IS NOT notion_grant_version
      AND COALESCE(notion_grant_retry_at, 0) <= ? ORDER BY email LIMIT ?`).bind(now, BATCH_SIZE).all();
  await syncRows("grants", results, now, async row => {
    let pageID = row.notion_grant_page_id;
    if (roster && !row.complimentary_enabled) {
      if (pageID) await notion("PATCH", `/pages/${pageID}`, { in_trash: true });
    } else {
      if (pageID && roster) {
        try {
          const page = await notion("GET", `/pages/${pageID}`);
          if (page.in_trash || page.archived) pageID = null;
        } catch (error) {
          if (!(error instanceof NotionError) || error.status !== 404) throw error;
          pageID = null;
        }
      }
      const status = row.complimentary_enabled ? ACTIVE_GRANT : "Revoked";
      const page = await upsertPage(notion, source, "Email", row.email, pageID, {
        Email: title(row.email), "Grant term": { select: { name: "Perpetual" } }, Request: { select: null },
        "Sync status": { rich_text: [richText(status)] },
      }, !roster);
      pageID = page.id;
    }
    await db.prepare(`UPDATE accounts SET notion_grant_page_id = ?, notion_grant_retry_at = NULL,
      notion_grant_version = ? WHERE id = ? AND complimentary_version = ?`)
      .bind(pageID, row.complimentary_version, row.id, row.complimentary_version).run();
  }, (row, retryAt) => db.prepare("UPDATE accounts SET notion_grant_retry_at = ? WHERE id = ? AND complimentary_version = ?")
    .bind(retryAt, row.id, row.complimentary_version).run());
}

function grantEmail(page) {
  const email = plain(page.properties?.Email?.title).trim().toLowerCase();
  return email.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? email : null;
}

async function syncFreeUsers(db, notion, source, now, acceptAfter) {
  const pages = new Map();
  let cursor;
  do {
    const listing = await notion("POST", `/data_sources/${source}/query`, {
      page_size: 100, ...(cursor && { start_cursor: cursor }),
    });
    for (const page of listing.results) {
      if (!page.in_trash && !page.archived) pages.set(page.id, page);
    }
    if (listing.has_more && (!listing.next_cursor || listing.next_cursor === cursor)) {
      throw new Error("Incomplete Free Users listing");
    }
    cursor = listing.has_more ? listing.next_cursor : null;
  } while (cursor);

  const { results: accounts } = await db.prepare(`SELECT id, email, complimentary_enabled, complimentary_version,
    notion_grant_page_id, notion_grant_version, notion_grant_retry_at FROM accounts WHERE complimentary_version > 0
    ORDER BY COALESCE(notion_grant_retry_at, 0), id`).all();
  const byEmail = new Map(accounts.map(row => [row.email, row]));
  const byPage = new Map(accounts.filter(row => row.notion_grant_page_id).map(row => [row.notion_grant_page_id, row]));
  const emailCounts = new Map();
  for (const page of pages.values()) {
    const email = grantEmail(page);
    if (email) emailCounts.set(email, (emailCounts.get(email) ?? 0) + 1);
  }

  let actions = 0;
  for (const row of accounts) {
    if (actions >= BATCH_SIZE) break;
    if (!row.notion_grant_page_id || row.notion_grant_version !== row.complimentary_version ||
        row.notion_grant_retry_at > now) continue;
    const page = pages.get(row.notion_grant_page_id);
    const needsRepair = page && (page.is_locked || plain(page.properties?.Email?.title) !== row.email ||
        plain(page.properties?.["Sync status"]?.rich_text) !== ACTIVE_GRANT);
    if (!row.complimentary_enabled || (page && !needsRepair)) continue;
    actions++;
    await syncRows("free_users", [row], now, async () => {
      if (needsRepair) {
        // Notion disables Move to Trash for locked rows. Keep the roster
        // removable and repair an edited email from D1's canonical identity.
        await updatePage(notion, page.id, { Email: title(row.email), "Sync status": { rich_text: [richText(ACTIVE_GRANT)] } }, false);
        return;
      }
      let missing = null;
      try { missing = await notion("GET", `/pages/${row.notion_grant_page_id}`); }
      catch (error) {
        // A 404 can also mean that Notion changed the connection's permissions.
        if (!(error instanceof NotionError) || error.status !== 404) throw error;
      }
      if (!missing?.in_trash && !missing?.archived) {
        await db.prepare(`UPDATE accounts SET notion_grant_retry_at = ? WHERE id = ? AND complimentary_version = ?`)
          .bind(now + RETRY_MILLIS, row.id, row.complimentary_version).run();
        return;
      }
      const removed = await db.prepare(`UPDATE accounts SET complimentary_enabled = 0,
        complimentary_version = complimentary_version + 1, notion_grant_version = complimentary_version + 1,
        notion_grant_retry_at = NULL
        WHERE id = ? AND complimentary_version = ? AND notion_grant_page_id = ? RETURNING id`)
        .bind(row.id, row.complimentary_version, row.notion_grant_page_id).first();
      if (removed) await logAdminAction(db, "complimentary.remove", "notion", removed.id, "applied");
    }, (failed, retryAt) => db.prepare(`UPDATE accounts SET notion_grant_retry_at = ?
      WHERE id = ? AND complimentary_version = ?`).bind(retryAt, failed.id, failed.complimentary_version).run());
  }

  for (const page of pages.values()) {
    if (actions >= BATCH_SIZE) break;
    if (byPage.has(page.id) || !(Date.parse(page.created_time) >= acceptAfter) ||
        plain(page.properties?.["Sync status"]?.rich_text)) continue;
    const email = grantEmail(page);
    const existing = byEmail.get(email);
    if (!email || emailCounts.get(email) !== 1 || existing?.complimentary_enabled ||
        (existing && existing.complimentary_version !== existing.notion_grant_version)) continue;
    actions++;
    // Remember the page in the same write as the grant. A failed Notion
    // acknowledgement can be retried without granting twice or changing trial dates.
    await syncRows("free_users", [page], now, async () => {
      const granted = await db.prepare(`INSERT INTO accounts
        (email, created_at, complimentary_enabled, complimentary_version, notion_grant_page_id)
        VALUES (?, ?, 1, 1, ?) ON CONFLICT(email) DO UPDATE SET
          complimentary_enabled = 1, complimentary_version = accounts.complimentary_version + 1,
          notion_grant_page_id = excluded.notion_grant_page_id, notion_grant_version = NULL,
          notion_grant_retry_at = NULL
        WHERE accounts.complimentary_enabled = 0 AND accounts.complimentary_version = ? RETURNING id`)
        .bind(email, now, page.id, existing?.complimentary_version ?? 0).first();
      if (granted) await logAdminAction(db, "complimentary.grant", "notion", granted.id, "applied");
    }, async () => {});
  }
  await syncAccess(db, notion, source, now, true);
}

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

// Notion initiates this pull to keep the existing Free Users controls working.
export async function syncNotionGrants(env, { fetchImpl = fetch.bind(globalThis), now = Date.now } = {}) {
  const { NOTION_SYNC_TOKEN, NOTION_FREE_USERS, NOTION_FREE_USERS_ACCEPT_AFTER, ENTITLEMENTS_DB: db } = env;
  if (!NOTION_SYNC_TOKEN || !NOTION_FREE_USERS) return;
  const notion = notionClient(NOTION_SYNC_TOKEN, fetchImpl, now, AbortSignal.timeout(RUN_MILLIS));
  const stamp = now();
  const cutoff = Date.parse(NOTION_FREE_USERS_ACCEPT_AFTER);
  if (Number.isFinite(cutoff)) await syncFreeUsers(db, notion, NOTION_FREE_USERS, stamp, cutoff);
  else await syncAccess(db, notion, NOTION_FREE_USERS, stamp);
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
