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

export async function serveDownload(request, env, source) {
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
    await env.ENTITLEMENTS_DB.prepare(
      "INSERT INTO downloads (id, downloaded_at, source) VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING",
    ).bind(id, Date.now(), source).run();
  } catch {
    console.warn("Could not record an Office Resume download.");
  }

  const response = new Response(asset.body, asset);
  response.headers.set("Cache-Control", "private, no-store");
  return response;
}

export async function markDownloadInstalled(db, id) {
  await db.prepare(
    "UPDATE downloads SET installed_at = ? WHERE id = ? AND installed_at IS NULL",
  ).bind(Date.now(), id).run();
}

export async function markDownloadActivated(db, id, email) {
  const now = Date.now();
  try {
    const download = await db.prepare(`
      UPDATE downloads
      SET installed_at = COALESCE(installed_at, ?), activated_at = COALESCE(activated_at, ?), email = ?
      WHERE id = ? AND (email IS NULL OR email = ?)
      RETURNING id
    `).bind(now, now, email, id, email).first();
    return Boolean(download);
  } catch {
    console.warn("Could not link an Office Resume activation to its download.");
    return false;
  }
}

export async function recordInstallations(db, installationID, builds, downloadIDs, email, now) {
  const statements = builds.map(build => db.prepare(`
    INSERT INTO app_installations (installation_id, build, email, recorded_at)
    VALUES (?, ?, ?, ?) ON CONFLICT (installation_id, build) DO NOTHING
  `).bind(installationID, build, email, now));
  for (const downloadID of downloadIDs) {
    statements.push(db.prepare(`
      UPDATE downloads SET installed_at = COALESCE(installed_at, ?), email = ?
      WHERE id = ? AND (email IS NULL OR email = ?)
    `).bind(now, email, downloadID, email));
  }
  await db.batch(statements);
}
