import { logAdminAction, logBacklog, logFailure } from "./operations.js";

const NOTION_ORIGIN = "https://api.notion.com/v1";
const NOTION_VERSION = "2025-09-03";
const BATCH_SIZE = 3;
const RETRY_MILLIS = 10 * 60_000;
const SYNC_LEASE = "job:notion-sync";
const LEASE_MILLIS = 5 * 60_000;
const RUN_MILLIS = 90_000;
const ACTIVE_GRANT = "Perpetual · active until revoked";
const METRICS = ["Downloads", "Version installs", "Free users", "Launch discounts", "Last synced"];
const FUNNEL_TITLE = "Weekly launch funnel";
const FUNNEL_COLUMNS = ["Week of (UTC)", "Website downloads", "Linked installs", "Verified trials", "Paid accounts", "Updater downloads"];
const WEEK_MILLIS = 7 * 86_400_000;
const FUNNEL_WEEKS = 8;

class NotionError extends Error {
  constructor(status, retryAt) {
    super(`Notion request returned HTTP ${status}`);
    this.status = status;
    this.retryAt = retryAt;
  }
}

function notionClient(token, fetchImpl, now, deadline) {
  return async (method, path, body) => {
    const response = await fetchImpl(NOTION_ORIGIN + path, {
      method,
      redirect: "manual",
      headers: { Authorization: `Bearer ${token}`, "Notion-Version": NOTION_VERSION, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.any([deadline, AbortSignal.timeout(12_000)]),
    });
    if (!response.ok) {
      const retryAfter = response.headers.get("Retry-After");
      const seconds = retryAfter !== null && /^\d+$/.test(retryAfter) ? Number(retryAfter) : NaN;
      const limited = response.status === 429 || response.status === 529;
      const received = now();
      const due = received + seconds * 1000;
      throw new NotionError(response.status, limited
        ? (Number.isSafeInteger(due) ? Math.max(received + 1000, due) : received + RETRY_MILLIS)
        : null);
    }
    return response.json();
  };
}

const richText = (content, annotations) => ({ type: "text", text: { content }, ...(annotations && { annotations }) });
const linkedText = (content, url) => ({ rich_text: [{ type: "text", text: { content, link: { url } } }] });
const title = value => ({ title: [richText(value)] });
const date = value => ({ date: value == null ? null : { start: new Date(value).toISOString() } });
const plain = runs => runs?.map(run => run.plain_text ?? run.text?.content ?? "").join("") ?? "";

const updatePage = (notion, id, properties, lock) => notion("PATCH", `/pages/${id}`, {
  properties, is_locked: lock,
});

async function upsertPage(notion, source, key, value, id, properties, lock = true) {
  if (id) {
    try {
      return await updatePage(notion, id, properties, lock);
    } catch (error) {
      if (!(error instanceof NotionError) || error.status !== 404) throw error;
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

async function syncDownloads(db, notion, source, now) {
  const { results } = await db.prepare(`SELECT d.id, d.source, d.downloaded_at, d.installed_at, d.activated_at,
    d.account_id, a.email, d.notion_page_id FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id
    WHERE d.notion_dirty = 1 AND COALESCE(d.notion_retry_at, 0) <= ? ORDER BY d.downloaded_at, d.id LIMIT ?`)
    .bind(now, BATCH_SIZE).all();
  logBacklog("notion.downloads", results[0]?.downloaded_at, now);
  await syncRows("downloads", results, now, async row => {
    const page = await upsertPage(notion, source, "Download ID", row.id, row.notion_page_id, {
      "Download ID": title(row.id),
      Source: { select: { name: row.source === "in_app" ? "In-app update" : "Website" } },
      Downloaded: date(row.downloaded_at), Installed: date(row.installed_at), Activated: date(row.activated_at),
      "Verified email": { email: row.email },
    });
    await db.prepare(`UPDATE downloads SET notion_page_id = ?, notion_retry_at = NULL,
      notion_dirty = CASE WHEN installed_at IS ? AND activated_at IS ? AND account_id IS ? THEN 0 ELSE 1 END
      WHERE id = ?`).bind(page.id, row.installed_at, row.activated_at, row.account_id, row.id).run();
  }, (row, retryAt) => db.prepare("UPDATE downloads SET notion_retry_at = ? WHERE id = ?").bind(retryAt, row.id).run());
}

async function syncInstalls(db, notion, source, now) {
  const { results } = await db.prepare(`SELECT i.installation_id, i.build, i.recorded_at, i.account_id, a.email FROM installations i
    LEFT JOIN accounts a ON a.id = i.account_id WHERE i.notion_page_id IS NULL AND COALESCE(i.notion_retry_at, 0) <= ?
    ORDER BY i.recorded_at, i.installation_id, i.build LIMIT ?`).bind(now, BATCH_SIZE).all();
  logBacklog("notion.installs", results[0]?.recorded_at, now);
  await syncRows("installs", results, now, async row => {
    const key = `${row.installation_id}/${row.build}`;
    const page = await upsertPage(notion, source, "Install ID", key, null, {
      "Install ID": title(key), "Installation ID": { rich_text: [richText(row.installation_id)] },
      Build: { number: row.build }, "Verified email": { email: row.email }, Recorded: date(row.recorded_at),
    });
    await db.prepare(`UPDATE installations SET notion_page_id = ?, notion_retry_at = NULL
      WHERE installation_id = ? AND build = ? AND account_id IS ?`)
      .bind(page.id, row.installation_id, row.build, row.account_id).run();
  }, (row, retryAt) => db.prepare(`UPDATE installations SET notion_retry_at = ?
    WHERE installation_id = ? AND build = ? AND account_id IS ?`)
    .bind(retryAt, row.installation_id, row.build, row.account_id).run());
}

async function syncIncidents(db, notion, source, now) {
  const { results } = await db.prepare(`SELECT i.id, i.received_at, i.account_id, a.email, i.app_version, i.build, i.resolved_at,
    i.log_json IS NOT NULL AS has_log, i.notion_page_id FROM incidents i LEFT JOIN accounts a ON a.id = i.account_id
    WHERE i.notion_dirty = 1 AND COALESCE(i.notion_retry_at, 0) <= ? ORDER BY i.received_at, i.id LIMIT ?`)
    .bind(now, BATCH_SIZE).all();
  await syncRows("incidents", results, now, async row => {
    const detailURL = `https://officeresume.com/admin/incidents/${row.id}`;
    const page = await upsertPage(notion, source, "Incident ID", row.id, row.notion_page_id, {
      "Incident ID": title(row.id), Received: date(row.received_at),
      Status: { select: { name: row.resolved_at === null ? "Open" : "Resolved" } },
      "App version": { rich_text: [richText(row.app_version)] }, Build: { number: row.build },
      "Verified email": { email: row.email },
      Log: linkedText("incident", detailURL),
      "Direct download": row.has_log ? linkedText("log", `${detailURL}/log.txt`) : { rich_text: [] },
    });
    await db.prepare(`UPDATE incidents SET notion_page_id = ?, notion_retry_at = NULL,
      notion_dirty = CASE WHEN resolved_at IS ? AND (log_json IS NOT NULL) = ? AND account_id IS ?
        THEN 0 ELSE 1 END WHERE id = ?`)
      .bind(page.id, row.resolved_at, row.has_log, row.account_id, row.id).run();
  }, (row, retryAt) => db.prepare("UPDATE incidents SET notion_retry_at = ? WHERE id = ?").bind(retryAt, row.id).run());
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
    if (page && row.complimentary_enabled && (page.is_locked || plain(page.properties?.Email?.title) !== row.email ||
        plain(page.properties?.["Sync status"]?.rich_text) !== ACTIVE_GRANT)) {
      actions++;
      // Notion disables Move to Trash for locked rows. Keep the roster
      // removable and repair an edited email from D1's canonical identity.
      await updatePage(notion, page.id, { Email: title(row.email), "Sync status": { rich_text: [richText(ACTIVE_GRANT)] } }, false);
    } else if (!page && row.complimentary_enabled) {
      actions++;
      let missing = null;
      try { missing = await notion("GET", `/pages/${row.notion_grant_page_id}`); }
      catch (error) {
        // A 404 can also mean that Notion changed the connection's permissions.
        if (!(error instanceof NotionError) || error.status !== 404) throw error;
      }
      if (!missing?.in_trash && !missing?.archived) {
        await db.prepare(`UPDATE accounts SET notion_grant_retry_at = ? WHERE id = ? AND complimentary_version = ?`)
          .bind(now + RETRY_MILLIS, row.id, row.complimentary_version).run();
        continue;
      }
      const removed = await db.prepare(`UPDATE accounts SET complimentary_enabled = 0,
        complimentary_version = complimentary_version + 1, notion_grant_version = complimentary_version + 1,
        notion_user_synced_at = NULL, notion_user_retry_at = NULL, notion_grant_retry_at = NULL
        WHERE id = ? AND complimentary_version = ? AND notion_grant_page_id = ? RETURNING id`)
        .bind(row.id, row.complimentary_version, row.notion_grant_page_id).first();
      if (removed) logAdminAction("complimentary.remove", "notion", removed.id, "applied");
    }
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
    const granted = await db.prepare(`INSERT INTO accounts
      (email, created_at, complimentary_enabled, complimentary_version, notion_grant_page_id)
      VALUES (?, ?, 1, 1, ?) ON CONFLICT(email) DO UPDATE SET
        complimentary_enabled = 1, complimentary_version = accounts.complimentary_version + 1,
        notion_grant_page_id = excluded.notion_grant_page_id, notion_grant_version = NULL,
        notion_grant_retry_at = NULL, notion_user_synced_at = NULL, notion_user_retry_at = NULL
      WHERE accounts.complimentary_enabled = 0 AND accounts.complimentary_version = ? RETURNING id`)
      .bind(email, now, page.id, existing?.complimentary_version ?? 0).first();
    if (granted) logAdminAction("complimentary.grant", "notion", granted.id, "applied");
  }
  await syncAccess(db, notion, source, now, true);
}

async function syncUsers(db, notion, source, now) {
  const { results } = await db.prepare(`WITH users AS (
    SELECT id, email, email_verified_at, trial_ends_at, complimentary_enabled, notion_user_page_id
    FROM accounts WHERE (email_verified_at IS NOT NULL OR complimentary_enabled = 1 OR notion_user_page_id IS NOT NULL)
      AND (notion_user_retry_at IS NULL OR notion_user_retry_at <= ?)
    ORDER BY notion_user_synced_at, id LIMIT ?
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
      AND period_ends_at > ? ORDER BY period_ends_at DESC LIMIT 1)`).bind(now, BATCH_SIZE, now).all();
  await syncRows("users", results, now, async row => {
    const plans = { monthly: "Monthly", yearly: "Annual", lifetime: "Lifetime" };
    const paid = [plans[row.subscription_plan], row.updates_until && "Lifetime"].filter(Boolean).join(" + ");
    const access = row.complimentary_enabled ? "Complimentary · perpetual" : paid || (row.trial_ends_at > now ? "Trial" : "Inactive");
    const page = await upsertPage(notion, source, "Email", row.email, row.notion_user_page_id, {
      Access: { rich_text: [richText(access)] },
      "Paid plan": { rich_text: paid ? [richText(paid)] : [] },
      "Lifetime updates through": date(row.updates_until),
      "Launch discount": { rich_text: row.discount ? [richText(plans[row.discount])] : [] },
      Email: title(row.email), Downloads: { number: row.downloads }, "Version installs": { number: row.installs },
      "Latest build": { number: row.latest_build }, "Last installed": date(row.last_installed || null),
      "First verified": date(row.email_verified_at),
      Activations: { number: row.activations }, "First activated": date(row.first_activated), "Last activated": date(row.last_activated),
    });
    await db.prepare("UPDATE accounts SET notion_user_page_id = ?, notion_user_synced_at = ?, notion_user_retry_at = NULL WHERE id = ?")
      .bind(page.id, now, row.id).run();
  }, (row, retryAt) => db.prepare("UPDATE accounts SET notion_user_retry_at = ? WHERE id = ?").bind(retryAt, row.id).run());
}

async function findDashboard(notion, id) {
  const blocks = {};
  async function visit(parent) {
    let cursor;
    do {
      const query = new URLSearchParams({ page_size: "100" });
      if (cursor) query.set("start_cursor", cursor);
      const response = await notion("GET", `/blocks/${parent}/children?${query}`);
      for (const block of response.results) {
        const content = plain(block[block.type]?.rich_text);
        const label = METRICS.find(metric => content.startsWith(`${metric} ·`) || content.startsWith(`${metric}:`));
        if (label && ["callout", "paragraph"].includes(block.type)) blocks[label] = { id: block.id, type: block.type, content, parent };
        if (parent === id && block.type === "toggle" && content === FUNNEL_TITLE) blocks.funnel = block.id;
        if (block.has_children && ["column_list", "column", "callout"].includes(block.type)) await visit(block.id);
      }
      cursor = response.has_more ? response.next_cursor : null;
    } while (cursor);
  }
  await visit(id);
  if (!METRICS.every(label => blocks[label])) throw new Error("The OfficeResume dashboard counters could not be found");
  return blocks;
}

export async function weeklyLaunchFunnel(db, now) {
  const monday = new Date(now);
  monday.setUTCHours(0, 0, 0, 0);
  monday.setUTCDate(monday.getUTCDate() - (monday.getUTCDay() + 6) % 7);
  const oldest = monday.getTime() - (FUNNEL_WEEKS - 1) * WEEK_MILLIS;
  const { results } = await db.prepare(`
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
  `).bind(oldest, WEEK_MILLIS, monday.getTime(), now).all();
  return results;
}

function funnelRow(values) {
  return { type: "table_row", table_row: { cells: values.map(value => [richText(String(value))]) } };
}

async function updateFunnel(db, notion, page, funnel, anchor, now) {
  const rows = await weeklyLaunchFunnel(db, now);
  const children = [funnelRow(FUNNEL_COLUMNS), ...rows.map(row => funnelRow([
    new Date(row.week).toISOString().slice(0, 10), row.website, row.installed, row.trials, row.paid, row.updater,
  ]))];
  if (!funnel) {
    const result = await notion("PATCH", `/blocks/${page}/children`, {
      ...(anchor && { after: anchor }),
      children: [{ type: "toggle", toggle: { rich_text: [richText(FUNNEL_TITLE)], children: [
        { type: "paragraph", paragraph: { rich_text: [richText(
          "Website installs, verified trials and completed purchases count toward the original download week. Each verified account counts once. Updater downloads are counted separately.",
        )] } },
      ] } }],
    });
    funnel = result.results[0].id;
  }
  const { results: blocks } = await notion("GET", `/blocks/${funnel}/children`);
  const table = blocks.find(block => block.type === "table");
  if (!table) {
    await notion("PATCH", `/blocks/${funnel}/children`, {
      children: [{ type: "table", table: { table_width: FUNNEL_COLUMNS.length, has_column_header: true, children } }],
    });
    return;
  }
  if (table.table.table_width !== FUNNEL_COLUMNS.length) throw new Error("Weekly launch funnel table has a different width");
  const path = `/blocks/${table.id}/children`;
  const { results: existing } = await notion("GET", path);
  for (const [index, child] of children.entries()) {
    const row = existing[index];
    if (!row) {
      await notion("PATCH", path, { children: children.slice(index) });
      break;
    }
    const cells = child.table_row.cells;
    if (cells.some((cell, column) => plain(cell) !== plain(row.table_row.cells[column]))) {
      await notion("PATCH", `/blocks/${row.id}`, { table_row: child.table_row });
    }
  }
}

async function updateDashboard(db, notion, page, now) {
  const snapshot = await db.prepare(`SELECT count(*) AS downloads, count(installed_at) AS installed, count(activated_at) AS activated,
    count(CASE WHEN source = 'website' THEN 1 END) AS website,
    count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app,
    (SELECT count(*) FROM installations) AS builds,
    (SELECT count(*) FROM accounts WHERE complimentary_enabled = 1) AS grants,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'monthly') AS monthly,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'yearly') AS yearly,
    (SELECT count(*) FROM checkouts WHERE intro_applied = 1 AND state = 'paid' AND plan = 'lifetime') AS lifetime
    FROM downloads`).first();
  const blocks = await findDashboard(notion, page);
  const values = {
    Downloads: `${snapshot.downloads} total · ${snapshot.website} website · ${snapshot.in_app} in-app`,
    "Version installs": `${snapshot.builds} builds · ${snapshot.installed} downloads installed · ${snapshot.activated} activated`,
    "Free users": `${snapshot.grants} active`,
    "Launch discounts": `Monthly ${snapshot.monthly}/100 · Annual ${snapshot.yearly}/100 · Lifetime ${snapshot.lifetime}/100`,
  };
  for (const [label, value] of Object.entries(values)) {
    const { id, type, content } = blocks[label];
    if (content !== `${label} · ${value}`) {
      await notion("PATCH", `/blocks/${id}`, { [type]: { rich_text: [richText(label, { bold: true }), richText(` · ${value}`)] } });
    }
  }
  const { id, type, content } = blocks["Last synced"];
  const cadence = 15 * 60_000;
  const utc = new Date(Math.floor(now / cadence) * cadence).toISOString().slice(0, 16).replace("T", " ");
  const stamp = `Last synced: ${utc} UTC`;
  if (stamp !== content) {
    await notion("PATCH", `/blocks/${id}`, { [type]: { rich_text: [richText(stamp, { italic: true })] } });
  }
  await updateFunnel(db, notion, page, blocks.funnel, blocks["Last synced"].parent === page ? id : null, now);
}

export async function syncNotion(env, { fetchImpl = fetch.bind(globalThis), now = Date.now } = {}) {
  const { NOTION_SYNC_TOKEN, NOTION_HOME_PAGE, NOTION_DOWNLOADS, NOTION_INSTALLS, NOTION_FREE_USERS,
    NOTION_FREE_USERS_ACCEPT_AFTER, NOTION_USERS, NOTION_INCIDENTS, ENTITLEMENTS_DB: db } = env;
  if (!NOTION_SYNC_TOKEN || !db) return;
  const stamp = now();
  const acquired = await db.prepare(`INSERT INTO limits (key, window_started_at, request_count, expires_at)
    VALUES (?, ?, 1, ?) ON CONFLICT(key) DO UPDATE SET
      window_started_at = excluded.window_started_at, expires_at = excluded.expires_at
    WHERE limits.expires_at <= excluded.window_started_at RETURNING key`)
    .bind(SYNC_LEASE, stamp, stamp + LEASE_MILLIS).first();
  if (!acquired) return;
  const deadline = AbortSignal.timeout(RUN_MILLIS);
  const notion = notionClient(NOTION_SYNC_TOKEN, fetchImpl, now, deadline);
  const cutoff = Date.parse(NOTION_FREE_USERS_ACCEPT_AFTER);
  const jobs = [
    ["grants", NOTION_FREE_USERS, Number.isFinite(cutoff)
      ? (db, notion, source, now) => syncFreeUsers(db, notion, source, now, cutoff) : syncAccess],
    ["downloads", NOTION_DOWNLOADS, syncDownloads],
    ["installs", NOTION_INSTALLS, syncInstalls],
    ["users", NOTION_USERS, syncUsers],
    ["dashboard", NOTION_HOME_PAGE, updateDashboard],
    ["incidents", NOTION_INCIDENTS, syncIncidents],
  ];
  let deferUntil = null;
  try {
    for (const [label, id, run] of jobs) {
      if (!id) continue;
      try { await run(db, notion, id, stamp); }
      catch (error) {
        logFailure("notion." + label, error);
        if (error instanceof NotionError && error.retryAt !== null) {
          deferUntil = Math.max(error.retryAt, now() + 1000);
          break;
        }
        if (deadline.aborted) break;
      }
    }
  } finally {
    if (deferUntil === null) {
      await db.prepare("DELETE FROM limits WHERE key = ? AND window_started_at = ?").bind(SYNC_LEASE, stamp).run();
    } else {
      await db.prepare("UPDATE limits SET expires_at = ? WHERE key = ? AND window_started_at = ?")
        .bind(deferUntil, SYNC_LEASE, stamp).run();
    }
  }
}
