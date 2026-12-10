import { randomToken } from "../accounts.js";
import { digest } from "../request-limits.js";
import { invalid } from "./problems.js";

export async function createToken(db, name, scopes, now = Date.now()) {
  if (typeof name !== "string" || !/^[a-zA-Z0-9][a-zA-Z0-9_. -]{0,79}$/.test(name)) {
    throw invalid("name", "Use a name of up to 80 letters, numbers, spaces, periods, underscores or hyphens.");
  }
  if (!Array.isArray(scopes) || !scopes.length || scopes.some(scope => !["read", "write"].includes(scope))) {
    throw invalid("scopes", "Choose read, write, or both.");
  }
  const id = crypto.randomUUID();
  const secret = "or_" + randomToken();
  await db.prepare(`INSERT INTO tokens (id, name, token_hash, scope_read, scope_write, created_at)
    VALUES (?, ?, ?, ?, ?, ?)`).bind(id, name, await digest(secret), +scopes.includes("read"), +scopes.includes("write"), now).run();
  return { id, secret };
}

export async function readCredential(request, env) {
  const value = request.headers.get("Authorization")?.match(/^Bearer ([^\s]{1,256})$/i)?.[1];
  if (!value) return null;
  if (/^or_[a-f0-9]{64}$/.test(value)) {
    const row = await env.ENTITLEMENTS_DB.prepare(`SELECT id, scope_read, scope_write
      FROM tokens WHERE token_hash = ? AND revoked_at IS NULL`).bind(await digest(value)).first();
    if (row) return row;
  }
  if (!env.REPORTING_READ_TOKEN) return null;
  const [given, expected] = await Promise.all([digest(value), digest(env.REPORTING_READ_TOKEN)]);
  let mismatch = 0;
  for (let i = 0; i < expected.length; i++) mismatch |= given.charCodeAt(i) ^ expected.charCodeAt(i);
  return mismatch ? null : { id: null, scope_read: 1, scope_write: 0 };
}
