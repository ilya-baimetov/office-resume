import assert from "node:assert/strict";
import test from "node:test";
import { createNotionStore } from "../notion-reports/src/store.js";
import { plain, title, richText } from "../notion-reports/src/notion-api.js";
import { publishComputedViews } from "../notion-reports/src/notion-view.js";
import { serveBackoffice } from "../src/backoffice/api.js";
import { createToken } from "../src/backoffice/tokens.js";
import { database } from "../test-support/d1.js";

const env = {
  REPORTING_ORIGIN: "https://officeresume.test", REPORTING_USERS: "users", REPORTING_DOWNLOADS: "downloads",
  REPORTING_INSTALLS: "installs", REPORTING_INCIDENTS: "incidents", REPORTING_FREE_USERS: "free",
  REPORTING_FREE_USERS_ACCEPT_AFTER: "2026-01-01T00:00:00.000Z",
};
const primary = { free: "Email", users: "Email", downloads: "Download ID", installs: "Install ID", incidents: "Incident ID" };
const property = (page, name) => plain(page.properties[name]?.rich_text);

async function setup(t) {
  const { db, sql } = database(t);
  const { secret } = await createToken(db, "notion fixture", ["read", "write"]);
  const records = [];
  const state = {};
  const call = async (path, method = "GET", body, key) => {
    const result = await serveBackoffice(new Request(env.REPORTING_ORIGIN + "/backoffice/v1/" + path,
      { method, headers: { Authorization: "Bearer " + secret, ...(key && { "Idempotency-Key": key }) },
        ...(body && { body: JSON.stringify(body) }) }), { ENTITLEMENTS_DB: db });
    if (!result.ok) throw Object.assign(new Error("Back office rejected the request"), { status: result.status, data: await result.json() });
    return result.json();
  };
  const api = {
    get: (table, id) => call(table + "/" + encodeURIComponent(id)),
    accountByEmail: async email => (await call("accounts?email=" + encodeURIComponent(email))).records[0] ?? null,
  };
  function add(source, properties) {
    const page = { id: crypto.randomUUID(), parent: { data_source_id: source }, created_time: new Date().toISOString(),
      properties, in_trash: false, is_locked: false };
    records.push(page);
    return page;
  }
  const schema = Object.fromEntries(Object.entries(primary).map(([k, v]) => [k, { [v]: { type: "title" } }]));
  async function notion(method, path, body) {
    const [, type, id] = path.split("/");
    if (type === "search") return { results: records.filter(page => page.in_trash) };
    if (type === "data_sources") {
      if (method === "GET") return { properties: schema[id] };
      if (method === "PATCH") {
        Object.assign(schema[id], Object.fromEntries(Object.entries(body.properties).map(([k, v]) => [k, { type: Object.keys(v)[0] }])));
        return {};
      }
      return { results: records.filter(page => page.parent.data_source_id === id && !page.in_trash &&
        (!body?.filter || body.filter.or.some(filter =>
          filter.title ? plain(page.properties[filter.property]?.title) === filter.title.equals :
            property(page, filter.property) === filter.rich_text.equals))) };
    }
    if (method === "POST") return add(body.parent.data_source_id, body.properties);
    const page = records.find(row => row.id === id);
    assert.ok(page);
    if ("in_trash" in body) page.in_trash = body.in_trash;
    if ("is_locked" in body) page.is_locked = body.is_locked;
    if (body.properties) {
      assert.equal(page.in_trash, false);
      Object.assign(page.properties, body.properties);
    }
    return page;
  }
  const makeStore = async (mode = "schedule", targetPage) => {
    const fingerprint = value => JSON.stringify(value ?? null);
    const adapter = createNotionStore({ notion, api, env, mode, targetPage, fingerprint });
    await adapter.begin(state);
    return adapter;
  };
  async function push(adapter = null) {
    adapter ??= await makeStore();
    const operations = await adapter.pending();
    for (const operation of operations) {
      try {
        const result = await call("commands", "POST", { commands: operation.commands }, operation.key);
        await adapter.acknowledge(operation.ref, result.results);
      } catch (error) {
        if (!error.data) throw error;
        await adapter.reject(operation.ref, error.data);
      }
    }
    return operations;
  }
  return { sql, records, add, makeStore, push, call, api };
}

test("Free Users grants, trash, and restore use explicit reversible commands and retain a text ID", async t => {
  const { sql, add, push } = await setup(t);
  const older = add("free", { Email: title("older@example.test") });
  older.created_time = "2025-01-01T00:00:00.000Z";
  const page = add("free", { Email: title("guest@example.test") });
  const actions = await push();
  assert.deepEqual(actions.map(action => action.commands[0].type), ["complimentary.grant"]);
  const id = property(page, "ID");
  assert.ok(id);
  assert.equal(property(page, "Sync status"), "Perpetual · active until revoked");
  const grant = () => sql.prepare("SELECT complimentary_enabled, complimentary_version FROM accounts WHERE id = ?").get(id);
  assert.equal(grant().complimentary_enabled, 1);
  page.in_trash = true;
  assert.deepEqual((await push()).map(action => action.commands[0].type), ["complimentary.revoke"]);
  assert.equal(grant().complimentary_enabled, 0);
  assert.equal(page.in_trash, true);
  page.in_trash = false;
  assert.deepEqual((await push()).map(action => action.commands[0].type), ["complimentary.grant"]);
  assert.equal(grant().complimentary_version, 3);
  assert.equal(property(page, "ID"), id);
});

test("a read-only report edit and a trashed existing incident are repaired in place", async t => {
  const { sql, records, makeStore, api } = await setup(t);
  sql.prepare("INSERT INTO incidents (id, received_at, app_version) VALUES ('inc-1', 10, '1.0')").run();
  const row = await api.get("incidents", "inc-1");
  const doorbell = await makeStore("doorbell");
  assert.deepEqual(await doorbell.pending(), []);
  await doorbell.apply([{ table: "incidents", id: row.id, op: "upsert", record: row }]);
  const page = records[0];
  const firstPage = page.id;
  assert.equal(property(page, "ID"), "inc-1");
  page.properties.Received.date.start = new Date(0).toISOString();
  await (await makeStore()).pending();
  assert.equal(property(page, "Sync error"), "");
  page.in_trash = true;
  await (await makeStore()).pending();
  assert.equal(page.in_trash, false);
  assert.match(property(page, "Sync error"), /restored/);
  assert.equal(records.length, 1);
  assert.equal(page.id, firstPage);
  page.properties["App version"] = { rich_text: [richText("edited")] };
  await (await makeStore()).pending();
  assert.equal(property(page, "App version"), "1.0");
  assert.match(property(page, "Sync error"), /managed/);
  sql.prepare("DELETE FROM incidents WHERE id = 'inc-1'").run();
  await (await makeStore("doorbell")).apply([{ table: "incidents", id: "inc-1", op: "delete", record: null }]);
  await (await makeStore()).pending();
  assert.equal(page.in_trash, true);
});

test("computed Notion mirror rejects an incomplete snapshot", async () => {
  await assert.rejects(publishComputedViews(() => assert.fail(), {}, { version: 1 }), /Incomplete/);
});
