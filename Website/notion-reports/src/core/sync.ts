// Upstream: ilya-baimetov/vibeloom-consulting@b1bae2396a22397e2cab04ede02620c3b19ee17d outreach/core/sync/index.ts
// Shared front-end sync core. No runtime dependencies: works in a Notion Worker, a browser or a test.
//
// A front end = this core + a Store adapter (where local data lives) + a thin host (what triggers
// `run`). One run: take the back end's lease, push local edits as commands, pull the change feed
// into the store, save the cursor, release the lease.

export interface Change { table: string; id: string | number; op: 'upsert' | 'delete'; record: Record<string, any> | null }
export interface Command { type: string; args: Record<string, unknown>; expect?: Record<string, unknown> }
export interface Problem {
  type: string; title: string; status: number; detail?: string;
  errors?: { field: string; message: string }[];
  failed?: string[];
  current?: { table: string; record: Record<string, any> | null }[];
}

/** One atomic request: all of a local record's pending edits (and its pending action, if any). */
export interface PendingWrite { ref: string; key: string; commands: Command[] }

export interface Store {
  /** Called at the start of a run with the state saved at the end of the last one. */
  begin(state: Record<string, unknown>): Promise<void>;
  /** Local edits to send, oldest first. */
  pending(): Promise<PendingWrite[]>;
  /** The back end applied `ref`'s commands. */
  acknowledge(ref: string, results: Record<string, any>[]): Promise<void>;
  /** The back end refused them: revert to the server's values and tell the person why. */
  reject(ref: string, problem: Problem): Promise<void>;
  /** Apply a page of feed changes. Must be idempotent (a page can be re-applied after a crash). */
  apply(changes: Change[]): Promise<void>;
  afterPage?(page: FeedPage): Promise<void>;
  /** State to save for the next run. */
  end(): Record<string, unknown>;
}

// ---------------------------------------------------------------- API client

export class CrmError extends Error {
  constructor(public status: number, public problem: Problem | null, message?: string) {
    super(message ?? problem?.detail ?? problem?.title ?? `HTTP ${status}`);
  }
}

export interface FeedPage { changes: Change[]; next: string; more: boolean; snapshot?: { table: string; start: boolean; end: boolean } }

export function crmClient(origin: string, token: string, fetchImpl: typeof fetch = fetch.bind(globalThis), prefix = '/api/v1/') {
  const base = new URL(prefix, origin);
  if (base.protocol !== 'https:' || base.username || base.password) throw new Error('CRM origin must be https without credentials');

  async function call(method: string, path: string, body?: unknown, headers: Record<string, string> = {}) {
    const res = await fetchImpl(new URL(path, base), {
      method, redirect: 'error', signal: AbortSignal.timeout(20_000),
      headers: { Authorization: `Bearer ${token}`, ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}), ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    if (res.status === 204) return null;
    const text = await res.text();
    const data = text ? JSON.parse(text) : null;
    if (!res.ok) throw new CrmError(res.status, data && typeof data === 'object' ? data : null);
    return data;
  }

  return {
    /** null when another sync holds the lease. */
    async lease(): Promise<{ lease: string; expires: string; state: Record<string, unknown> } | null> {
      try { return await call('POST', 'lease'); } catch (e) { if (e instanceof CrmError && e.status === 409) return null; throw e; }
    },
    release: (lease: string, state: Record<string, unknown>) => call('DELETE', 'lease', { lease, state }),
    changes: (since: string, limit = 20): Promise<FeedPage> => call('GET', `changes?since=${encodeURIComponent(since)}&limit=${limit}`),
    get: (table: string, id: string | number): Promise<Record<string, any>> => call('GET', `${table}/${encodeURIComponent(id)}`),
    accountByEmail: async (email: string) => (await call('GET', 'accounts?email=' + encodeURIComponent(email))).records[0] ?? null,
    commands: (commands: Command[], key: string): Promise<{ results: Record<string, any>[] }> => call('POST', 'commands', { commands }, { 'Idempotency-Key': key }),
  };
}

export type CrmClient = ReturnType<typeof crmClient>;

// ---------------------------------------------------------------- sync loop

export interface RunResult { skipped?: 'lease-held'; pushed: number; rejected: number; pulled: number; pages: number; cursor?: string }

/** Rejections the person must fix; anything else (network, 5xx, auth, rate limit) is retried next run. */
const isRejection = (e: unknown): e is CrmError =>
  e instanceof CrmError && e.status >= 400 && e.status < 500 && ![401, 403, 408, 429].includes(e.status);

export function createSync(opts: { api: CrmClient; store: Store; budgetMs?: number; pageSize?: number; log?: (event: string, detail?: unknown) => void }) {
  const { api, store } = opts;
  const budget = opts.budgetMs ?? 45_000;
  const log = opts.log ?? (() => {});

  return {
    async run(): Promise<RunResult> {
      const started = Date.now();
      const out: RunResult = { pushed: 0, rejected: 0, pulled: 0, pages: 0 };
      const held = await api.lease();
      if (!held) return { ...out, skipped: 'lease-held' };
      let state: Record<string, unknown> = held.state ?? {};
      let began = false;
      try {
        await store.begin((state.store as Record<string, unknown>) ?? {});
        began = true;

        // 1. Push first, so a pull never overwrites an edit that hasn't been sent.
        for (const w of await store.pending()) {
          try {
            const r = await api.commands(w.commands, w.key);
            await store.acknowledge(w.ref, r.results ?? []);
            out.pushed++;
          } catch (e) {
            if (!isRejection(e)) throw e;
            await store.reject(w.ref, e.problem ?? { type: '/problems/unknown', title: e.message, status: e.status });
            out.rejected++;
            log('rejected', { ref: w.ref, status: e.status, detail: e.problem?.detail });
          }
        }

        // 2. Pull the feed page by page, within the time budget.
        let since = typeof state.cursor === 'string' ? state.cursor : '';
        while (Date.now() - started < budget) {
          let page: FeedPage;
          try { page = await api.changes(since, opts.pageSize ?? 20); }
          catch (e) {
            if (e instanceof CrmError && e.status === 410) { log('cursor-reset'); since = ''; continue; }
            throw e;
          }
          if (page.changes.length) await store.apply(page.changes);
          if (store.afterPage) await store.afterPage(page);
          out.pulled += page.changes.length;
          out.pages++;
          const moved = page.next !== since;
          since = page.next;
          state = { ...state, cursor: since };
          if (!page.more || (!moved && !page.changes.length)) break;
        }
        out.cursor = since;
      } finally {
        if (began) state = { ...state, store: store.end() };
        try { await api.release(held.lease, state); } catch (e) { log('release-failed', String((e as Error)?.message ?? e)); }
      }
      return out;
    },
  };
}

// ---------------------------------------------------------------- doorbell

/** Constant-time string compare (length still leaks, which is fine for fixed-length tokens). */
export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

/**
 * Check a `records.changed` doorbell from the back end. Same contract as Office Resume:
 * POST, `Authorization: Bearer <token>`, body {type: 'records.changed', version: 1, id, occurredAt, tables}.
 */
export function parseDoorbell(req: { method: string; headers: Record<string, string>; rawBody: string }, token: string | undefined):
  { ok: true; id: string; tables: string[] } | { ok: false; status: 400 | 401 } {
  if (!token || req.method !== 'POST') return { ok: false, status: 401 };
  if (!safeEqual(req.headers.authorization ?? req.headers.Authorization ?? '', `Bearer ${token}`)) return { ok: false, status: 401 };
  try {
    const e = JSON.parse(req.rawBody);
    if (e?.type !== 'records.changed' || e.version !== 1 || typeof e.id !== 'string') return { ok: false, status: 400 };
    return { ok: true, id: e.id, tables: Array.isArray(e.tables) ? e.tables.filter((t: unknown) => typeof t === 'string') : [] };
  } catch { return { ok: false, status: 400 }; }
}

/** Short stable fingerprint (FNV-1a, 32-bit) used by adapters to detect local edits. */
export function fingerprint(value: unknown): string {
  const s = JSON.stringify(value ?? null);
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 0x01000193) >>> 0; }
  return h.toString(16).padStart(8, '0');
}
