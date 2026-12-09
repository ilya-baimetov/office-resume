import { timingSafeEqual } from "node:crypto";
import { Worker } from "@notionhq/workers";
import * as Builder from "@notionhq/workers/builder";
import * as Schema from "@notionhq/workers/schema";
import { refresh } from "./refresh.js";

const worker = new Worker();
export default worker;

const dependencies: Record<string, string[]> = {
  accounts: ["users", "downloads", "installs", "incidents", "metrics", "funnel"],
  downloads: ["downloads", "users", "metrics", "funnel"],
  installations: ["installs", "users", "metrics", "funnel"],
  incidents: ["incidents"],
  checkouts: ["users", "metrics", "funnel"],
  subscriptions: ["users", "metrics", "funnel"],
};

function viewsForEvents(events: { body: Record<string, unknown> }[]): string[] | undefined {
  const tables = events.flatMap(({ body }) => Array.isArray(body.tables) && body.tables.length ? body.tables : [null]);
  if (!Array.isArray(tables) || !tables.length ||
      tables.some(table => typeof table !== "string" || !Object.prototype.hasOwnProperty.call(dependencies, table))) return undefined;
  return [...new Set<string>(tables.flatMap(table => dependencies[table]))];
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
  execute: async events => { await refresh(process.env, viewsForEvents(events)); },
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
    const refreshed = await refresh(process.env);
    return {
      changes: refreshed ? [{
        type: "upsert" as const, key: "Office Resume",
        properties: { Source: Builder.title("Office Resume"), "Last completed": Builder.dateTime(new Date().toISOString()) },
      }] : [],
      hasMore: false,
    };
  },
});
