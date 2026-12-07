export const downloadPath = "/downloads/Office-Resume.dmg";

export function isDownloadID(value) {
  return typeof value === "string" && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(value);
}

export async function serveDownload(request, env) {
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
      "INSERT INTO downloads (id, downloaded_at) VALUES (?, ?) ON CONFLICT(id) DO NOTHING",
    ).bind(id, Date.now()).run();
  } catch {
    console.warn("Could not record an Office Resume download.");
    return asset;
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
      WHERE id = ? AND (activated_at IS NULL OR email = ?)
      RETURNING id
    `).bind(now, now, email, id, email).first();
    return Boolean(download);
  } catch {
    console.warn("Could not link an Office Resume activation to its download.");
    return false;
  }
}
