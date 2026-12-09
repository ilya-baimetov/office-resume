const NOTION_ORIGIN = "https://api.notion.com/v1";
const NOTION_VERSION = "2025-09-03";
const RETRY_MILLIS = 10 * 60_000;
export const RUN_MILLIS = 90_000;

export class NotionError extends Error {
  constructor(status, retryAt) {
    super(`Notion request returned HTTP ${status}`);
    this.status = status;
    this.retryAt = retryAt;
  }
}

export function notionClient(token, fetchImpl, now, deadline, budget = 0) {
  const end = now() + budget;
  return async function request(method, path, body, retry = true) {
    const response = await fetchImpl(NOTION_ORIGIN + path, {
      method,
      redirect: "manual",
      headers: { Authorization: `Bearer ${token}`, "Notion-Version": NOTION_VERSION, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.any([deadline, AbortSignal.timeout(12_000)]),
    });
    if (!response.ok) {
      const retryAfter = response.headers.get("Retry-After");
      const seconds = retryAfter !== null && /^\d+$/.test(retryAfter) ? Number(retryAfter) : NaN;
      const limited = response.status === 429 || response.status === 529;
      const received = now();
      const due = received + seconds * 1000;
      const retryAt = limited
        ? (Number.isSafeInteger(due) ? Math.max(received + 1000, due) : received + RETRY_MILLIS)
        : null;
      // Only retry when the response includes a rate-limit wait and the run has time left.
      if (retry && retryAt !== null && retryAt + 12_000 < end && !deadline.aborted) {
        await new Promise(resolve => setTimeout(resolve, retryAt - received));
        return request(method, path, body, false);
      }
      throw new NotionError(response.status, retryAt);
    }
    return response.json();
  };
}

export const richText = (content, annotations) => ({ type: "text", text: { content }, ...(annotations && { annotations }) });
export const title = value => ({ title: [richText(value)] });
export const date = value => ({ date: value == null ? null : { start: new Date(value).toISOString() } });
export const plain = runs => runs?.map(run => run.plain_text ?? run.text?.content ?? "").join("") ?? "";

export const updatePage = (notion, id, properties, lock) => notion("PATCH", `/pages/${id}`, {
  properties, is_locked: lock,
});
