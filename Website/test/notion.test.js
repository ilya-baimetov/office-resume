import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { syncNotion } from "../src/notion.js";

test("Notion mirrors Cloudflare reporting and grants or revokes access as rows are added or trashed", async t => {
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  const directory = new URL("../migrations/", import.meta.url);
  for (const name of readdirSync(directory).sort()) sql.exec(readFileSync(new URL(name, directory), "utf8"));
  sql.exec("CREATE TABLE trials (email TEXT PRIMARY KEY, started_at INTEGER NOT NULL)");
  sql.exec("CREATE TABLE subscriptions (email TEXT PRIMARY KEY, plan TEXT, status TEXT, valid_until TEXT)");
  const prepare = (query, args = []) => ({
    bind: (...values) => prepare(query, values),
    first: async () => sql.prepare(query).get(...args) ?? null,
    all: async () => ({ results: sql.prepare(query).all(...args) }),
    run: async () => sql.prepare(query).run(...args),
  });
  const kv = new Map();
  const env = {
    FREE_PASS_EMAILS: "verified-only@example.test", NOTION_SYNC_TOKEN: "fixture-token", NOTION_HOME_PAGE: "home", NOTION_DOWNLOADS: "downloads",
    NOTION_INSTALLS: "installs", NOTION_FREE_USERS: "free", NOTION_USERS: "users", NOTION_INCIDENTS: "incidents", ENTITLEMENTS_DB: { prepare },
    ENTITLEMENTS_KV: {
      get: async (key, type) => kv.has(key) ? (type === "json" ? JSON.parse(kv.get(key)) : kv.get(key)) : null,
      put: async (key, value) => kv.set(key, value),
    },
  };

  const labels = ["Downloads", "Version installs", "Free users", "Last synced", "Launch discounts"];
  const blocks = labels.map((label, index) => {
    const type = index === 3 ? "paragraph" : "callout";
    return { id: `metric-${index}`, type, [type]: { rich_text: [{ plain_text: `${label} · Waiting for Cloudflare` }] } };
  });
  const pages = new Map();
  let time = Date.UTC(2026, 11, 6, 20, 0, 13);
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
    if (path === "/blocks/home/children") return Response.json({ results: blocks });
    if (path.startsWith("/blocks/")) {
      const block = blocks.find(row => path === `/blocks/${row.id}`);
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

  sql.prepare("INSERT INTO downloads (id, downloaded_at, installed_at, activated_at, email) VALUES (?, ?, ?, ?, ?)")
    .run("web-download", time, time, time, "user@example.test");
  sql.prepare("INSERT INTO trials VALUES (?, ?)").run("verified-only@example.test", time);
  sql.prepare("INSERT INTO app_installations (installation_id, build, email, recorded_at) VALUES (?, ?, ?, ?)")
    .run("installation", 34, "user@example.test", time);
  const incidentID = crypto.randomUUID();
  sql.prepare("INSERT INTO incidents (id, received_at, account_email, app_version, build, log_json) VALUES (?, ?, ?, ?, ?, ?)")
    .run(incidentID, time, "user@example.test", "0.5.0", 42, '{"test":"D1-private-log"}');
  const updatesUntil = new Date(time + 365 * 86_400_000).toISOString();
  sql.prepare("INSERT INTO launch_checkouts(entry_token,email,plan,intro,state,price_id,amount_due,expires_at,paid_at,updates_until) VALUES (?,?,'lifetime',1,'paid','fixture',1999,?,?,?)")
    .run("purchased", "user@example.test", time, time, updatesUntil);
  const request = newPage({ data_source_id: "free" }, {
    Email: { title: [{ text: { content: " USER@example.test " } }] }, "Grant term": { select: { name: "One year" } },
  });
  await sync();
  const grant = sql.prepare("SELECT enabled, expires_at FROM complimentary_access WHERE email = ?").get("user@example.test");
  assert.equal(grant.enabled, 1);
  assert.equal(grant.expires_at, time + 365 * 86_400_000);
  assert.equal(request.properties["Sync status"].rich_text[0].text.content, "Free until 2027-12-06 UTC");
  assert.equal(request.is_locked, true);
  assert.match(blocks[0].callout.rich_text[1].text.content, /1 total · 1 website/);
  assert.match(blocks[2].callout.rich_text[1].text.content, /1 active/);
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
  assert.equal(summary.properties.Access.rich_text[0].text.content, "Complimentary · invitation");
  assert.equal(summary.properties["Paid plan"].rich_text[0].text.content, "Lifetime");
  assert.equal(summary.properties["Launch discount"].rich_text[0].text.content, "Lifetime");
  assert.equal(summary.properties["Lifetime updates through"].date.start, updatesUntil);
  assert.match(blocks[4].callout.rich_text[1].text.content, /Monthly 0\/100 · Annual 0\/100 · Lifetime 1\/100/);
  const verifiedOnly = [...pages.values()].find(page => page.parent.data_source_id === "users" && page.id !== summary.id);
  assert.equal(verifiedOnly.properties.Downloads.number, 0);
  assert.equal(verifiedOnly.properties.Access.rich_text[0].text.content, "Complimentary · perpetual");
  assert.equal(verifiedOnly.properties["First verified"].date.start, new Date(time).toISOString());
  assert.equal(verifiedOnly.properties["Latest build"].number, null);

  time += 120_000;
  sql.prepare("UPDATE downloads SET installed_at = ? WHERE id = ?").run(time, "web-download");
  sql.prepare("UPDATE incidents SET resolved_at = ?, log_json = NULL, notion_dirty = 1 WHERE id = ?").run(time, incidentID);
  request.properties.Email.title[0].text.content = "renamed@example.test";
  await sync();
  assert.equal(download.properties.Installed.date.start, new Date(time).toISOString());
  assert.equal(pages.size, 6);
  assert.equal(incident.properties.Status.select.name, "Resolved");
  assert.equal(incident.properties.Log.rich_text[0].text.link.url, detailURL);
  assert.deepEqual(incident.properties["Direct download"].rich_text, []);
  assert.equal(request.properties.Email.title[0].text.content, "user@example.test");
  assert.equal(sql.prepare("SELECT enabled FROM complimentary_access WHERE email = ?").get("renamed@example.test"), undefined);

  request.hidden = true;
  await sync();
  assert.equal(sql.prepare("SELECT enabled FROM complimentary_access WHERE email = ?").get("user@example.test").enabled, 1);
  request.hidden = false;
  time = grant.expires_at;
  await sync();
  assert.equal(request.properties["Sync status"].rich_text[0].text.content, "Expired 2027-12-06 UTC");
  assert.match(blocks[2].callout.rich_text[1].text.content, /0 active/);
  request.in_trash = true;
  await sync();
  assert.equal(sql.prepare("SELECT enabled FROM complimentary_access WHERE email = ?").get("user@example.test").enabled, 0);
  assert.match(blocks[2].callout.rich_text[1].text.content, /0 active/);

  assert.equal(summary.properties.Access.rich_text[0].text.content, "Lifetime");
  time += 120_000;
  const renewed = newPage({ data_source_id: "free" }, { Email: request.properties.Email });
  await sync();
  assert.equal(sql.prepare("SELECT enabled FROM complimentary_access WHERE email = ?").get("user@example.test").enabled, 1);
  assert.equal(sql.prepare("SELECT expires_at FROM complimentary_access WHERE email = ?").get("user@example.test").expires_at, null);
  sql.prepare("UPDATE complimentary_access SET enabled = 0, changed_at = ? WHERE email = ?").run(time, "user@example.test");
  await sync();
  assert.equal(renewed.in_trash, true);

  sql.prepare("INSERT INTO complimentary_access (email, enabled, changed_at) VALUES (?, 1, ?)").run("legacy@example.test", time);
  await sync();
  const legacy = [...pages.values()].find(page => page.properties.Email?.title[0].text.content === "legacy@example.test");
  assert.equal(legacy.properties["Sync status"].rich_text[0].text.content, "Perpetual · active until revoked");
  assert.equal(sql.prepare("SELECT expires_at FROM complimentary_access WHERE email = ?").get("legacy@example.test").expires_at, null);
});
