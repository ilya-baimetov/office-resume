import { useState, type FormEvent, type ReactNode } from "react";
import { useGetList, useRefresh, type HttpError } from "ra-core";
import { Link } from "react-router-dom";
import { ArrowDown, ArrowUp, ChevronLeft, ChevronRight, RefreshCw, Search, UserPlus } from "lucide-react";
import { Button, buttonVariants } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Confirm } from "@/components/admin/confirm";
import { PageHeader, Pill } from "@/screens/ui";
import { office, signInPath, type Command, type Resource, type Row } from "@/lib/dataProvider";

const dateFormat = new Intl.DateTimeFormat("en-US", { month: "short", day: "numeric", year: "numeric" });
const money = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
const date = (value: unknown) => typeof value === "number" && value ? dateFormat.format(value) : "—";
const label = (value: unknown) => typeof value === "string" && value ? value.replaceAll("_", " ").replace(/^./, c => c.toUpperCase()) : "—";
const short = (value: unknown) => typeof value === "string" ? <code title={value}>{value.length > 18 ? value.slice(0, 15) + "…" : value}</code> : "—";
const email = (row: Row) => typeof row.email === "string" ? row.email : row.account_id ? short(row.account_id) : "—";

function status(value: string, tone?: "ink" | "soft" | "crimson" | "muted") { return <Pill tone={tone}>{value}</Pill>; }

function access(row: Row) {
  if (row.complimentary_enabled === 1) return status("Complimentary", "soft");
  if (row.subscription_plan) return status(label(row.subscription_plan), "ink");
  if (row.updates_until) return status("Lifetime", "ink");
  if (typeof row.trial_ends_at === "number" && row.trial_ends_at > Date.now()) return status("Trial");
  return status(row.email_verified_at ? "Inactive" : "Unverified", "muted");
}

type Cell = { key: string; name: string; show: (row: Row) => ReactNode };
type View = {
  resource: Resource; title: string; description: string; sort: string; descending?: boolean; columns: Cell[];
  filter?: { key: string; label: string; options: { label: string; value: string | number }[] };
};
const col = (key: string, name: string, show = (row: Row): ReactNode => label(row[key])) => ({ key, name, show });
const dateColumn = (key: string, name: string) => col(key, name, row => date(row[key]));

const views: Record<string, View> = {
  accounts: { resource: "accounts", title: "Accounts", description: "Manage account access and app sessions.", sort: "email",
    columns: [col("email", "Email", email), col("complimentary_enabled", "Access", access), dateColumn("email_verified_at", "Verified"),
      dateColumn("trial_ends_at", "Trial ends"), col("installs", "Installs", row => Number(row.installs)), dateColumn("last_installed", "Last installed")] },
  free: { resource: "accounts", title: "Free Users", description: "Manage perpetual complimentary access.", sort: "email",
    columns: [col("email", "Email", email), col("complimentary_enabled", "Access", access), dateColumn("email_verified_at", "Verified"),
      col("installs", "Installs", row => Number(row.installs))] },
  downloads: { resource: "downloads", title: "Downloads", description: "Track website installers and in-app updates.", sort: "downloaded_at", descending: true,
    columns: [col("id", "Download ID", row => short(row.id)), col("source", "Source", row => row.source === "in_app" ? "In-app update" : "Website"),
      dateColumn("downloaded_at", "Downloaded"), dateColumn("installed_at", "Installed"), dateColumn("activated_at", "Activated"), col("email", "Verified email", email)],
    filter: { key: "source", label: "Source", options: [{ label: "Website", value: "website" }, { label: "In-app update", value: "in_app" }] } },
  installations: { resource: "installations", title: "Installations", description: "See each recorded build on a Mac.", sort: "recorded_at", descending: true,
    columns: [col("installation_id", "Installation ID", row => short(row.installation_id)), col("build", "Build", row => String(row.build)),
      col("email", "Verified email", email), dateColumn("recorded_at", "Recorded")] },
  incidents: { resource: "incidents", title: "Incidents", description: "Review diagnostics and resolve support incidents.", sort: "received_at", descending: true,
    columns: [col("id", "Incident", row => short(row.id)), col("email", "Verified email", email),
      col("app_version", "App version", row => `${row.app_version ?? "—"}${row.build ? ` · ${row.build}` : ""}`),
      dateColumn("received_at", "Received"), col("resolved", "Status", row => row.resolved_at ? status("Resolved", "ink") : status("Open", "crimson"))],
    filter: { key: "resolved", label: "Status", options: [{ label: "Open", value: 0 }, { label: "Resolved", value: 1 }] } },
  checkouts: { resource: "checkouts", title: "Checkouts", description: "Review purchases, receipts, and open checkout sessions.", sort: "created_at", descending: true,
    columns: [col("email", "Account", email), col("plan", "Plan"), col("state", "Status", row => status(label(row.state), row.state === "paid" ? "ink" : "muted")),
      col("total_cents", "Amount", row => Number.isFinite(row.total_cents) ? money.format(Number(row.total_cents) / 100) : "—"),
      dateColumn("created_at", "Created"), dateColumn("paid_at", "Paid")],
    filter: { key: "state", label: "Status", options: ["draft", "reserved", "payment_pending", "paid", "expired", "canceled"].map(value => ({ label: label(value), value })) } },
  subscriptions: { resource: "subscriptions", title: "Subscriptions", description: "Review recurring plans and their current status.", sort: "period_ends_at", descending: true,
    columns: [col("email", "Account", email), col("plan", "Plan"), col("status", "Status", row => status(label(row.status), row.status === "active" ? "ink" : "muted")),
      dateColumn("period_ends_at", "Current period ends"), col("id", "Stripe subscription", row => short(row.id))],
    filter: { key: "status", label: "Status", options: ["active", "trialing", "past_due", "unpaid", "paused", "canceled"].map(value => ({ label: label(value), value })) } },
};

const perPage = 15;
type Action = { command: Command; title: string; detail: string; confirm: string; success: string; key: string };

export function Records({ name }: { name: string }) {
  const view = views[name];
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState("");
  const [milestone, setMilestone] = useState("");
  const [sort, setSort] = useState<{ field: string; order: "ASC" | "DESC" }>({ field: view.sort, order: view.descending ? "DESC" : "ASC" });
  const [page, setPage] = useState(1);
  const [notice, setNotice] = useState<{ text: string; error?: boolean } | null>(null);
  const [recipient, setRecipient] = useState("");
  const [action, setAction] = useState<Action | null>(null);
  const [busy, setBusy] = useState(false);
  const refresh = useRefresh();
  const choice = view.filter?.options.find(option => String(option.value) === filter);
  const { data = [], total = 0, isPending, error } = useGetList<Row, HttpError>(view.resource, {
    pagination: { page, perPage }, sort, filter: { q: query, ...(name === "free" && { complimentary_enabled: 1 }),
      ...(view.filter && choice && { [view.filter.key]: choice.value }), ...(name === "downloads" && { milestone }) },
  });
  const queryError = error?.message;
  const billing = name === "checkouts" || name === "subscriptions";
  const people = name === "accounts" || name === "free";
  const actionColumn = ["accounts", "free", "incidents"].includes(name);
  const pages = Math.max(1, Math.ceil(total / perPage));

  async function apply(command: Command, success: string, key?: string) {
    setBusy(true);
    setNotice(null);
    try {
      await office.command([command], key);
      setAction(null);
      setNotice({ text: success });
      refresh();
      if (command.type === "complimentary.grant") setRecipient("");
    } catch (error) {
      const issue = error as { status?: number; message?: string };
      if (issue.status === 409) {
        setAction(null);
        office.invalidate();
        refresh();
      }
      setNotice({ error: true, text: issue.status === 409 ? "This record changed. Review the updated data before trying again."
        : issue.message ?? "The action failed." });
    } finally { setBusy(false); }
  }

  async function grant(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setNotice(null);
    const address = recipient.trim().toLowerCase();
    try {
      const row = await office.accountByEmail(address);
      const expect = row && { complimentary_version: row.complimentary_version, complimentary_enabled: row.complimentary_enabled };
      setAction({ key: crypto.randomUUID(), command: { type: "complimentary.grant", args: { email: address }, expect },
        title: "Grant complimentary access?", detail: `${address} will receive complimentary access until you revoke it.`,
        confirm: "Grant access", success: `Complimentary access granted to ${address}.` });
    } catch (error) {
      setNotice({ error: true, text: (error as Error).message });
    } finally { setBusy(false); }
  }

  function open(row: Row) {
    const key = crypto.randomUUID();
    if (name === "free") setAction({ key, command: { type: "complimentary.revoke", args: { email: row.email },
      expect: { complimentary_enabled: row.complimentary_enabled, complimentary_version: row.complimentary_version } },
      title: "Revoke complimentary access?", detail: `${row.email} will lose complimentary access. Other active entitlements still apply.`,
      confirm: "Revoke access", success: "Complimentary access revoked." });
    else if (name === "incidents") setAction({ key, command: { type: "incidents.resolve", args: { id: row.id }, expect: { resolved_at: row.resolved_at } },
      title: "Resolve this incident?", detail: "The incident will move to Resolved. Its diagnostic log expires within seven days.",
      confirm: "Resolve incident", success: "Incident resolved." });
    else setAction({ key, command: { type: "sessions.revoke_all", args: { account_id: row.id }, expect: { email: row.email } },
      title: "Sign out all Macs?", detail: `${row.email} will need to sign in again on each Mac.`,
      confirm: "Sign out all Macs", success: "All app sessions were revoked." });
  }

  return <div className="screen">
    <PageHeader kicker={people ? "People" : billing ? "Billing" : "Activity"} title={view.title} meta={view.description} actions={<>
      {billing && <Link className={buttonVariants({ variant: "outline" })} to="/stripe-check">Stripe release check</Link>}
      <Button variant="ghost" size="icon" aria-label="Refresh records" onClick={() => { office.invalidate(); refresh(); }}><RefreshCw /></Button>
    </>} />
    {name === "free" && <form className="surface grant-form" onSubmit={grant}>
      <div><div className="vl-kicker">Complimentary access</div><h2>Grant access</h2><p>Complimentary access stays active until revoked.</p></div>
      <div className="grant-controls"><label className="sr-only" htmlFor="recipient">Account email</label>
        <Input id="recipient" type="email" placeholder="name@example.com" value={recipient} onChange={event => setRecipient(event.target.value)} required maxLength={254} />
        <Button type="submit" disabled={busy || !recipient.trim()}><UserPlus size={17} /> Grant access</Button>
      </div>
    </form>}
    {notice && <p className={`feedback ${notice.error ? "error" : "success"}`} role={notice.error ? "alert" : "status"}>{notice.text}</p>}
    {queryError && <p className="feedback error" role="alert">{queryError} {(error as HttpError | null)?.status === 401 && <a href={signInPath}>Sign in again</a>}</p>}
    <section className="surface list-card" aria-label={view.title}>
      <div className="list-toolbar"><div className="search-field"><Search size={17} /><Input aria-label={`Search ${view.title.toLowerCase()}`}
        placeholder="Search records" value={query} onChange={event => { setQuery(event.target.value); setPage(1); }} /></div>
        {view.filter && <label className="view-filter"><span>{view.filter.label}</span><select value={filter} onChange={event => { setFilter(event.target.value); setPage(1); }}>
          <option value="">All</option>{view.filter.options.map(option => <option key={option.value} value={String(option.value)}>{option.label}</option>)}
        </select></label>}
        {name === "downloads" && <label className="view-filter"><span>Milestone</span>
          <select value={milestone} onChange={event => { setMilestone(event.target.value); setPage(1); }}>
            <option value="">All</option><option value="downloaded">Download only</option>
            <option value="installed">Installed</option><option value="activated">Activated</option>
          </select>
        </label>}<span className="record-count">{total} {total === 1 ? "record" : "records"}</span></div>
      <div className="table-scroll"><table className="report-table records-table">
        <thead><tr>{view.columns.map(column => <th key={column.key} scope="col"
          aria-sort={sort.field === column.key ? sort.order === "ASC" ? "ascending" : "descending" : undefined}>
          <button type="button" className="sort-heading" onClick={() => { setSort({ field: column.key, order: sort.field === column.key && sort.order === "ASC" ? "DESC" : "ASC" }); setPage(1); }}>
            {column.name}{sort.field === column.key && (sort.order === "ASC" ? <ArrowUp size={13} /> : <ArrowDown size={13} />)}
          </button>
        </th>)}{actionColumn && <th scope="col">Actions</th>}</tr></thead>
        <tbody>{data.map(row => <tr key={row.id}>
          {view.columns.map(column => <td key={column.key}>{column.show(row)}</td>)}
          {actionColumn && <td className="row-actions">
            {(name === "accounts" || name === "incidents") &&
              <Link to={`/${name}/${encodeURIComponent(row.id)}/show`}>Details</Link>}
            {(name !== "incidents" || !row.resolved_at) && <Button size="sm" variant="outline" onClick={() => open(row)}>
              {name === "free" ? "Revoke" : name === "incidents" ? "Resolve" : "Sign out"}
            </Button>}
          </td>}
        </tr>)}{!data.length && <tr><td className="empty-state" colSpan={view.columns.length + Number(actionColumn)}>
          {isPending ? "Loading records…" : queryError ? "Records unavailable." : query || filter || milestone ? "No matching records." : "No records yet."}
        </td></tr>}</tbody>
      </table></div>
      {pages > 1 && <div className="pagination-bar"><span>Page {page} of {pages}</span>
        <Button size="icon-sm" variant="outline" aria-label="Previous page" disabled={page === 1} onClick={() => setPage(page - 1)}><ChevronLeft /></Button>
        <Button size="icon-sm" variant="outline" aria-label="Next page" disabled={page === pages} onClick={() => setPage(page + 1)}><ChevronRight /></Button>
      </div>}
    </section>
    <Confirm isOpen={Boolean(action)} title={action?.title ?? ""} content={action?.detail ?? ""} confirm={action?.confirm}
      confirmColor={action?.command.type === "complimentary.grant" ? "primary" : "warning"} loading={busy} onClose={() => { if (!busy) setAction(null); }}
      onConfirm={() => { if (action && !busy) void apply(action.command, action.success, action.key); }} />
  </div>;
}
