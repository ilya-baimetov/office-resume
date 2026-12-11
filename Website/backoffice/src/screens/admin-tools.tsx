import { useState } from "react";
import { useMutation, useQuery } from "@tanstack/react-query";
import { Link, useParams } from "react-router-dom";
import { ArrowLeft, Download } from "lucide-react";
import { Button, buttonVariants } from "@/components/ui/button";
import { Confirm } from "@/components/admin/confirm";
import { PageHeader, PanelHeading, Pill } from "@/screens/ui";
import { office, signInPath, type DeletionPreview } from "@/lib/dataProvider";

const utc = new Intl.DateTimeFormat("en-US", {
  year: "numeric", month: "short", day: "numeric", hour: "numeric", minute: "2-digit", timeZone: "UTC",
});
const money = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
const time = (value: number | null) => value === null ? "—" : utc.format(value) + " UTC";

function LoadError({ error }: { error: Error }) {
  const needsSignIn = "status" in error && error.status === 401;
  return <p className="feedback error" role="alert">
    {error.message} {needsSignIn && <a href={signInPath}>Sign in again</a>}
  </p>;
}

const deletionRows = [
  ["sessions", "App and admin sessions", "Revoke"],
  ["challenges", "Pending sign-in challenges", "Remove"],
  ["receipts", "Paid checkout receipts", "Preserve receipt and license history"],
  ["pending_checkouts", "Open checkouts", "Resolve in Stripe first"],
  ["unused_checkouts", "Unused, expired, or canceled checkouts", "Review for removal"],
  ["subscriptions", "Stripe subscriptions", "Review billing and access before closing"],
  ["downloads", "Downloads", "Remove account association"],
  ["installations", "Installations", "Remove account association"],
  ["incidents", "Support incidents", "Remove account association"],
  ["incident_logs", "Stored incident logs", "Review for removal"],
] as const satisfies ReadonlyArray<readonly [keyof DeletionPreview, string, string]>;

function DeletionInventory({ preview }: { preview: DeletionPreview }) {
  return <section className="surface list-card">
    <PanelHeading kicker="Account records" title="Account deletion preview" />
    <div className="tool-copy">
      <p>Verify the requester’s identity and check Stripe for unlinked billing records. This preview reads the records.</p>
      {preview.is_admin === 1 && <p><strong>Administrator account.</strong> Arrange another administrator before processing deletion.</p>}
    </div>
    <div className="table-scroll"><table className="report-table">
      <thead><tr><th scope="col">Records</th><th scope="col">Count</th><th scope="col">Operator step</th></tr></thead>
      <tbody>{deletionRows.map(([key, label, step]) => <tr key={key}><th scope="row">{label}</th><td className="vl-mono">{preview[key]}</td><td>{step}</td></tr>)}</tbody>
    </table></div>
  </section>;
}

export function AccountDetails() {
  const { id = "" } = useParams();
  const account = useQuery({ queryKey: ["office-account-details", id], queryFn: () => office.accountDetails(id), retry: false });
  const [showPreview, setShowPreview] = useState(false);
  const [recheck, setRecheck] = useState<string | null>(null);
  const preview = useQuery({ queryKey: ["office-deletion-preview", id], queryFn: () => office.deletionPreview(id),
    enabled: showPreview, retry: false });
  const recovery = useMutation({
    mutationFn: (checkout: string) => office.recheckStripe(id, checkout),
    onSuccess: async () => {
      setRecheck(null);
      await account.refetch();
      if (showPreview) await preview.refetch();
    },
    onError: () => setRecheck(null),
  });
  const row = account.data;
  return <div className="screen tool-screen">
    <Link className="card-link tool-back" to="/accounts"><ArrowLeft size={15} /> Accounts</Link>
    <PageHeader kicker="People" title="Account details" meta={row?.email} actions={row &&
      <Button variant="outline" aria-expanded={showPreview} onClick={() => setShowPreview(!showPreview)}>
        {showPreview ? "Hide deletion preview" : "Preview account deletion"}
      </Button>} />
    {account.error && <LoadError error={account.error} />}
    {account.isPending && <p role="status">Loading account…</p>}
    {row && <>
      <section className="surface tool-section"><PanelHeading kicker="Entitlements" title="Access" />
        <dl className="tool-facts">
          <div><dt>Current access</dt><dd><Pill tone={row.access === "None" ? "muted" : "ink"}>{row.access}</Pill></dd></div>
          <div><dt>Email verified</dt><dd>{time(row.email_verified_at)}</dd></div>
          <div><dt>Trial ends</dt><dd>{time(row.trial_ends_at)}</dd></div>
          <div><dt>Subscription</dt><dd>{row.plan ? `${row.plan} · ${row.status}` : "—"}</dd></div>
          <div><dt>Subscription period ends</dt><dd>{time(row.period_ends_at)}</dd></div>
          <div><dt>Last Stripe sync</dt><dd>{time(row.stripe_synced_at)}</dd></div>
          <div><dt>Lifetime updates through</dt><dd>{time(row.updates_until)}</dd></div>
        </dl>
      </section>
      <section className="surface tool-section"><PanelHeading kicker="Mac app" title="Active app sessions" />
        {row.sessions.length ? <ul className="tool-items">{row.sessions.map((session, index) => <li key={index}>
          Signed in {time(session.created_at)} · Expires {time(session.expires_at)}
        </li>)}</ul> : <p>No active app sessions.</p>}
      </section>
      <section className="surface list-card">
        <PanelHeading kicker="Billing" title="Recent Stripe checkouts" />
        {recovery.error && <div className="tool-copy"><LoadError error={recovery.error} /></div>}
        {recovery.data && <p className="feedback tool-copy" role="status">
          {recovery.data.checked ? "Checkout checked against Stripe." : "No matching completed Stripe checkout was found."}
        </p>}
        {row.checkouts.length ? <div className="table-scroll"><table className="report-table">
          <thead><tr><th scope="col">Checkout</th><th scope="col">Plan</th><th scope="col">Status</th>
            <th scope="col">Paid</th><th scope="col">Updates through</th><th scope="col">Refunds and disputes</th><th scope="col">Action</th></tr></thead>
          <tbody>{row.checkouts.map(checkout => <tr key={checkout.id}>
            <td><code>{checkout.id}</code></td><td>{checkout.plan ?? "—"}</td>
            <td>{checkout.license_revoked_at === null ? checkout.subscription_status ?? checkout.state : "Revoked"}</td>
            <td>{time(checkout.paid_at)}</td><td>{time(checkout.updates_until)}</td>
            <td>{money.format(checkout.refunded_cents / 100)}{checkout.dispute_status ? ` · ${checkout.dispute_status}` : ""}</td>
            <td><Button size="sm" variant="outline" disabled={recovery.isPending} onClick={() => { recovery.reset(); setRecheck(checkout.id); }}>
              Recheck in Stripe
            </Button></td>
          </tr>)}</tbody>
        </table></div> : <p className="tool-copy">No Stripe checkouts.</p>}
      </section>
    </>}
    {showPreview && preview.isPending && <p role="status">Loading deletion preview…</p>}
    {showPreview && preview.error && <LoadError error={preview.error} />}
    {showPreview && preview.data && <DeletionInventory preview={preview.data} />}
    <Confirm isOpen={recheck !== null} title="Recheck this checkout?"
      content="Office Resume will read Stripe and update the account’s access if the payment or subscription state changed."
      confirm="Recheck in Stripe" loading={recovery.isPending}
      onClose={() => { if (!recovery.isPending) setRecheck(null); }}
      onConfirm={() => { if (recheck) recovery.mutate(recheck); }} />
  </div>;
}

export function IncidentDetails() {
  const { id = "" } = useParams();
  const incident = useQuery({ queryKey: ["office-incident-details", id], queryFn: () => office.incidentDetails(id), retry: false });
  const row = incident.data;
  return <div className="screen tool-screen">
    <Link className="card-link tool-back" to="/incidents"><ArrowLeft size={15} /> Incidents</Link>
    <PageHeader kicker="Activity" title="Support incident" meta={row && <code>{row.id}</code>} actions={
      row?.log_available === 1 && <a className={buttonVariants()} href={`/admin/v1/incidents/${encodeURIComponent(id)}/log.txt`}>
        <Download size={16} /> Download log.txt
      </a>} />
    {incident.error && <LoadError error={incident.error} />}
    {incident.isPending && <p role="status">Loading incident…</p>}
    {row && <section className="surface tool-section"><PanelHeading kicker="Diagnostics" title="Details" />
      <dl className="tool-facts">
        <div><dt>Received</dt><dd>{time(row.received_at)}</dd></div>
        <div><dt>Account</dt><dd>{row.account_email ?? "Submitted while signed out"}</dd></div>
        <div><dt>Office Resume version</dt><dd>{row.app_version} · Build {row.build ?? "—"}</dd></div>
        <div><dt>Status</dt><dd>{row.resolved_at === null ? "Open" : `Resolved ${time(row.resolved_at)}`}</dd></div>
        <div><dt>Diagnostic log</dt><dd>{row.log_available ? `Expires ${time(row.log_expires_at)}` : "Unavailable or expired"}</dd></div>
      </dl>
    </section>}
  </div>;
}

export function StripeReleaseCheck() {
  const [confirm, setConfirm] = useState(false);
  const result = useMutation({ mutationFn: office.stripeChecks, onSettled: () => setConfirm(false) });
  return <div className="screen tool-screen">
    <Link className="card-link tool-back" to="/checkouts"><ArrowLeft size={15} /> Checkouts</Link>
    <PageHeader kicker="Billing" title="Stripe release check" meta="Verify prices, coupons, and read permissions in this environment."
      actions={<Button onClick={() => setConfirm(true)} disabled={result.isPending}>Run read-only check</Button>} />
    {result.error && <LoadError error={result.error} />}
    {result.data && <section className="surface list-card">
      <div className="table-scroll"><table className="report-table">
        <thead><tr><th scope="col">Check</th><th scope="col">Result</th><th scope="col">Details</th></tr></thead>
        <tbody>{result.data.checks.map(check => <tr key={check.name}>
          <th scope="row">{check.name}</th><td><Pill tone={check.ok ? "ink" : "soft"}>{check.ok ? "Pass" : "Fail"}</Pill></td><td>{check.detail}</td>
        </tr>)}</tbody>
      </table></div>
    </section>}
    <Confirm isOpen={confirm} title="Run the Stripe release check?"
      content="Office Resume will read prices, coupons and Stripe permissions in this environment."
      confirm="Run check" loading={result.isPending}
      onClose={() => { if (!result.isPending) setConfirm(false); }}
      onConfirm={() => { if (!result.isPending) result.mutate(); }} />
  </div>;
}
