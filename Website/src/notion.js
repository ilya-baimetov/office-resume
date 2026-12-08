const NOTION_ORIGIN = "https://api.notion.com/v1";
const NOTION_VERSION = "2025-09-03";
const BATCH_SIZE = 3;
const FREE_YEAR_MS = 365 * 24 * 60 * 60 * 1000;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const METRICS = ["Downloads", "Version installs", "Free users", "Launch discounts", "Last synced"];

class NotionError extends Error {
  constructor(status) {
    super(`Notion request returned HTTP ${status}`);
    this.status = status;
  }
}

function notionClient(token, fetchImpl) {
  return async (method, path, body) => {
    const response = await fetchImpl(NOTION_ORIGIN + path, {
      method,
      redirect: "manual",
      headers: { Authorization: `Bearer ${token}`, "Notion-Version": NOTION_VERSION, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(12_000),
    });
    if (!response.ok) throw new NotionError(response.status);
    return response.json();
  };
}

const richText = (content, annotations) => ({ type: "text", text: { content }, ...(annotations && { annotations }) });
const linkedText = (content, url) => ({ rich_text: [{ type: "text", text: { content, link: { url } } }] });
const title = value => ({ title: [richText(value)] });
const date = value => ({ date: value === null ? null : { start: new Date(value).toISOString() } });
const plain = runs => runs?.map(run => run.plain_text ?? run.text?.content ?? "").join("") ?? "";

async function retrievePage(notion, id) {
  try {
    return await notion("GET", `/pages/${id}`);
  } catch (error) {
    if (error instanceof NotionError && error.status === 404) return null;
    throw error;
  }
}

const updatePage = (notion, id, properties, lock = false) => notion("PATCH", `/pages/${id}`, {
  properties, ...(lock ? { is_locked: true } : {}),
});

async function upsertPage(notion, source, key, value, id, properties) {
  if (id) {
    try {
      return await updatePage(notion, id, properties, true);
    } catch (error) {
      if (!(error instanceof NotionError) || error.status !== 404) throw error;
    }
  }
  const matches = await notion("POST", `/data_sources/${source}/query`, {
    filter: { property: key, title: { equals: value } }, page_size: 2,
  });
  if (matches.results.length > 1) throw new Error("Duplicate Notion key");
  if (matches.results.length === 1) return updatePage(notion, matches.results[0].id, properties, true);
  const page = await notion("POST", "/pages", { parent: { type: "data_source_id", data_source_id: source }, properties });
  return notion("PATCH", `/pages/${page.id}`, { is_locked: true });
}

async function syncDownloads(db, notion, source) {
  const { results } = await db.prepare(`SELECT id, source, downloaded_at, installed_at, activated_at, email, notion_page_id
    FROM downloads WHERE notion_dirty = 1 ORDER BY downloaded_at, id LIMIT ?`).bind(BATCH_SIZE).all();
  for (const row of results) {
    const page = await upsertPage(notion, source, "Download ID", row.id, row.notion_page_id, {
      "Download ID": title(row.id),
      Source: { select: { name: row.source === "in_app" ? "In-app update" : "Website" } },
      Downloaded: date(row.downloaded_at), Installed: date(row.installed_at), Activated: date(row.activated_at),
      "Verified email": { email: row.email },
    });
    await db.prepare(`UPDATE downloads SET notion_page_id = ?,
      notion_dirty = CASE WHEN installed_at IS ? AND activated_at IS ? AND email IS ? THEN 0 ELSE 1 END
      WHERE id = ?`).bind(page.id, row.installed_at, row.activated_at, row.email, row.id).run();
  }
}

async function syncInstalls(db, notion, source) {
  const { results } = await db.prepare(`SELECT installation_id, build, email, recorded_at FROM app_installations
    WHERE notion_page_id IS NULL ORDER BY recorded_at, installation_id, build LIMIT ?`).bind(BATCH_SIZE).all();
  for (const row of results) {
    const key = `${row.installation_id}/${row.build}`;
    const page = await upsertPage(notion, source, "Install ID", key, null, {
      "Install ID": title(key), "Installation ID": { rich_text: [richText(row.installation_id)] },
      Build: { number: row.build }, "Verified email": { email: row.email }, Recorded: date(row.recorded_at),
    });
    await db.prepare("UPDATE app_installations SET notion_page_id = ? WHERE installation_id = ? AND build = ?")
      .bind(page.id, row.installation_id, row.build).run();
  }
}

async function syncIncidents(db, notion, source) {
  const { results } = await db.prepare(`SELECT id, received_at, account_email, app_version, build, resolved_at,
    log_json IS NOT NULL AS has_log, notion_page_id FROM incidents WHERE notion_dirty = 1 ORDER BY received_at, id LIMIT ?`)
    .bind(BATCH_SIZE).all();
  for (const row of results) {
    const detailURL = `https://officeresume.com/admin/incidents/${row.id}`;
    const page = await upsertPage(notion, source, "Incident ID", row.id, row.notion_page_id, {
      "Incident ID": title(row.id), Received: date(row.received_at),
      Status: { select: { name: row.resolved_at === null ? "Open" : "Resolved" } },
      "App version": { rich_text: [richText(row.app_version)] }, Build: { number: row.build },
      "Verified email": { email: row.account_email },
      Log: linkedText("incident", detailURL),
      "Direct download": row.has_log ? linkedText("log", `${detailURL}/log.txt`) : { rich_text: [] },
    });
    await db.prepare(`UPDATE incidents SET notion_page_id = ?,
      notion_dirty = CASE WHEN resolved_at IS ? AND (log_json IS NOT NULL) = ? THEN 0 ELSE 1 END WHERE id = ?`)
      .bind(page.id, row.resolved_at, row.has_log, row.id).run();
  }
}

async function activePages(notion, source) {
  const pages = new Map();
  let cursor;
  do {
    const result = await notion("POST", `/data_sources/${source}/query`, {
      page_size: 100, ...(cursor ? { start_cursor: cursor } : {}),
    });
    for (const page of result.results) {
      if (page.parent?.data_source_id === source && !page.in_trash && !page.archived) pages.set(page.id, page);
    }
    cursor = result.has_more ? result.next_cursor : null;
  } while (cursor);
  return pages;
}

function emailOn(page) {
  return plain(page.properties.Email?.title).trim().toLowerCase();
}

async function setAccessStatus(notion, page, status) {
  if (plain(page.properties["Sync status"]?.rich_text) !== status) {
    await updatePage(notion, page.id, { "Sync status": { rich_text: [richText(status)] } });
  }
}

async function trashAccessPage(notion, page) {
  await notion("PATCH", `/pages/${page.id}`, { in_trash: true });
}

function accessStatus(expiresAt, now) {
  if (expiresAt === null) return "Perpetual · active until revoked";
  const day = new Date(expiresAt).toISOString().slice(0, 10);
  return expiresAt > now ? `Free until ${day} UTC` : `Expired ${day} UTC`;
}

async function syncAccess(db, notion, source, now) {
  const [pages, { results }] = await Promise.all([
    activePages(notion, source),
    db.prepare(`SELECT email, enabled, changed_at, notion_page_id, expires_at FROM complimentary_access
      WHERE enabled = 1 OR notion_page_id IS NOT NULL`).all(),
  ]);
  const known = new Map(results.map(row => [row.email, row]));
  for (const row of results) {
    if (!row.notion_page_id) continue;

    // Missing permissions and moved pages are not evidence of a removal.
    const page = pages.get(row.notion_page_id) ?? await retrievePage(notion, row.notion_page_id);
    pages.delete(row.notion_page_id);
    if (!page || page.parent?.data_source_id !== source) continue;
    const removed = page.in_trash || page.archived;
    if (!row.enabled || removed) {
      if (!removed) await trashAccessPage(notion, page);
      const changedAt = row.enabled ? now() : row.changed_at;
      await db.prepare(`UPDATE complimentary_access SET enabled = 0, changed_at = ?, notion_synced_at = ?, notion_page_id = NULL
        WHERE email = ? AND changed_at = ? AND notion_page_id = ?`)
        .bind(changedAt, changedAt, row.email, row.changed_at, row.notion_page_id).run();
      continue;
    }

    const status = accessStatus(row.expires_at, now());
    const term = row.expires_at === null ? "Perpetual" : "One year";
    if (!page.is_locked || plain(page.properties.Email?.title) !== row.email || page.properties.Request?.select ||
        plain(page.properties["Sync status"]?.rich_text) !== status || page.properties["Grant term"]?.select?.name !== term) {
      await updatePage(notion, page.id, {
        Email: title(row.email), Request: { select: null }, "Grant term": { select: { name: term } }, "Sync status": { rich_text: [richText(status)] },
      }, true);
    }
  }

  for (const page of [...pages.values()].sort((a, b) => a.created_time?.localeCompare(b.created_time) || a.id.localeCompare(b.id))) {
    const email = emailOn(page);
    if (email.length > 254 || !EMAIL.test(email)) {
      if (email) await setAccessStatus(notion, page, "Enter a valid email address.");
      continue;
    }
    if (known.get(email)?.notion_page_id) {
      await setAccessStatus(notion, page, "This email already has a row.");
      continue;
    }

    // Re-read a new row before granting in case the admin changed or trashed it.
    const latest = await retrievePage(notion, page.id);
    if (!latest || latest.in_trash || latest.archived || latest.parent?.data_source_id !== source ||
        emailOn(latest) !== email || latest.last_edited_time !== page.last_edited_time) continue;
    const stamp = now();
    const grant = await db.prepare(`INSERT INTO complimentary_access (email, enabled, changed_at, notion_page_id, notion_synced_at, expires_at)
      VALUES (?, 1, ?, ?, ?, ?) ON CONFLICT(email) DO UPDATE SET enabled = 1,
        changed_at = CASE WHEN enabled = 1 THEN changed_at ELSE excluded.changed_at END,
        expires_at = CASE WHEN enabled = 1 THEN expires_at ELSE excluded.expires_at END,
        notion_page_id = excluded.notion_page_id, notion_synced_at = excluded.changed_at
      WHERE notion_page_id IS NULL AND (enabled = 1 OR changed_at <= ?) RETURNING expires_at`)
      .bind(email, stamp, page.id, stamp, latest.properties["Grant term"]?.select?.name === "One year" ? stamp + FREE_YEAR_MS : null, Date.parse(page.created_time)).first();
    if (!grant) {
      await setAccessStatus(notion, page, "This grant was revoked in Cloudflare. Add a new row to grant it again.");
      continue;
    }
    known.set(email, { notion_page_id: page.id });
    await updatePage(notion, page.id, { Email: title(email), "Grant term": { select: { name: grant.expires_at === null ? "Perpetual" : "One year" } }, "Sync status": { rich_text: [richText(accessStatus(grant.expires_at, stamp))] } }, true);
  }

  for (const row of results) {
    if (!row.enabled || row.notion_page_id || known.get(row.email)?.notion_page_id) continue;
    const page = await notion("POST", "/pages", {
      parent: { type: "data_source_id", data_source_id: source },
      properties: { Email: title(row.email), "Grant term": { select: { name: row.expires_at === null ? "Perpetual" : "One year" } }, "Sync status": { rich_text: [richText(accessStatus(row.expires_at, now()))] } },
    });
    await notion("PATCH", `/pages/${page.id}`, { is_locked: true });
    await db.prepare(`UPDATE complimentary_access SET notion_page_id = ?, notion_synced_at = ?
      WHERE email = ? AND enabled = 1 AND changed_at = ? AND notion_page_id IS NULL`)
      .bind(page.id, row.changed_at, row.email, row.changed_at).run();
  }
}

async function syncUsers(db, notion, kv, source, stamp, legacyFreeEmails) {
  const cursorKey = `notion:users:${source}:cursor`;
  const current = await kv.get(cursorKey) ?? "";
  const { results } = await db.prepare(`WITH users AS (
    SELECT email FROM trials WHERE email > ?1
    UNION SELECT email FROM downloads WHERE email > ?1
    UNION SELECT email FROM app_installations WHERE email > ?1
    UNION SELECT email FROM subscriptions WHERE email > ?1
    UNION SELECT email FROM launch_checkouts WHERE state = 'paid' AND email > ?1
    ORDER BY email LIMIT ?2
  )
  SELECT users.email, sub.plan AS subscription_plan, sub.status AS subscription_status, sub.valid_until,
    ca.enabled AS free_grant, ca.expires_at AS free_expiry,
    (SELECT MAX(updates_until) FROM launch_checkouts WHERE email = users.email AND plan = 'lifetime' AND state = 'paid') AS updates_until,
    (SELECT plan FROM launch_checkouts WHERE email = users.email AND intro = 1 AND state = 'paid' LIMIT 1) AS discount,
    (SELECT started_at FROM trials WHERE trials.email = users.email) AS first_verified,
    (SELECT COUNT(*) FROM downloads WHERE downloads.email = users.email) AS downloads,
    (SELECT COUNT(*) FROM downloads WHERE downloads.email = users.email AND activated_at IS NOT NULL) AS activations,
    (SELECT MIN(activated_at) FROM downloads WHERE downloads.email = users.email) AS first_activated,
    (SELECT MAX(activated_at) FROM downloads WHERE downloads.email = users.email) AS last_activated,
    (SELECT COUNT(*) FROM app_installations WHERE app_installations.email = users.email) AS installs,
    (SELECT MAX(build) FROM app_installations WHERE app_installations.email = users.email) AS latest_build,
    MAX(COALESCE((SELECT MAX(recorded_at) FROM app_installations WHERE app_installations.email = users.email), 0),
      COALESCE((SELECT MAX(installed_at) FROM downloads WHERE downloads.email = users.email), 0)) AS last_installed
  FROM users LEFT JOIN subscriptions sub ON sub.email = users.email
  LEFT JOIN complimentary_access ca ON ca.email = users.email ORDER BY users.email`).bind(current, BATCH_SIZE).all();
  for (const row of results) {
    const plans = { monthly: "Monthly", yearly: "Annual", lifetime: "Lifetime" };
    const activeSub = ["active", "trialing"].includes(row.subscription_status) && Date.parse(row.valid_until) > stamp;
    const paid = [activeSub && plans[row.subscription_plan], row.updates_until && "Lifetime"].filter(Boolean).join(" + ");
    const free = row.free_grant == null ? legacyFreeEmails.has(row.email) :
      row.free_grant === 1 && (row.free_expiry === null || row.free_expiry > stamp);
    const trial = row.first_verified != null && stamp < row.first_verified + 30 * 86_400_000;
    const access = free ? (row.free_expiry === null ? "Complimentary · perpetual" : "Complimentary · invitation") :
      paid || (trial ? "Trial" : "Inactive");
    await upsertPage(notion, source, "Email", row.email, null, {
      Access: { rich_text: [richText(access)] },
      "Paid plan": { rich_text: paid ? [richText(paid)] : [] },
      "Lifetime updates through": date(row.updates_until),
      "Launch discount": { rich_text: row.discount ? [richText(plans[row.discount])] : [] },
      Email: title(row.email), Downloads: { number: row.downloads }, "Version installs": { number: row.installs },
      "Latest build": { number: row.latest_build }, "Last installed": date(row.last_installed || null),
      "First verified": date(row.first_verified),
      Activations: { number: row.activations }, "First activated": date(row.first_activated), "Last activated": date(row.last_activated),
    });
  }
  const next = results.length === BATCH_SIZE ? results.at(-1).email : "";
  if (current !== next) await kv.put(cursorKey, next);
}

async function findDashboard(notion, id) {
  const blocks = {};
  async function visit(parent) {
    const response = await notion("GET", `/blocks/${parent}/children?page_size=100`);
    for (const block of response.results) {
      const content = plain(block[block.type]?.rich_text);
      const label = METRICS.find(metric => content.startsWith(`${metric} ·`) || content.startsWith(`${metric}:`));
      if (label && ["callout", "paragraph"].includes(block.type)) blocks[label] = { id: block.id, type: block.type };
      if (block.has_children && ["column_list", "column", "callout"].includes(block.type)) await visit(block.id);
    }
  }
  await visit(id);
  if (!METRICS.every(label => blocks[label])) throw new Error("The OfficeResume dashboard counters could not be found");
  return blocks;
}

async function updateDashboard(db, notion, kv, page, now) {
  const stamp = now();
  const snapshot = await db.prepare(`SELECT count(*) AS downloads, count(installed_at) AS installed, count(activated_at) AS activated,
    count(CASE WHEN source = 'website' THEN 1 END) AS website,
    count(CASE WHEN source = 'in_app' THEN 1 END) AS in_app,
    (SELECT count(*) FROM app_installations) AS builds,
    (SELECT count(*) FROM complimentary_access WHERE enabled = 1 AND (expires_at IS NULL OR expires_at > ?)) AS grants,
    (SELECT count(*) FROM launch_checkouts WHERE intro = 1 AND state = 'paid' AND plan = 'monthly') AS monthly,
    (SELECT count(*) FROM launch_checkouts WHERE intro = 1 AND state = 'paid' AND plan = 'yearly') AS yearly,
    (SELECT count(*) FROM launch_checkouts WHERE intro = 1 AND state = 'paid' AND plan = 'lifetime') AS lifetime
    FROM downloads`).bind(stamp).first();
  const cacheKey = `notion:dashboard:${page}`;
  const cache = await kv.get(cacheKey, "json");
  if (JSON.stringify(snapshot) === JSON.stringify(cache?.snapshot) && stamp - cache.updated < 15 * 60 * 1000) return;
  const blocks = METRICS.every(label => cache?.blocks?.[label]) ? cache.blocks : await findDashboard(notion, page);
  const values = {
    Downloads: `${snapshot.downloads} total · ${snapshot.website} website · ${snapshot.in_app} in-app`,
    "Version installs": `${snapshot.builds} builds · ${snapshot.installed} downloads installed · ${snapshot.activated} activated`,
    "Free users": `${snapshot.grants} active`,
    "Launch discounts": `Monthly ${snapshot.monthly}/100 · Annual ${snapshot.yearly}/100 · Lifetime ${snapshot.lifetime}/100`,
  };
  for (const [label, value] of Object.entries(values)) {
    const { id, type } = blocks[label];
    await notion("PATCH", `/blocks/${id}`, { [type]: { rich_text: [richText(label, { bold: true }), richText(` · ${value}`)] } });
  }
  const { id, type } = blocks["Last synced"];
  const utc = new Date(stamp).toISOString().slice(0, 16).replace("T", " ");
  await notion("PATCH", `/blocks/${id}`, { [type]: { rich_text: [richText(`Last synced: ${utc} UTC`, { italic: true })] } });
  await kv.put(cacheKey, JSON.stringify({ blocks, snapshot, updated: stamp }));
}

export async function syncNotion(env, { fetchImpl = fetch.bind(globalThis), now = Date.now } = {}) {
  const { NOTION_SYNC_TOKEN, NOTION_HOME_PAGE, NOTION_DOWNLOADS, NOTION_INSTALLS, NOTION_FREE_USERS, NOTION_USERS, NOTION_INCIDENTS,
    ENTITLEMENTS_DB: db, ENTITLEMENTS_KV: kv } = env;
  if (!NOTION_SYNC_TOKEN || !NOTION_HOME_PAGE || !NOTION_DOWNLOADS || !NOTION_INSTALLS || !NOTION_FREE_USERS || !db || !kv) return;
  const notion = notionClient(NOTION_SYNC_TOKEN, fetchImpl);
  await syncAccess(db, notion, NOTION_FREE_USERS, now);
  await syncDownloads(db, notion, NOTION_DOWNLOADS);
  await syncInstalls(db, notion, NOTION_INSTALLS);
  if (NOTION_USERS) {
    const legacyFreeEmails = new Set((env.FREE_PASS_EMAILS || "").split(",").map(email => email.trim().toLowerCase()).filter(Boolean));
    await syncUsers(db, notion, kv, NOTION_USERS, now(), legacyFreeEmails);
  }
  await updateDashboard(db, notion, kv, NOTION_HOME_PAGE, now);
  if (NOTION_INCIDENTS) await syncIncidents(db, notion, NOTION_INCIDENTS);
}
