import { digest } from "./request-limits.js";

export const SESSION_COOKIE = "__Host-office-resume-admin";
export const ADMIN_SESSION_SQL = `SELECT a.id, a.email FROM sessions s JOIN accounts a ON a.id = s.account_id
  WHERE s.kind = 'admin' AND a.is_admin = 1 AND s.token_hash = ? AND s.expires_at > ?`;

export function requestCookie(request, name) {
  return (request.headers.get("Cookie") ?? "").split(";").map(part => part.trim())
    .find(part => part.startsWith(name + "="))?.slice(name.length + 1) ?? "";
}

export async function readAdminSession(request, db, now, hash = digest) {
  const token = requestCookie(request, SESSION_COOKIE);
  if (!db || !/^[a-f0-9]{64}$/.test(token)) return null;
  const tokenHash = await hash(token);
  const row = await db.prepare(ADMIN_SESSION_SQL).bind(tokenHash, now).first();
  return row ? { ...row, tokenHash } : null;
}
