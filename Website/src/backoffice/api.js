import { matchAdminTool, serveAdminTool } from "./admin-tools.js";
import { executeCommands } from "./commands.js";
import { changes } from "./feed.js";
import { openapi } from "./openapi.js";
import { invalid, Problem } from "./problems.js";
import { list, record, recordQuery, tables } from "./records.js";
import { readAdminSession } from "../admin-session.js";
import { readSummary } from "../metrics.js";
import { panelOrigin } from "../panel.js";
import { logFailure } from "../operations.js";

export const BACKOFFICE_PREFIX = "/admin/v1";
const headers = { "Cache-Control": "no-store" };
const json = body => Response.json(body, { headers });

async function readJson(request, limit = 80_000) {
  const reader = request.body?.getReader();
  if (!reader) throw invalid("body", "A JSON object is required.");
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let size = 0;
  let body = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > limit) {
        await reader.cancel();
        throw new Problem(413, "body-too-large", "Request body is too large");
      }
      body += decoder.decode(value, { stream: true });
    }
    const parsed = JSON.parse(body + decoder.decode());
    if (parsed === null || Array.isArray(parsed) || typeof parsed !== "object") throw invalid("body", "A JSON object is required.");
    return parsed;
  } catch (error) {
    if (error instanceof Problem) throw error;
    throw invalid("body", "Invalid JSON.");
  } finally {
    reader.releaseLock();
  }
}

export async function serveBackoffice(request, env, clock = Date.now) {
  const db = env.ENTITLEMENTS_DB;
  const url = new URL(request.url);
  const method = request.method;
  try {
    const raw = url.pathname.slice(BACKOFFICE_PREFIX.length).replace(/^\//, "");
    let parts;
    try { parts = raw.split("/").map(decodeURIComponent); }
    catch { throw invalid("path", "Invalid URL encoding."); }
    const [path, id] = parts;
    const collection = parts.length === 1;
    const tool = matchAdminTool(parts);
    const known = tool || (collection && ["openapi.json", "summary", "session", "changes", "commands"].includes(path)) ||
      (tables.includes(path) && parts.length <= 2 && (collection || id));
    const origin = panelOrigin(env);
    if (!known || !origin || url.origin !== origin) throw new Problem(404, "not-found", "Endpoint not found");
    if (!db) throw new Problem(503, "unavailable", "Back office unavailable");
    const now = clock();
    const admin = await readAdminSession(request, db, now);
    if (!admin) throw new Problem(401, "authentication", "Admin sign-in required");
    if (method === "GET" && collection) {
      if (path === "openapi.json") return json(openapi());
      if (path === "summary") return json(await readSummary(db, now));
      if (path === "session") return json({ email: admin.email });
    }
    if (!["GET", "HEAD"].includes(method) && request.headers.get("Origin") !== url.origin) {
      throw new Problem(403, "origin", "Open the back office to perform this action");
    }
    if (tool) {
      if (method !== tool.method) throw new Problem(405, "method", "Method not allowed");
      return await serveAdminTool(parts, { db, env, clock, admin, now, readBody: () => readJson(request, 4096) });
    }
    if (path === "commands" && method === "POST") {
      const key = request.headers.get("Idempotency-Key");
      if (!key || !/^[!-~]{1,200}$/.test(key)) throw new Problem(400, "idempotency-key", "A valid Idempotency-Key is required");
      const body = await readJson(request);
      if (Object.keys(body).some(field => field !== "commands")) throw invalid("body", "Provide an atomic commands list.");
      return json(await executeCommands({ db, actor: "admin", now, adminId: admin.id, sessionHash: admin.tokenHash }, body.commands, key));
    }
    const params = url.searchParams;
    if (method === "GET" && (path === "changes" || tables.includes(path))) {
      const limit = Number(params.get("limit") ?? 100);
      if (!Number.isSafeInteger(limit) || limit < 1 || limit > 90) {
        if (params.has("limit")) throw invalid("limit", "Choose a page size from 1 to 90.");
      }
      const size = params.has("limit") ? limit : 50;
      if (path === "changes") {
        const specified = params.get("tables")?.split(",");
        if (specified?.some(name => !tables.includes(name))) throw invalid("tables", "Unknown reporting table.");
        const since = params.get("since") ?? "";
        if (since.length > 2048) throw invalid("since", "Invalid cursor.");
        return json(await changes(db, { since, selection: tables.filter(name => !specified || specified.includes(name)), limit: size, now }));
      }
      if (collection) {
        const email = path === "accounts" ? params.get("email") : null;
        if (email !== null) {
          if (email.length > 254) throw invalid("email", "Invalid email.");
          const { results } = await recordQuery(db, path, now, "WHERE r.email = ?", [email.trim().toLowerCase()]).all();
          return json({ records: results, next: null });
        }
        return json(await list(db, path, params.get("after") ?? "", size, now));
      }
      if (id.length > 180) throw invalid("id", "Invalid record ID.");
      const row = await record(db, path, id, now);
      if (!row) throw new Problem(404, "not-found", "Record not found");
      return json(row);
    }
    throw new Problem(405, "method", "Method not allowed");
  } catch (error) {
    if (error instanceof Problem) return error.response();
    logFailure("backoffice.request", error);
    return new Problem(503, "unavailable", "Back office unavailable").response();
  }
}
