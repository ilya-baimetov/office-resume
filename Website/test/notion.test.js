import assert from "node:assert/strict";
import { database } from "../test-support/d1.js";
import { expireIncidentLogs, LOG_RETENTION_AFTER_RESOLUTION } from "../src/incidents.js";
import test from "node:test";
import { syncNotion, weeklyLaunchFunnel } from "../src/notion.js";

test("Notion sync claims one run and retries a throttled user without recording success", async t => {
  const { db, sql } = database(t);
  const env = { ENTITLEMENTS_DB: db, NOTION_SYNC_TOKEN: "test", NOTION_USERS: "users" };
  const start = Date.UTC(2026, 11, 8);
  let time = start;
  sql.prepare(`INSERT INTO accounts (id, email, created_at, email_verified_at, notion_user_page_id, notion_user_synced_at)
    VALUES ('a', 'throttled@example.test', ?, ?, 'known-page', ?)`).run(start, start, start - 1000);
  let sendResponse, entered;
  const firstResponse = new Promise(resolve => { sendResponse = resolve; });
  const firstEntered = new Promise(resolve => { entered = resolve; });
  let calls = 0;
  const fetchImpl = async () => {
    if (++calls === 1) {
      entered();
      return firstResponse;
    }
    return Response.json({ id: "known-page" });
  };
  const run = () => syncNotion(env, { fetchImpl, now: () => time });
  const first = run();
  await firstEntered;
  await run();
  assert.equal(calls, 1);
  sendResponse(new Response(null, { status: 429, headers: { "Retry-After": "180" } }));
  await first;
  const user = () => sql.prepare("SELECT notion_user_synced_at, notion_user_retry_at FROM accounts").get();
  assert.equal(user().notion_user_synced_at, start - 1000);
  assert.equal(user().notion_user_retry_at, start + 180_000);
  time += 120_000;
  await run();
  assert.equal(calls, 1);
  time += 60_000;
  await run();
  assert.equal(calls, 2);
  assert.equal(user().notion_user_synced_at, time);
  assert.equal(user().notion_user_retry_at, null);
  assert.equal(sql.prepare("SELECT count(*) AS n FROM limits").get().n, 0);
});

test("Notion mirrors D1 records and applies only deliberate Free Users row additions and removals", async t => {
  const { db, sql } = database(t);
  const env = {
    NOTION_SYNC_TOKEN: "fixture-token", NOTION_HOME_PAGE: "home", NOTION_FUNNEL_PAGE: "funnel", NOTION_DOWNLOADS: "downloads",
    NOTION_INSTALLS: "installs", NOTION_FREE_USERS: "free", NOTION_USERS: "users", NOTION_INCIDENTS: "incidents", ENTITLEMENTS_DB: db,
  };

  const labels = ["Downloads", "Version installs", "Free users", "Last synced", "Launch discounts"];
  const blocks = labels.map((label, index) => {
    const type = index === 3 ? "paragraph" : "callout";
    return { id: `metric-${index}`, type, [type]: { rich_text: [{ plain_text: `${label} · Waiting for Cloudflare` }] } };
  });
  blocks.push({
    id: "legacy-funnel", type: "toggle", toggle: { rich_text: [{ plain_text: "Weekly launch funnel" }] },
  }, {
    id: "funnel", type: "child_page", child_page: { title: "Weekly launch funnel" },
  });
  const pages = new Map();
  const blockChildren = new Map([["home", blocks]]);
  const addBlocks = (parent, children) => {
    const created = children.map(child => {
      const { children, ...properties } = child[child.type];
      const block = { id: `block-${++nextID}`, type: child.type, [child.type]: properties };
      if (children) addBlocks(block.id, children);
      return block;
    });
    if (!blockChildren.has(parent)) blockChildren.set(parent, []);
    blockChildren.get(parent).push(...created);
    return created;
  };
  let time = Date.UTC(2026, 11, 6, 20, 0, 13);
  env.NOTION_FREE_USERS_ACCEPT_AFTER = new Date(time + 1).toISOString();
  let nextID = 0;
  const newPage = (parent, properties) => {
    const id = `page-${++nextID}`;
    const page = { id, parent, properties, created_time: new Date(time).toISOString(), last_edited_time: new Date(time).toISOString() };
    pages.set(id, page);
    return page;
  };
  const fetchImpl = async (url, init) => {
    assert.equal(init.headers.Authorization, "Bearer fixture-token");
    assert.equal(init.redirect, "manual");
    const path = new URL(url).pathname.slice(3);
    const body = init.body && JSON.parse(init.body);
    if (path.startsWith("/blocks/")) {
      const [, , id, children] = path.split("/");
      if (children) {
        if (init.method === "PATCH") {
          assert.notEqual(id, "home");
          assert.notEqual(id, "legacy-funnel");
          return Response.json({ results: addBlocks(id, body.children) });
        }
        return Response.json({ results: blockChildren.get(id) ?? [] });
      }
      const block = [...blockChildren.values()].flat().find(row => row.id === id);
      Object.assign(block, body);
      return Response.json(block);
    }
    if (path.startsWith("/data_sources/")) {
      const source = path.split("/")[2];
      const filter = body.filter;
      const results = [...pages.values()].filter(page => page.parent.data_source_id === source && !page.in_trash && !page.hidden &&
        (!filter || page.properties[filter.property]?.title?.[0]?.text?.content === filter.title.equals));
      return Response.json({ results, has_more: false });
    }
    if (path === "/pages") return Response.json(newPage(body.parent, body.properties));
    const page = pages.get(path.split("/")[2]);
    if (!page || page.hidden) return Response.json({}, { status: 404 });
    if (init.method === "PATCH") {
      Object.assign(page.properties, body.properties);
      if (body.in_trash !== undefined) page.in_trash = body.in_trash;
      if (body.is_locked !== undefined) page.is_locked = body.is_locked;
    }
    return Response.json(page);
  };
  const sync = () => syncNotion(env, { fetchImpl, now: () => time });
  const funnelTable = () => {
    const table = blockChildren.get("funnel").find(block => block.type === "table");
    return blockChildren.get(table.id).map(row => row.table_row.cells.map(runs => runs[0].text.content));
  };

  const user = sql.prepare(`INSERT INTO accounts (email,created_at,email_verified_at,trial_started_at,trial_ends_at,
    complimentary_enabled,complimentary_version) VALUES ('user@example.test',?,?,?,?,1,1) RETURNING id`)
    .get(time, time, time, time + 15 * 86_400_000);
  sql.prepare(`INSERT INTO accounts (email,created_at,email_verified_at,trial_started_at,trial_ends_at)
    VALUES ('verified-only@example.test',?,?,?,?)`).run(time, time, time, time + 15 * 86_400_000);
  sql.prepare("INSERT INTO downloads (id, downloaded_at, installed_at, activated_at, account_id) VALUES (?, ?, ?, ?, ?)")
    .run("web-download", time, time, time, user.id);
  sql.prepare("INSERT INTO installations (installation_id, build, account_id, recorded_at) VALUES (?, ?, ?, ?)")
    .run("installation", 34, user.id, time);
  const incidentID = crypto.randomUUID();
  sql.prepare("INSERT INTO incidents (id, received_at, account_id, app_version, build, log_json) VALUES (?, ?, ?, ?, ?, ?)")
    .run(incidentID, time, user.id, "0.5.0", 42, '{"test":"D1-private-log"}');
  const updatesUntil = time + 365 * 86_400_000;
  sql.prepare(`INSERT INTO checkouts (account_id,created_at,plan,intro_applied,state,stripe_price_id,stripe_coupon_id,
    currency,subtotal_cents,total_cents,handoff_expires_at,reservation_expires_at,stripe_session_id,stripe_payment_intent_id,
    paid_at,updates_until) VALUES (?,?,'lifetime',1,'paid','fixture','coupon','usd',2999,1999,?,?,'cs_fixture','pi_fixture',?,?)`)
    .run(user.id, time, time, time, time, updatesUntil);
  await sync();
  const mirror = [...pages.values()].find(page => page.parent.data_source_id === "free");
  assert.equal(mirror.properties["Sync status"].rich_text[0].text.content, "Perpetual · active until revoked");
  assert.notEqual(mirror.is_locked, true);
  mirror.is_locked = true; // A mirror created by the previous Worker must become removable.
  blocks.at(-1).child_page.title = "Funnels";
  await sync();
  assert.equal(mirror.is_locked, false);
  assert.match(blocks[0].callout.rich_text[1].text.content, /1 total · 1 website/);
  assert.match(blocks[2].callout.rich_text[1].text.content, /1 active/);
  assert.equal(blockChildren.has("legacy-funnel"), false);
  assert.deepEqual(funnelTable()[1], ["2026-11-30", "1", "1", "1", "1", "0"]);
  const download = [...pages.values()].find(page => page.parent.data_source_id === "downloads");
  const install = [...pages.values()].find(page => page.parent.data_source_id === "installs");
  assert.equal(install.properties.Build.number, 34);
  assert.equal(install.is_locked, true);
  const incident = [...pages.values()].find(page => page.parent.data_source_id === "incidents");
  assert.equal(incident.is_locked, true);
  const detailURL = `https://officeresume.com/admin/incidents/${incidentID}`;
  assert.deepEqual(incident.properties.Log.rich_text[0].text, { content: "incident", link: { url: detailURL } });
  assert.deepEqual(incident.properties["Direct download"].rich_text[0].text, { content: "log", link: { url: `${detailURL}/log.txt` } });
  assert.equal(incident.properties.Status.select.name, "Open");
  assert.ok(!JSON.stringify(incident).includes("D1-private-log"));
  const summary = [...pages.values()].find(page => page.parent.data_source_id === "users" &&
    page.properties.Email.title[0].text.content === "user@example.test");
  assert.equal(summary.properties["Latest build"].number, 34);
  assert.equal(summary.properties["Version installs"].number, 1);
  assert.equal(summary.properties.Activations.number, 1);
  assert.equal(summary.properties.Downloads.number, 1);
  assert.equal(summary.is_locked, true);
  assert.equal(summary.properties.Access.rich_text[0].text.content, "Complimentary · perpetual");
  assert.equal(summary.properties["Paid plan"].rich_text[0].text.content, "Lifetime");
  assert.equal(summary.properties["Launch discount"].rich_text[0].text.content, "Lifetime");
  assert.equal(summary.properties["Lifetime updates through"].date.start, new Date(updatesUntil).toISOString());
  assert.match(blocks[4].callout.rich_text[1].text.content, /Monthly 0\/100 · Annual 0\/100 · Lifetime 1\/100/);
  const verifiedOnly = [...pages.values()].find(page => page.parent.data_source_id === "users" && page.id !== summary.id);
  assert.equal(verifiedOnly.properties.Downloads.number, 0);
  assert.equal(verifiedOnly.properties.Access.rich_text[0].text.content, "Trial");
  assert.equal(verifiedOnly.properties["First verified"].date.start, new Date(time).toISOString());
  assert.equal(verifiedOnly.properties["Latest build"].number, null);

  time += 120_000;
  sql.prepare("UPDATE downloads SET activated_at = ? WHERE id = ?").run(time, "web-download");
  sql.prepare("UPDATE incidents SET resolved_at = ?, log_expires_at = ?, notion_dirty = 1 WHERE id = ?")
    .run(time, time + LOG_RETENTION_AFTER_RESOLUTION, incidentID);
  time += LOG_RETENTION_AFTER_RESOLUTION;
  await expireIncidentLogs(db, time);
  await sync();
  assert.deepEqual(funnelTable()[1], ["2026-12-07", "0", "0", "0", "0", "0"]);
  assert.deepEqual(funnelTable()[2], ["2026-11-30", "1", "1", "1", "1", "0"]);
  assert.equal(download.properties.Activated.date.start, new Date(time - LOG_RETENTION_AFTER_RESOLUTION).toISOString());
  assert.equal(pages.size, 6);
  assert.equal(incident.properties.Status.select.name, "Resolved");
  assert.equal(incident.properties.Log.rich_text[0].text.link.url, detailURL);
  assert.deepEqual(incident.properties["Direct download"].rich_text, []);

  const rowFor = email => newPage({ data_source_id: "free" }, { Email: { title: [{ text: { content: email } }] } });
  const lookup = email => sql.prepare("SELECT complimentary_enabled, complimentary_version, notion_grant_page_id FROM accounts WHERE email = ?").get(email);
  const stale = rowFor("stale@example.test");
  stale.created_time = new Date(Date.parse(env.NOTION_FREE_USERS_ACCEPT_AFTER) - 1).toISOString();
  const invite = rowFor("  New@Example.Test  ");
  const duplicate = rowFor("new@example.test");
  mirror.hidden = true; // A 404 does not prove a row was intentionally removed.
  await sync();
  assert.equal(lookup("user@example.test").complimentary_enabled, 1);
  assert.equal(lookup("new@example.test"), undefined);
  assert.equal(lookup("stale@example.test"), undefined);
  mirror.hidden = false;
  duplicate.in_trash = true;
  time += 120_000;
  await sync();
  assert.equal(lookup("new@example.test").complimentary_enabled, 1);
  assert.equal(lookup("new@example.test").notion_grant_page_id, invite.id);
  assert.equal(invite.is_locked, false);
  invite.properties.Email.title[0].text.content = "different@example.test";
  invite.properties["Sync status"].rich_text[0].text.content = "Edited in Notion";
  await sync();
  assert.equal(invite.properties.Email.title[0].text.content, "new@example.test");
  assert.equal(invite.properties["Sync status"].rich_text[0].text.content, "Perpetual · active until revoked");
  assert.equal(lookup("different@example.test"), undefined);
  invite.in_trash = true;
  await sync();
  assert.equal(lookup("new@example.test").complimentary_enabled, 0);
  assert.equal(lookup("new@example.test").complimentary_version, 2);
  await sync();
  assert.equal(lookup("new@example.test").complimentary_version, 2);

  sql.prepare("UPDATE accounts SET complimentary_enabled = 0, complimentary_version = 2 WHERE id = ?").run(user.id);
  time += 10 * 60_000;
  await sync();
  assert.equal(mirror.in_trash, true);
  assert.equal(summary.properties.Access.rich_text[0].text.content, "Lifetime");
  assert.match(blocks[2].callout.rich_text[1].text.content, /0 active/);
});

test("the weekly funnel attributes trial and payment once to the original website download", async t => {
  const { db, sql } = database(t);
  const day = 86_400_000;
  const week = Date.UTC(2026, 11, 7);
  const previous = week - 7 * day;
  const trial = week + day;
  const now = trial + day;
  const account = sql.prepare(`INSERT INTO accounts (email, created_at, email_verified_at, trial_started_at, trial_ends_at)
    VALUES (?, ?, ?, ?, ?) RETURNING id`);
  const { id: customer } = account.get("trial@example.test", trial, trial, trial, trial + 15 * day);
  const { id: existing } = account.get("older@example.test", previous, previous, previous, previous + 15 * day);
  const download = sql.prepare(`INSERT INTO downloads (id, source, downloaded_at, installed_at, activated_at, account_id)
    VALUES (?, ?, ?, ?, ?, ?)`);
  download.run("original", "website", week - 1, trial, trial, customer);
  download.run("second", "website", week, trial, trial, customer);
  download.run("updater", "in_app", week, trial, trial, customer);
  download.run("uninstalled", "website", week, null, null, null);
  download.run("late", "website", week, now + day, null, null);
  download.run("existing-account", "website", week, trial, trial, existing);
  const checkout = sql.prepare(`INSERT INTO checkouts (account_id, created_at, state, plan, stripe_price_id, currency,
    subtotal_cents, total_cents, handoff_expires_at, reservation_expires_at, stripe_session_id, paid_at)
    VALUES (?, ?, 'paid', 'yearly', 'fixture', 'usd', 1999, 1999, ?, ?, ?, ?)`);
  for (const session of ["cs_first", "cs_repeated"]) checkout.run(customer, trial, trial, trial, session, now);
  const rows = await weeklyLaunchFunnel(db, now);
  assert.equal(rows.length, 8);
  assert.deepEqual({ ...rows[0] }, { week, website: 4, installed: 2, trials: 0, paid: 0, updater: 1 });
  assert.deepEqual({ ...rows[1] }, { week: previous, website: 1, installed: 1, trials: 1, paid: 1, updater: 0 });
  assert.equal(rows[7].week, week - 49 * day);
});
