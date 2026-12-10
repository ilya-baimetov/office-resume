import { executeCommands } from "./commands.js";
import { changes } from "./feed.js";
import { openapi } from "./openapi.js";
import { invalid, Problem } from "./problems.js";
import { list, record, recordQuery, tables } from "./records.js";
import { readCredential } from "./tokens.js";
import { logFailure } from "../operations.js";

export const BACKOFFICE_PREFIX = "/backoffice/v1";
const leaseMillis = 120_000;
const headers = { "Cache-Control": "no-store" };
const json = body => Response.json(body, { headers });
const busy = () => new Problem(409, "lease", "Sync lease is held by another run or has expired");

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

async function lease(request, db, auth, now) {
  if (!auth.id) throw new Problem(403, "scope", "A named read token is required for a sync lease");
  if (request.method === "POST") {
    const id = crypto.randomUUID();
    const expiry = now + leaseMillis;
    const row = await db.prepare(`INSERT INTO consumers (token_id, lease, lease_expires_at) VALUES (?, ?, ?)
      ON CONFLICT(token_id) DO UPDATE SET lease = excluded.lease, lease_expires_at = excluded.lease_expires_at
      WHERE consumers.lease IS NULL OR consumers.lease_expires_at <= ? RETURNING state`)
      .bind(auth.id, id, expiry, now).first();
    if (!row) throw busy();
    return json({ lease: id, expires: new Date(expiry).toISOString(), state: JSON.parse(row.state) });
  }
  const body = await readJson(request);
  if (typeof body.lease !== "string" || body.lease.length > 64 || body.state === null ||
      typeof body.state !== "object" || Array.isArray(body.state)) throw invalid("body", "Provide the lease and a state object.");
  const state = JSON.stringify(body.state);
  if (new TextEncoder().encode(state).length > 64_000) throw invalid("state", "Sync state is too large.");
  const updated = await db.prepare(`UPDATE consumers SET lease = NULL, lease_expires_at = NULL, state = ?
    WHERE token_id = ? AND lease = ? AND lease_expires_at > ? RETURNING token_id`).bind(state, auth.id, body.lease, now).first();
  if (!updated) throw busy();
  return new Response(null, { status: 204, headers });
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
    if (collection && path === "openapi.json" && method === "GET") return json(openapi());
    const known = (collection && ["changes", "lease", "commands"].includes(path)) ||
      (tables.includes(path) && parts.length <= 2 && (collection || id));
    if (!known) throw new Problem(404, "not-found", "Endpoint not found");
    if (!db) throw new Problem(503, "unavailable", "Back office unavailable");
    const auth = await readCredential(request, env);
    if (!auth) throw new Problem(401, "authentication", "A valid bearer token is required");
    const now = clock();
    if (path === "commands" && method === "POST") {
      if (!auth.scope_write) throw new Problem(403, "scope", "Write permission required");
      const key = request.headers.get("Idempotency-Key");
      if (!key || !/^[!-~]{1,200}$/.test(key)) throw new Problem(400, "idempotency-key", "A valid Idempotency-Key is required");
      const body = await readJson(request);
      if (Object.keys(body).some(field => field !== "commands")) throw invalid("body", "Provide an atomic commands list.");
      return json(await executeCommands({ db, actor: "notion", now, tokenId: auth.id }, body.commands, key));
    }
    if (!auth.scope_read) throw new Problem(403, "scope", "Read permission required");
    if (path === "lease" && ["POST", "DELETE"].includes(method)) return await lease(request, db, auth, now);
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
