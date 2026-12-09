import { NotionError } from "./notion-api.js";
import { publishNotionReport } from "./notion-view.js";

/** @param {Record<string, string | undefined>} env @param {string[]} [views] */
export async function refresh(env, views, fetchImpl = fetch.bind(globalThis)) {
  const origin = env.REPORTING_ORIGIN;
  const token = env.REPORTING_READ_TOKEN;
  if (!origin || !token || !env.REPORTING_NOTION_TOKEN) throw new Error("Reporting settings are incomplete");

  const endpoint = new URL("/api/reporting/snapshot", origin);
  if (endpoint.protocol !== "https:" || endpoint.username || endpoint.password) {
    throw new Error("Reporting requires an HTTPS origin");
  }
  if (views) endpoint.searchParams.set("views", views.join(","));
  const headers = { Authorization: `Bearer ${token}` };
  const snapshot = await fetchImpl(endpoint, {
    method: "POST", headers, redirect: "error", signal: AbortSignal.timeout(100_000),
  });
  if (snapshot.status === 409) return false;
  if (!snapshot.ok) throw new Error(`Reporting snapshot failed with HTTP ${snapshot.status}`);
  const lease = snapshot.headers.get("Reporting-Lease");
  if (!lease) throw new Error("Reporting snapshot did not acquire the mirror lease");

  let retryAt = null;
  try {
    await publishNotionReport(await snapshot.json(), env, { views, fetchImpl });
  } catch (error) {
    if (error instanceof NotionError) retryAt = error.retryAt;
    throw error;
  } finally {
    try {
      const released = await fetchImpl(endpoint, {
        method: "DELETE", headers: { ...headers, "Reporting-Lease": lease, ...(retryAt !== null && { "Reporting-Retry-At": String(retryAt) }) },
        redirect: "error", signal: AbortSignal.timeout(8000),
      });
      if (!released.ok) console.error("Reporting lease release failed", released.status);
    } catch {
      console.error("Reporting lease release failed");
    }
  }
  return true;
}
