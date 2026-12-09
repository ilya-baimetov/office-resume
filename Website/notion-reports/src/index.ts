import { timingSafeEqual } from "node:crypto";
import { Worker } from "@notionhq/workers";
import * as Builder from "@notionhq/workers/builder";
import * as Schema from "@notionhq/workers/schema";
import { publishNotionReport } from "./notion-view.js";

const worker = new Worker();
export default worker;

async function refresh(): Promise<boolean> {
  const origin = process.env.REPORTING_ORIGIN;
  const token = process.env.REPORTING_READ_TOKEN;
  if (!origin || !token || !process.env.REPORTING_NOTION_TOKEN) throw new Error("Reporting settings are incomplete");

  const endpoint = new URL("/api/reporting/snapshot", origin);
  if (endpoint.protocol !== "https:" || endpoint.username || endpoint.password) {
    throw new Error("Reporting requires an HTTPS origin");
  }
  const headers = { Authorization: `Bearer ${token}` };
  const snapshot = await fetch(endpoint, {
    method: "POST", headers, redirect: "error", signal: AbortSignal.timeout(100_000),
  });
  if (snapshot.status === 409) return false;
  if (!snapshot.ok) throw new Error(`Reporting snapshot failed with HTTP ${snapshot.status}`);
  const lease = snapshot.headers.get("Reporting-Lease");
  if (!lease) throw new Error("Reporting snapshot did not acquire the mirror lease");

  try {
    await publishNotionReport(await snapshot.json(), process.env as Record<string, string>);
  } finally {
    try {
      const released = await fetch(endpoint, {
        method: "DELETE", headers: { ...headers, "Reporting-Lease": lease },
        redirect: "error", signal: AbortSignal.timeout(8000),
      });
      if (!released.ok) console.error("Reporting lease release failed", released.status);
    } catch {
      console.error("Reporting lease release failed");
    }
  }
  return true;
}

worker.webhook("onRecordsChanged", {
  title: "Office Resume records changed",
  description: "Refresh the Office Resume reporting view from its source.",
  verify: request => {
    const token = process.env.REPORTING_WEBHOOK_TOKEN;
    if (!token || request.method !== "POST") return { status: 401 };
    const actual = Buffer.from(request.headers.authorization ?? "");
    const expected = Buffer.from(`Bearer ${token}`);
    if (actual.length !== expected.length || !timingSafeEqual(actual, expected)) return { status: 401 };
    try {
      const event = JSON.parse(request.rawBody);
      if (event?.type !== "records.changed" || event.version !== 1 || typeof event.id !== "string") {
        return { status: 400 };
      }
    } catch {
      return { status: 400 };
    }
    return { status: 202 };
  },
  execute: async () => { await refresh(); },
});

// Notion schedules sync capabilities. A separate status row lets both the
// schedule and the webhook safely update the same ordinary Records databases.
const health = worker.database("reportingStatus", {
  type: "managed",
  initialTitle: "Office Resume reporting sync",
  primaryKeyProperty: "Source",
  schema: { properties: { Source: Schema.title(), "Last completed": Schema.date() } },
});

worker.sync("pullOfficeResume", {
  database: health,
  schedule: "5m",
  mode: "incremental",
  execute: async () => {
    if (!process.env.REPORTING_READ_TOKEN || !process.env.REPORTING_NOTION_TOKEN) return { changes: [], hasMore: false };
    const refreshed = await refresh();
    return {
      changes: refreshed ? [{
        type: "upsert" as const, key: "Office Resume",
        properties: { Source: Builder.title("Office Resume"), "Last completed": Builder.dateTime(new Date().toISOString()) },
      }] : [],
      hasMore: false,
    };
  },
});
