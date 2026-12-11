import { HttpError, type DataProvider, type GetListParams } from "ra-core";

export const resources = ["accounts", "downloads", "installations", "incidents", "checkouts", "subscriptions"] as const;
export type Resource = typeof resources[number];
export type Row = { id: string; [key: string]: unknown };
export const signInPath = "/admin/sign-in";

export type AdminAccount = {
  id: string; email: string; access: string; email_verified_at: number | null; trial_ends_at: number | null;
  plan: string | null; status: string | null; period_ends_at: number | null; stripe_synced_at: number | null; updates_until: number | null;
  sessions: { created_at: number; expires_at: number }[];
  checkouts: {
    id: string; plan: string | null; state: string; paid_at: number | null; updates_until: number | null;
    refunded_cents: number; dispute_status: string | null; license_revoked_at: number | null; subscription_status: string | null;
  }[];
};

export type DeletionPreview = {
  email: string; is_admin: 0 | 1; sessions: number; challenges: number; receipts: number; pending_checkouts: number;
  unused_checkouts: number; subscriptions: number; downloads: number; installations: number; incidents: number; incident_logs: number;
};

export type AdminIncident = {
  id: string; account_email: string | null; received_at: number; app_version: string; build: number | null;
  resolved_at: number | null; log_expires_at: number | null; log_available: 0 | 1;
};

export type StripeCheck = { name: string; ok: boolean; detail: string };

export type Command = {
  type: string;
  args: Record<string, unknown>;
  expect?: Record<string, unknown>;
};

export type Summary = {
  generatedAt: number;
  metrics: Record<"downloads" | "installed" | "activated" | "website" | "in_app" | "builds" | "grants" |
    "users" | "paid_accounts" | "monthly" | "yearly" | "lifetime", number>;
  funnel: { week: number; website: number; installed: number; trials: number; paid: number; updater: number }[];
};

const fields: Record<Resource, string[]> = {
  accounts: ["email", "id"], downloads: ["email", "id", "source"], installations: ["email", "id", "build"],
  incidents: ["email", "id", "app_version", "build"], checkouts: ["email", "account_id", "id", "plan", "state"],
  subscriptions: ["email", "account_id", "id", "plan", "status"],
};

function table(resource: string): Resource {
  if (!resources.includes(resource as Resource)) throw new HttpError("Unknown resource", 404);
  return resource as Resource;
}

function sortRows(rows: Row[], field: string, ascending: boolean) {
  const direction = ascending ? 1 : -1;
  return [...rows].sort((a, b) => {
    const x = a[field], y = b[field];
    if (x === y) return a.id.localeCompare(b.id);
    if (x == null) return 1;
    if (y == null) return -1;
    const comparison = typeof x === "number" && typeof y === "number" ? x - y
      : String(x).localeCompare(String(y), undefined, { numeric: true, sensitivity: "base" });
    return comparison * direction;
  });
}

export function createDataProvider(fetchImpl: typeof fetch = (...args) => fetch(...args)) {
  const inFlight = new Map<Resource, { rows: Promise<Row[]>; started: number }>();

  async function request<T>(path: string, init?: RequestInit): Promise<T> {
    const result = await fetchImpl("/admin/v1" + path, { credentials: "same-origin", ...init });
    const response = await result.json().catch(() => null);
    if (!result.ok) throw new HttpError(response?.detail || response?.errors?.[0]?.message || response?.title ||
      "Back office request failed", result.status, response);
    return response as T;
  }

  async function fetchAll(resource: Resource) {
    const rows: Row[] = [];
    const cursors = new Set<string>();
    let after = "";
    do {
      const params = new URLSearchParams({ after, limit: "90" });
      const page = await request<{ records: Row[]; next: string | null }>(`/${resource}?${params}`);
      rows.push(...page.records);
      after = page.next ?? "";
      if (after && (cursors.has(after) || cursors.size >= 200)) throw new HttpError("The list could not be loaded completely.", 503);
      if (after) cursors.add(after);
    } while (after);
    return rows;
  }

  function all(resource: Resource) {
    const cached = inFlight.get(resource);
    if (cached && Date.now() - cached.started < 5_000) return cached.rows;
    const entry = { rows: fetchAll(resource), started: Date.now() };
    inFlight.set(resource, entry);
    void entry.rows.catch(() => { if (inFlight.get(resource) === entry) inFlight.delete(resource); });
    return entry.rows;
  }

  async function list(resourceText: string, params: GetListParams) {
    const resource = table(resourceText);
    const { q, milestone, ...filters } = params.filter ?? {};
    const search = String(q ?? "").trim().toLowerCase();
    const filtered = (await all(resource)).filter(row =>
      (!search || fields[resource].some(key => String(row[key] ?? "").toLowerCase().includes(search))) &&
      (milestone !== "downloaded" || row.installed_at == null) &&
      (milestone !== "installed" || row.installed_at != null) &&
      (milestone !== "activated" || row.activated_at != null) &&
      Object.entries(filters).every(([key, value]) => value === "" || value == null || row[key] === value));
    const { field, order } = params.sort ?? { field: "id", order: "ASC" };
    const { page, perPage } = params.pagination ?? { page: 1, perPage: 20 };
    return { data: sortRows(filtered, field, order === "ASC").slice((page - 1) * perPage, page * perPage), total: filtered.length };
  }

  const one = (resource: string, id: string | number) => request<Row>(`/${table(resource)}/${encodeURIComponent(id)}`);
  const readonly = async () => { throw new HttpError("Use the actions available for this record.", 405); };

  const provider = {
    getList: list,
    getOne: async (resource: string, { id }: { id: string | number }) => ({ data: await one(resource, id) }),
    getMany: async (resource: string, { ids }: { ids: (string | number)[] }) => ({ data: await Promise.all(ids.map(id => one(resource, id))) }),
    getManyReference: (resource: string, params: GetListParams & { target: string; id: string | number }) =>
      list(resource, { ...params, filter: { ...params.filter, [params.target]: params.id } }),
    create: readonly, update: readonly, updateMany: readonly, delete: readonly, deleteMany: readonly,
    summary: () => request<Summary>("/summary"),
    session: () => request<{ email: string; environment: "production" | "staging" }>("/session"),
    accountByEmail: async (email: string) => (await request<{ records: Row[] }>("/accounts?" + new URLSearchParams({ email }))).records[0],
    accountDetails: (id: string) => request<AdminAccount>(`/accounts/${encodeURIComponent(id)}/details`),
    deletionPreview: (id: string) => request<DeletionPreview>(`/accounts/${encodeURIComponent(id)}/deletion-preview`),
    incidentDetails: (id: string) => request<AdminIncident>(`/incidents/${encodeURIComponent(id)}/details`),
    stripeChecks: () => request<{ checks: StripeCheck[] }>("/billing-check", { method: "POST" }),
    async recheckStripe(id: string, checkout: string) {
      const result = await request<{ checked: boolean }>(`/accounts/${encodeURIComponent(id)}/stripe-recheck`, {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ checkout_id: checkout }),
      });
      inFlight.clear();
      return result;
    },
    invalidate: () => inFlight.clear(),
    async command(commands: Command[], key: string = crypto.randomUUID()) {
      const response = await request<{ results: { id: string | null; ok: boolean; outcome: string }[] }>("/commands", {
        method: "POST", headers: { "Content-Type": "application/json", "Idempotency-Key": key },
        body: JSON.stringify({ commands }),
      });
      inFlight.clear();
      return response.results;
    },
  };
  return provider;
}
export const office = createDataProvider();
export const dataProvider = office as unknown as DataProvider;
