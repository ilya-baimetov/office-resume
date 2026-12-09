import { logFailure } from "./operations.js";

// Only writes that can change a reporting view need to wake up its consumer.
const reportingWrite = /^\s*(?:INSERT(?:\s+OR\s+\w+)?\s+INTO|UPDATE(?:\s+OR\s+\w+)?|DELETE\s+FROM)\s+(accounts|checkouts|subscriptions|downloads|installations|incidents)\b/i;

// D1 exposes batch metadata only after the entire batch commits. Remember the
// affected tables on the prepared statements so failed batches emit nothing.
export function trackReportingWrites(db) {
  const tables = new Set();
  const statements = new WeakMap();

  function wrap(statement, table) {
    const wrapped = {
      bind: (...args) => wrap(statement.bind(...args), table),
      async run() {
        const result = await statement.run();
        if (table && result.meta?.changes > 0) tables.add(table);
        return result;
      },
      async all() {
        const result = await statement.all();
        if (table && result.meta?.changes > 0) tables.add(table);
        return result;
      },
      async first(...args) {
        const row = await statement.first(...args);
        // The reporting mutations that use first() all return a non-null key.
        if (table && row !== null) tables.add(table);
        return row;
      },
    };
    statements.set(wrapped, { statement, table });
    return wrapped;
  }

  return {
    tables,
    db: {
      prepare: sql => {
        const table = sql.match(reportingWrite)?.[1].toLowerCase();
        // Checkout inserts are private pricing handoffs. Their later state
        // changes are what the reporting views use.
        return wrap(db.prepare(sql), table === "checkouts" && /^\s*INSERT\b/i.test(sql) ? null : table);
      },
      async batch(prepared) {
        const native = prepared.map(statement => statements.get(statement));
        const results = await db.batch(native.map(({ statement }) => statement));
        for (const [index, result] of results.entries()) {
          const { table } = native[index];
          if (table && result.meta?.changes > 0) tables.add(table);
        }
        return results;
      },
    },
  };
}

export async function publishReportingChange(env, changes, fetchImpl = fetch.bind(globalThis)) {
  if (!env.REPORTING_WEBHOOK_URL || !changes.size) return;
  try {
    const url = new URL(env.REPORTING_WEBHOOK_URL);
    if (url.protocol !== "https:" || url.username || url.password || !env.REPORTING_WEBHOOK_TOKEN) {
      throw new Error("Invalid reporting webhook configuration");
    }
    const response = await fetchImpl(url, {
      method: "POST",
      redirect: "manual",
      headers: {
        Authorization: `Bearer ${env.REPORTING_WEBHOOK_TOKEN}`,
        "Content-Type": "application/json",
      },
      signal: AbortSignal.timeout(8000),
      body: JSON.stringify({
        type: "records.changed", version: 1, id: crypto.randomUUID(),
        occurredAt: new Date().toISOString(), tables: [...changes].sort(),
      }),
    });
    if (!response.ok) logFailure("reporting.webhook", { status: response.status });
  } catch (error) {
    logFailure("reporting.webhook", error);
  }
}
