import { richText, title, date, plain, NotionError } from "./notion-api.js";

const linkedText = (content, url) => ({ rich_text: [{ type: "text", text: { content, link: { url } } }] });
const METRICS = ["Downloads", "Version installs", "Free users", "Launch discounts", "Last synced"];
const FUNNEL_COLUMNS = ["Week of (UTC)", "Website downloads", "Linked installs", "Verified trials", "Paid accounts", "Updater downloads"];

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
        if (label && ["callout", "paragraph"].includes(block.type)) blocks[label] = { id: block.id, type: block.type, content };
        if (block.has_children && ["column_list", "column", "callout"].includes(block.type)) await visit(block.id);
      }
      cursor = response.has_more ? response.next_cursor : null;
    } while (cursor);
  }
  await visit(id);
  if (!METRICS.every(label => blocks[label])) throw new Error("The OfficeResume dashboard counters could not be found");
  return blocks;
}

function funnelRow(values) {
  return { type: "table_row", table_row: { cells: values.map(value => [richText(String(value))]) } };
}

async function updateFunnel(notion, funnel, rows) {
  const children = [funnelRow(FUNNEL_COLUMNS), ...rows.map(row => funnelRow([
    new Date(row.week).toISOString().slice(0, 10), row.website, row.installed, row.trials, row.paid, row.updater,
  ]))];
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

async function updateDashboard(notion, page, { metrics: snapshot, generatedAt: now }) {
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
  const cadence = 5 * 60_000;
  const utc = new Date(Math.floor(now / cadence) * cadence).toISOString().slice(0, 16).replace("T", " ");
  const stamp = `Last synced: ${utc} UTC`;
  if (stamp !== content) {
    await notion("PATCH", `/blocks/${id}`, { [type]: { rich_text: [richText(stamp, { italic: true })] } });
  }
}


const textProperty = value => ({ rich_text: value ? [richText(value)] : [] });
const number = value => ({ number: value ?? null });
const email = value => ({ email: value ?? null });
const select = name => ({ select: { name } });
const plans = { monthly: "Monthly", yearly: "Annual", lifetime: "Lifetime" };

function userProperties(row, report) {
  const paid = [plans[row.subscription_plan], row.updates_until && "Lifetime"].filter(Boolean).join(" + ");
  const access = row.complimentary_enabled ? "Complimentary · perpetual"
    : paid || (row.trial_ends_at > report.generatedAt ? "Trial" : "Inactive");
  return {
    Email: title(row.email), Access: textProperty(access), "Paid plan": textProperty(paid),
    "Lifetime updates through": date(row.updates_until), "Launch discount": textProperty(plans[row.discount]),
    Downloads: number(row.downloads), "Version installs": number(row.installs), "Latest build": number(row.latest_build),
    "Last installed": date(row.last_installed || null), "First verified": date(row.email_verified_at),
    Activations: number(row.activations), "First activated": date(row.first_activated), "Last activated": date(row.last_activated),
  };
}

function incidentProperties(row, report) {
  const detail = `${report.origin}/admin/incidents/${row.id}`;
  return {
    "Incident ID": title(row.id), Received: date(row.received_at), Status: select(row.resolved_at === null ? "Open" : "Resolved"),
    "App version": textProperty(row.app_version), Build: number(row.build), "Verified email": email(row.email),
    Log: linkedText("incident", detail), "Direct download": row.has_log ? linkedText("log", `${detail}/log.txt`) : textProperty(null),
  };
}

export const reportTables = [
  ["accounts", "REPORTING_USERS", "Email", userProperties],
  ["downloads", "REPORTING_DOWNLOADS", "Download ID", row => ({
    "Download ID": title(row.id), Source: select(row.source === "in_app" ? "In-app update" : "Website"),
    Downloaded: date(row.downloaded_at), Installed: date(row.installed_at), Activated: date(row.activated_at),
    "Verified email": email(row.email),
  })],
  ["installations", "REPORTING_INSTALLS", "Install ID", row => ({
    "Install ID": title(`${row.installation_id}/${row.build}`), "Installation ID": textProperty(row.installation_id),
    Build: number(row.build), "Verified email": email(row.email), Recorded: date(row.recorded_at),
  })],
  ["incidents", "REPORTING_INCIDENTS", "Incident ID", incidentProperties],
];

export function propertyValue(property, type) {
  const value = property?.[type];
  if (type === "title" || type === "rich_text") {
    return JSON.stringify([plain(value), (value ?? []).map(run => run.text?.link?.url ?? run.href).filter(Boolean)]);
  }
  // Notion round-trips database dates at minute precision.
  if (type === "date") return value?.start ? Math.floor(Date.parse(value.start) / 60_000) : null;
  if (type === "select") return value?.name ?? null;
  return value ?? null;
}

export async function publishComputedViews(notion, env, report) {
  if (report?.version !== 1 || !report.metrics || !Array.isArray(report.funnel)) {
    throw new Error("Incomplete computed reporting snapshot");
  }
  const failures = [];
  for (const [name, key, publish] of [
    ["dashboard", "REPORTING_HOME_PAGE", updateDashboard],
    ["funnel", "REPORTING_FUNNEL_PAGE", (client, page) => updateFunnel(client, page, report.funnel)],
  ]) {
    if (!env[key]) continue;
    try { await publish(notion, env[key], report); }
    catch (error) {
      if (error instanceof NotionError && error.retryAt !== null) throw error;
      failures.push(name);
    }
  }
  if (failures.length) throw new Error(`Reporting views failed: ${failures.join(", ")}`);
}
