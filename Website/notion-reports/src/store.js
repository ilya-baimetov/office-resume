import { plain, richText, title } from "./notion-api.js";
import { propertyValue, reportTables } from "./notion-view.js";

const ID = "ID";
const SYNC = "Sync";
const ERROR = "Sync error";
const ACTION = "Pending action";
const active = "Perpetual · active until revoked";
const roster = "roster";
const emailPattern = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const text = value => ({ rich_text: value ? [richText(String(value).slice(0, 1900))] : [] });
const selected = value => ({ select: value ? { name: value } : null });
const content = (page, field) => plain(page?.properties?.[field]?.rich_text);
const pageTitle = (page, field) => plain(page.properties?.[field]?.title);
const accountVisible = row => row && (row.email_verified_at !== null || row.complimentary_version > 0);
const normalizeID = id => String(id ?? "").replaceAll("-", "").toLowerCase();

function metadata(page) {
  try {
    const data = JSON.parse(content(page, SYNC));
    return typeof data?.id === "string" ? data : {};
  } catch { return {}; }
}

async function pages(notion, path, filter) {
  const rows = [];
  let cursor;
  do {
    const next = await notion("POST", path, { ...(filter && { filter }), page_size: 100, ...(cursor && { start_cursor: cursor }) });
    rows.push(...next.results);
    if (next.has_more && (!next.next_cursor || next.next_cursor === cursor)) throw new Error("Incomplete Notion listing");
    cursor = next.has_more ? next.next_cursor : null;
  } while (cursor);
  return rows;
}

export function createNotionStore({ notion, api, env, fingerprint, mode, targetPage, now = Date.now }) {
  const reports = new Map(reportTables.map(([table, setting, primary, format]) => [table, {
    source: env[setting], primary, format,
  }]));
  reports.set(roster, { source: env.REPORTING_FREE_USERS, primary: "Email" });
  const cutoff = Date.parse(env.REPORTING_FREE_USERS_ACCEPT_AFTER);
  const origin = env.REPORTING_ORIGIN;
  const pending = new Map();
  const liveCache = new Map();
  let trashCache;
  let state;
  const spec = table => reports.get(table);
  const scoped = (page, source) => normalizeID(page.parent?.data_source_id) === normalizeID(source);
  const key = page => metadata(page).id ?? content(page, ID);
  const hash = (props, name, type) => fingerprint(propertyValue(props[name], type));
  const pageHash = (page, name, type) => hash(page?.properties ?? {}, name, type);

  async function current(table, id) {
    try { return await api.get(table, id); }
    catch (error) {
      if (error.status === 404) return null;
      throw error;
    }
  }

  const query = (table, filter) => pages(notion, `/data_sources/${spec(table).source}/query`, filter);
  function live(table) {
    if (!liveCache.has(table)) liveCache.set(table, query(table).then(rows => rows.filter(page => !page.in_trash && !page.archived)));
    return liveCache.get(table);
  }
  async function trash(table) {
    trashCache ??= pages(notion, "/search", { property: "object", value: "page", in_trash: true });
    return (await trashCache).filter(page => page.in_trash && scoped(page, spec(table).source));
  }

  async function find(table, id, titleValue) {
    const filters = [{ property: ID, rich_text: { equals: id } }];
    if (titleValue) filters.push({ property: spec(table).primary, title: { equals: titleValue } });
    const candidates = await query(table, { or: filters });
    const matched = candidates.filter(page => key(page) ? key(page) === id : titleValue && pageTitle(page, spec(table).primary) === titleValue);
    if (matched.length > 1) throw new Error(`Duplicate Notion record in ${table}`);
    if (matched.length) return matched[0];
    return (await trash(table)).find(page => key(page) ? key(page) === id :
      titleValue && pageTitle(page, spec(table).primary) === titleValue);
  }

  async function trashPage(table, page) {
    if (page.in_trash) return;
    if (page.is_locked) await notion("PATCH", `/pages/${page.id}`, { is_locked: false });
    await notion("PATCH", `/pages/${page.id}`, { in_trash: true });
    liveCache.delete(table);
    trashCache = null;
  }

  async function patch(page, props, unlock = false) {
    if (!Object.keys(props).length && !unlock) return page;
    return notion("PATCH", `/pages/${page.id}`, { properties: props, ...(unlock && { is_locked: false }) });
  }

  async function write(table, row, page, options = {}) {
    const definition = spec(table);
    const id = row.id;
    const when = now();
    const grant = table === roster;
    const previous = metadata(page);
    const props = grant ? {
      Email: title(row.email), "Grant term": selected("Perpetual"), "Sync status": text(row.complimentary_enabled ? active : "Revoked"),
    } : definition.format(row, { origin, generatedAt: when });
    const fields = Object.fromEntries(Object.entries(props).map(([name, value]) => [name, Object.keys(value)[0]]));
    const fingerprints = Object.fromEntries(Object.entries(fields).map(([name, type]) => [name, [type, hash(props, name, type)]]));
    const due = !grant && table === "accounts" && !row.complimentary_enabled
      ? (row.subscription_ends_at > when ? row.subscription_ends_at : row.trial_ends_at > when ? row.trial_ends_at : null) : null;
    const next = { v: 2, id, h: fingerprints, seq: (previous.seq ?? 0) + Number(Boolean(options.clear)), due,
      ...(grant && { version: row.complimentary_version, granted: Boolean(row.complimentary_enabled) }),
      ...(table === "incidents" && { seen: { resolved_at: row.resolved_at } }),
      ...(table === "accounts" && { seen: { email: row.email } }) };
    props[ID] = text(id);
    props[SYNC] = text(JSON.stringify(next));
    if (options.note !== undefined) props[ERROR] = text(options.note);
    if (options.clear) props[ACTION] = selected(null);
    if (page?.in_trash) {
      await notion("PATCH", `/pages/${page.id}`, { in_trash: false });
      page = { ...page, in_trash: false };
      trashCache = null;
    }
    if (!page) {
      const created = await notion("POST", "/pages", { parent: { type: "data_source_id", data_source_id: definition.source }, properties: props });
      liveCache.delete(table);
      return created;
    }
    const changes = Object.fromEntries(Object.entries(props).filter(([name, value]) => {
      const [type] = Object.keys(value);
      return pageHash(page, name, type) !== hash(props, name, type);
    }));
    return patch(page, changes, Boolean(page.is_locked));
  }

  function enqueue(page, table, type, args, expect, row) {
    const ref = page.id;
    const meta = metadata(page);
    const version = row?.complimentary_version ?? meta.seq ?? 0;
    const key = `notion:${page.id}:${version}:${type}:${fingerprint(args)}`;
    pending.set(ref, { page, table, row, type });
    return { ref, key, commands: [{ type, args, ...(expect && { expect }) }] };
  }

  const grantArgs = row => ({ email: row.email });
  const grantExpect = row => ({ complimentary_enabled: row.complimentary_enabled, complimentary_version: row.complimentary_version });

  async function readOnlyEdits(table) {
    const operations = [];
    for (const page of await live(table)) {
      if (mode === "button" && normalizeID(page.id) !== normalizeID(targetPage)) continue;
      const meta = metadata(page);
      const id = meta.id ?? content(page, ID);
      if (!id) continue;
      const action = page.properties?.[ACTION]?.select?.name;
      if (mode === "button" && action === "revoke_sessions") continue;
      const recalibrate = meta.v !== 2;
      const previousNote = content(page, ERROR);
      const changed = !recalibrate && (Object.entries(meta.h ?? {}).some(([name, [type, expected]]) =>
        pageHash(page, name, type) !== expected) || (meta.id && content(page, ID) !== meta.id));
      if (!action && (mode === "button" || !recalibrate && !changed && !(meta.due && now() >= meta.due))) continue;
      const row = await current(table, id);
      if (!row || table === "accounts" && !accountVisible(row)) {
        await trashPage(table, page);
      } else if (action === "resolve" && table === "incidents") {
        operations.push(enqueue(page, table, "incidents.resolve", { id }, meta.seen ?? { resolved_at: row.resolved_at }, row));
      } else if (action === "revoke_sessions" && table === "accounts") {
        operations.push(enqueue(page, table, "sessions.revoke_all", { account_id: id }, meta.seen ?? { email: row.email }, row));
      } else {
        let note;
        if (action) note = "This action is unavailable for this record.";
        else if (changed) note = "This field is managed by Office Resume.";
        else if (recalibrate && previousNote === "This field is managed by Office Resume.") note = "";
        await write(table, row, page, { note, clear: Boolean(action) });
      }
    }
    if (mode === "button") return operations;
    for (const page of await trash(table)) {
      const id = key(page);
      if (!id) continue;
      const row = await current(table, id);
      if (row && (table !== "accounts" || accountVisible(row))) {
        await write(table, row, page, { note: "This record still exists in Office Resume. The page was restored." });
      }
    }
    return operations;
  }

  async function rosterEdits() {
    const operations = [];
    const [currentPages, trashed] = await Promise.all([live(roster), trash(roster)]);
    const addresses = new Map();
    for (const page of currentPages) {
      const email = pageTitle(page, "Email").trim().toLowerCase();
      if (email) addresses.set(email, (addresses.get(email) ?? 0) + 1);
    }
    for (const page of currentPages) {
      if (mode === "button" && normalizeID(page.id) !== normalizeID(targetPage)) continue;
      const meta = metadata(page);
      const email = pageTitle(page, "Email").trim().toLowerCase();
      if (!email) continue;
      if (!emailPattern.test(email) || email.length > 254 || addresses.get(email) > 1) {
        await patch(page, { [ERROR]: text("Use one row per valid email address.") });
        continue;
      }
      const id = key(page);
      const row = id ? await current("accounts", id) : await api.accountByEmail(email);
      const restored = row && !row.complimentary_enabled && (meta.granted === false || state.revoked?.[page.id] === row.complimentary_version);
      const newRequest = !id && !content(page, "Sync status") && Date.parse(page.created_time) >= cutoff;
      const action = page.properties?.[ACTION]?.select?.name;
      if (action && action !== "grant") {
        await patch(page, { [ACTION]: selected(null), [ERROR]: text("Use Grant access or move the row to Trash to revoke.") });
      }
      if (restored || newRequest) {
        operations.push(enqueue(page, roster, "complimentary.grant", row ? grantArgs(row) : { email }, row ? grantExpect(row) : null, row));
      } else if (row?.complimentary_enabled) {
        const changed = meta.id && (row.email !== email || Object.entries(meta.h ?? {}).some(([name, [type, expected]]) =>
          pageHash(page, name, type) !== expected));
        await write(roster, row, page, { note: changed ? "This field is managed by Office Resume." : undefined, clear: Boolean(action) });
      } else if (row && id && !row.complimentary_enabled) {
        const updated = await write(roster, row, page);
        await trashPage(roster, updated);
      }
    }
    if (mode === "button") return operations;
    const retained = new Set(trashed.map(page => page.id));
    for (const id of Object.keys(state.revoked ?? {})) if (!retained.has(id)) delete state.revoked[id];
    for (const page of trashed) {
      const meta = metadata(page);
      const id = key(page);
      const row = id ? await current("accounts", id) : content(page, "Sync status") === active
        ? await api.accountByEmail(pageTitle(page, "Email").trim().toLowerCase()) : null;
      if (row?.complimentary_enabled && (meta.version === undefined || meta.version === row.complimentary_version)) {
        operations.push(enqueue(page, roster, "complimentary.revoke", grantArgs(row), grantExpect(row), row));
      } else if (row && !row.complimentary_enabled) {
        (state.revoked ??= {})[page.id] = row.complimentary_version;
      }
    }
    return operations;
  }

  async function mirrorRoster(row) {
    const page = await find(roster, row.id, row.email);
    if (row.complimentary_enabled) {
      if (page?.in_trash && metadata(page).version === row.complimentary_version) return;
      await write(roster, row, page);
    } else if (page && !page.in_trash) {
      await trashPage(roster, await write(roster, row, page));
    } else if (page) (state.revoked ??= {})[page.id] = row.complimentary_version;
  }

  return {
    async begin(saved) {
      state = saved;
      if (state.schema === 1) return;
      for (const [view, { source, primary }] of reports) {
        if (!source) throw new Error(`Notion data source missing for ${view}`);
        const schema = await notion("GET", `/data_sources/${source}`);
        if (schema.properties?.[primary]?.type !== "title") throw new Error(`Notion title property missing for ${view}`);
        const requested = { [ID]: "rich_text", [SYNC]: "rich_text", [ERROR]: "rich_text", [ACTION]: "select" };
        const properties = {};
        for (const [name, type] of Object.entries(requested)) {
          if (schema.properties[name] && schema.properties[name].type !== type) throw new Error(`Unexpected ${name} type for ${view}`);
          if (!schema.properties[name]) properties[name] = type === "select" ? { select: { options: [] } } : { rich_text: {} };
        }
        if (Object.keys(properties).length) await notion("PATCH", `/data_sources/${source}`, { properties });
      }
      state.schema = 1;
    },
    end: () => state,
    async pending() {
      if (mode === "doorbell") return [];
      const operations = [];
      for (const table of reports.keys()) {
        if (table === roster) operations.push(...await rosterEdits());
        else operations.push(...await readOnlyEdits(table));
      }
      return operations;
    },
    async acknowledge(ref, results) {
      const entry = pending.get(ref);
      if (!entry) return;
      const { table, page, type } = entry;
      const result = results[0];
      const row = result?.id && await current(table === roster ? "accounts" : table, result.id);
      if (!row) return;
      if (type === "complimentary.revoke" && page.in_trash) {
        (state.revoked ??= {})[page.id] = row.complimentary_version;
      } else {
        if (state.revoked) delete state.revoked[page.id];
        await write(table, row, page, { clear: true, note: "" });
      }
    },
    async reject(ref, problem) {
      const entry = pending.get(ref);
      if (!entry) return;
      const { page, table } = entry;
      const row = problem.current?.[0]?.record;
      const reason = problem.errors?.[0]?.message ?? problem.detail ?? problem.title;
      if (table === roster && page.in_trash && row && !row.complimentary_enabled) {
        (state.revoked ??= {})[page.id] = row.complimentary_version;
      } else if (row) await write(table, row, page, { clear: true, note: reason });
      else {
        if (page.in_trash) await notion("PATCH", `/pages/${page.id}`, { in_trash: false });
        await patch(page, { [ERROR]: text(reason), [ACTION]: selected(null) });
      }
    },
    async apply(changes) {
      for (const { table, id, record: row } of changes) {
        if (!spec(table) || table === roster) continue;
        if (table === "accounts" && row) await mirrorRoster(row);
        const visible = row && (table !== "accounts" || accountVisible(row));
        const { primary, format } = spec(table);
        const label = visible ? plain(format(row, { origin, generatedAt: now() })[primary]?.title) : null;
        const page = await find(table, String(id), label);
        if (visible) {
          const note = page?.in_trash ? "This record still exists in Office Resume. The page was restored." : undefined;
          await write(table, row, page, { note });
        } else {
          if (page) await trashPage(table, page);
          if (table === "accounts") {
            const free = await find(roster, String(id));
            if (free) await trashPage(roster, free);
          }
        }
      }
    },
    /** @param {{changes: {id: string | number}[], snapshot?: {table: string, start: boolean, end: boolean}}} page */
    async afterPage({ changes, snapshot }) {
      if (!snapshot || !spec(snapshot.table)) return;
      const { table } = snapshot;
      const frontiers = state.frontiers ??= {};
      const previous = snapshot.start ? "" : frontiers[table] ?? "";
      const through = String(changes.at(-1)?.id ?? previous);
      const ids = new Set(changes.map(change => String(change.id)));
      // When old events are purged, a new snapshot also checks local rows
      // whose deletes we missed. Only check gaps in this completed ID range.
      for (const view of table === "accounts" ? [table, roster] : [table]) {
        if (snapshot.end) liveCache.delete(view);
        for (const page of await live(view)) {
          const id = key(page);
          if (!id) {
            if (view !== roster && snapshot.end) await trashPage(view, page);
            continue;
          }
          if (ids.has(id) || id <= previous || !snapshot.end && id > through) continue;
          const row = await current(table, id);
          if (!row || (view === "accounts" && !accountVisible(row))) await trashPage(view, page);
        }
      }
      if (snapshot.end) delete frontiers[table];
      else frontiers[table] = through;
    },
  };
}
