import { claimLimit, digest } from "./request-limits.js";

export const downloadPath = "/downloads/Office-Resume.dmg";
const updateArchive = /^\/updates\/OfficeResume-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.zip$/;

export function downloadSource(path) {
  if (path === downloadPath) return "website";
  if (updateArchive.test(path)) return "in_app";
  return null;
}

export function isDownloadID(value) {
  return typeof value === "string" && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(value);
}

export async function serveDownload(request, env, source, db = env.ENTITLEMENTS_DB) {
  const url = new URL(request.url);
  const trackable = request.method === "GET" && !request.headers.has("Range");
  const id = url.searchParams.get("download_id");
  if (trackable && !isDownloadID(id)) {
    url.searchParams.set("download_id", crypto.randomUUID());
    return new Response(null, { status: 302, headers: {
      Location: url.href,
      "Cache-Control": "private, no-store",
    } });
  }

  // All download IDs reference the same cached static asset.
  url.search = "";
  const asset = await env.ASSETS.fetch(new Request(url, request));
  if (!trackable || asset.status !== 200) return asset;

  try {
    const ip = request.headers.get("CF-Connecting-IP") ?? "local";
    const now = Date.now();
    if (await claimLimit(db, await digest("download-ip:" + ip), now, 30, 15 * 60_000)) {
      await db.prepare(
        "INSERT INTO downloads (id, downloaded_at, source) VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING",
      ).bind(id, now, source).run();
    }
  } catch {
    console.warn("Could not record an Office Resume download.");
  }

  const response = new Response(asset.body, asset);
  response.headers.set("Cache-Control", "private, no-store");
  return response;
}

export async function markDownloadInstalled(db, id) {
  await db.prepare(
    "UPDATE downloads SET installed_at = MAX(downloaded_at, ?) WHERE id = ? AND installed_at IS NULL",
  ).bind(Date.now(), id).run();
}

export async function markDownloadActivated(db, id, accountID) {
  const now = Date.now();
  try {
    const download = await db.prepare(`
      UPDATE downloads
      SET installed_at = COALESCE(installed_at, MAX(downloaded_at, ?1)),
          activated_at = COALESCE(activated_at, MAX(COALESCE(installed_at, downloaded_at), ?1)), account_id = ?2
      WHERE id = ?3 AND (account_id IS NULL OR account_id = ?2)
      RETURNING id
    `).bind(now, accountID, id).first();
    return Boolean(download);
  } catch {
    console.warn("Could not link an Office Resume activation to its download.");
    return false;
  }
}

export async function recordInstallations(db, installationID, builds, downloadIDs, accountID, now) {
  const statements = builds.map(build => db.prepare(`
    INSERT INTO installations (installation_id, build, account_id, recorded_at)
    VALUES (?, ?, ?, ?) ON CONFLICT (installation_id, build) DO NOTHING
  `).bind(installationID, build, accountID, now));
  for (const downloadID of downloadIDs) {
    statements.push(db.prepare(`
      UPDATE downloads SET installed_at = COALESCE(installed_at, MAX(downloaded_at, ?1)), account_id = ?2
      WHERE id = ?3 AND (account_id IS NULL OR account_id = ?2)
    `).bind(now, accountID, downloadID));
  }
  await db.batch(statements);
}
