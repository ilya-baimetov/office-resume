import { publishReportingChange } from "../reporting-events.js";
import { claimLimit } from "../request-limits.js";
import { logFailure } from "../operations.js";
import { invalid, Problem } from "./problems.js";
import { list, recordQuery, tables } from "./records.js";

const retention = 30 * 86400_000;

export async function lastEvent(db) {
  const row = await db.prepare(`SELECT MAX((SELECT floor FROM outbox_state WHERE id = 1),
    COALESCE((SELECT MAX(id) FROM events), 0)) AS id`).first();
  return row.id;
}

export async function purgeEvents(db, now) {
  const cutoff = now - retention;
  await db.batch([
    db.prepare(`UPDATE outbox_state SET floor = MAX(floor, COALESCE((SELECT MAX(id) FROM events
      WHERE at < ?1 AND id < COALESCE((SELECT MIN(id) FROM events WHERE at >= ?1), 9223372036854775807)), 0))
      WHERE id = 1`).bind(cutoff),
    db.prepare("DELETE FROM events WHERE id <= (SELECT floor FROM outbox_state WHERE id = 1)"),
  ]);
}

const cursor = value => encodeURIComponent(JSON.stringify(value));
function decodeCursor(value, scope) {
  try {
    const decoded = JSON.parse(decodeURIComponent(value));
    if (decoded.scope !== scope || !Number.isSafeInteger(decoded.at) || decoded.at < 0 ||
        !["snapshot", "events"].includes(decoded.phase) ||
        (decoded.phase === "snapshot" && (!Number.isInteger(decoded.index) || decoded.index < 0 ||
         typeof decoded.after !== "string" || decoded.after.length > 180))) throw new Error();
    return decoded;
  } catch {
    throw invalid("since", "Use a change cursor returned for the same table filter.");
  }
}

export async function changes(db, { since, selection = tables, limit, now }) {
  const scope = selection.join(",");
  const current = since ? decodeCursor(since, scope) : { scope, phase: "snapshot", at: await lastEvent(db), index: 0, after: "" };
  const expired = () => new Problem(410, "cursor-expired", "Change cursor expired", { detail: "Restart with an empty cursor." });
  const { floor } = await db.prepare("SELECT floor FROM outbox_state WHERE id = 1").first();
  if (current.at < floor) throw expired();

  if (current.phase === "snapshot") {
    const table = selection[current.index];
    if (!table) throw invalid("since", "Invalid snapshot cursor.");
    const { records, next } = await list(db, table, current.after, limit, now);
    const following = next !== null ? { ...current, after: next }
      : current.index + 1 < selection.length ? { ...current, index: current.index + 1, after: "" }
      : { scope, phase: "events", at: current.at };
    return { changes: records.map(record => ({ table, id: record.id, op: "upsert", record })),
      next: cursor(following), more: true, snapshot: { table, start: current.after === "", end: next === null } };
  }

  // Read the purge floor and page of events in the same consistent batch.
  const [state, events] = await db.batch([
    db.prepare("SELECT floor FROM outbox_state WHERE id = 1"),
    db.prepare("SELECT id, tbl, row_id FROM events WHERE id > ? ORDER BY id LIMIT ?").bind(current.at, limit + 1),
  ]);
  if (current.at < state.results[0].floor) throw expired();
  const rows = events.results.slice(0, limit);
  const latest = new Map();
  for (const event of rows) if (selection.includes(event.tbl)) latest.set(JSON.stringify([event.tbl, event.row_id]), event);
  const byTable = Map.groupBy(latest.values(), event => event.tbl);
  const projections = [...byTable].map(([table, items]) => recordQuery(db, table, now,
    `WHERE r.id IN (${items.map(() => "?").join(",")})`, items.map(event => event.row_id)));
  const found = projections.length ? await db.batch(projections) : [];
  const batch = [];
  for (const [[table, items], result] of [...byTable].map((entry, index) => [entry, found[index]])) {
    const records = new Map(result.results.map(row => [row.id, row]));
    for (const { row_id: id } of items) {
      const record = records.get(id) ?? null;
      batch.push({ table, id, op: record ? "upsert" : "delete", record });
    }
  }
  return { changes: batch, next: cursor({ ...current, at: rows.at(-1)?.id ?? current.at }), more: events.results.length > limit };
}

export async function ring(env, before, { fetchImpl = fetch.bind(globalThis), now = Date.now() } = {}) {
  if (before === null || !env.BACKOFFICE_WEBHOOK_URL) return;
  try {
    const db = env.ENTITLEMENTS_DB;
    const { results } = await db.prepare("SELECT DISTINCT tbl FROM events WHERE id > ?").bind(before).all();
    const changed = new Set(results.map(row => row.tbl));
    if (changed.size === 1 && changed.has("downloads") &&
        !await claimLimit(db, "job:download-reporting-push", now, 1, 60_000)) return;
    await publishReportingChange(env, changed, fetchImpl);
  } catch (error) {
    logFailure("reporting.outbox", error);
  }
}
