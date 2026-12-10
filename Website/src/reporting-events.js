import { logFailure } from "./operations.js";

export async function publishReportingChange(env, changes, fetchImpl = fetch.bind(globalThis)) {
  if (!env.BACKOFFICE_WEBHOOK_URL || !changes.size) return;
  try {
    const url = new URL(env.BACKOFFICE_WEBHOOK_URL);
    if (url.protocol !== "https:" || url.username || url.password || !env.BACKOFFICE_WEBHOOK_TOKEN) {
      throw new Error("Invalid reporting webhook configuration");
    }
    const response = await fetchImpl(url, {
      method: "POST",
      redirect: "manual",
      headers: {
        Authorization: `Bearer ${env.BACKOFFICE_WEBHOOK_TOKEN}`,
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
