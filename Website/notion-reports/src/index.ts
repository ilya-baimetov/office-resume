import { Worker } from "@notionhq/workers";
import * as Builder from "@notionhq/workers/builder";
import * as Schema from "@notionhq/workers/schema";
import { crmClient, createSync, fingerprint, parseDoorbell, safeEqual, type FeedPage } from "./core/sync.js";
import { notionClient, RUN_MILLIS } from "./notion-api.js";
import { publishComputedViews } from "./notion-view.js";
import { createNotionStore } from "./store.js";

const worker = new Worker();
export default worker;
type Mode = "doorbell" | "schedule" | "button";

async function run(mode: Mode, targetPage?: string, computed = true) {
  const env = process.env;
  const { REPORTING_ORIGIN: origin, BACKOFFICE_TOKEN: token, REPORTING_NOTION_TOKEN: notionToken } = env;
  if (!origin || !token || !notionToken || !env.REPORTING_FREE_USERS ||
      !Number.isFinite(Date.parse(env.REPORTING_FREE_USERS_ACCEPT_AFTER ?? ""))) {
    throw new Error("Back-office reporting settings are incomplete");
  }
  const notion = notionClient(notionToken, fetch.bind(globalThis), Date.now, AbortSignal.timeout(RUN_MILLIS), RUN_MILLIS);
  const api = crmClient(origin, token, fetch.bind(globalThis), "/backoffice/v1/");
  const adapter = createNotionStore({ notion, api, env, mode, targetPage, fingerprint });
  const store = {
    ...adapter,
    async afterPage(page: FeedPage) {
      await adapter.afterPage(page);
      if (computed && !page.more) {
        const res = await fetch(new URL("/api/reporting/snapshot?views=metrics,funnel", origin), {
          headers: { Authorization: `Bearer ${token}` }, redirect: "error", signal: AbortSignal.timeout(15_000),
        });
        if (!res.ok) throw new Error(`Computed reporting failed with HTTP ${res.status}`);
        await publishComputedViews(notion, env, await res.json());
      }
    },
  };
  return createSync({ api, store, budgetMs: 65_000, pageSize: 25,
    log: event => console.info("reporting." + event),
  }).run();
}

worker.webhook("onRecordsChanged", {
  title: "Office Resume records changed",
  description: "Refresh the affected Office Resume reporting records.",
  verify: request => {
    const result = parseDoorbell(request, process.env.REPORTING_WEBHOOK_TOKEN);
    return { status: result.ok ? 202 : result.status };
  },
  execute: async events => {
    const computed = events.some(event => {
      const tables = event.body?.tables;
      return !Array.isArray(tables) || tables.some(table => table !== "incidents");
    });
    await run("doorbell", undefined, computed);
  },
});

function pageID(body: Record<string, unknown>) {
  const candidate = (body.data as { id?: unknown } | undefined)?.id ?? body.page_id;
  return typeof candidate === "string" && /^[0-9a-f-]{32,36}$/i.test(candidate) ? candidate : undefined;
}

worker.webhook("onPendingAction", {
  title: "Office Resume Notion action",
  description: "Run a pending action on the Notion page that triggered it.",
  verify: request => {
    const secret = process.env.REPORTING_BUTTON_TOKEN;
    if (!secret || request.method !== "POST" ||
        !safeEqual(request.headers["x-reporting-button-token"] ?? "", secret)) return { status: 401 };
    try { return { status: pageID(JSON.parse(request.rawBody)) ? 202 : 400 }; }
    catch { return { status: 400 }; }
  },
  execute: async events => {
    for (const event of events) {
      const id = pageID(event.body);
      if (id) await run("button", id);
    }
  },
});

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
    // The deployment registers capabilities before the scoped token is set.
    if (!process.env.BACKOFFICE_TOKEN) return { changes: [], hasMore: false };
    const result = await run("schedule");
    return {
      changes: result.skipped ? [] : [{
        type: "upsert" as const, key: "Office Resume",
        properties: { Source: Builder.title("Office Resume"), "Last completed": Builder.dateTime(new Date().toISOString()) },
      }],
      hasMore: false,
    };
  },
});
