const CSS = `
  :root { color-scheme: light; font: 15px/1.5 system-ui, sans-serif; color: #1b2230; background: #f1f4f8; }
  * { box-sizing: border-box; }
  body { margin: 0; }
  main { max-width: 1120px; margin: auto; padding: 36px 20px; }
  header { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 12px; margin-bottom: 20px; }
  header p { margin: 2px 0 0; }
  h1, h2, p { margin: 0 0 12px; }
  h1 { font-size: clamp(25px, 5vw, 34px); line-height: 1.2; letter-spacing: -.025em; }
  h2 { font-size: 20px; }
  .muted, caption { color: #4e5d72; }
  .card { background: white; border: 1px solid #dbe1eb; border-radius: 12px; padding: 20px; margin-bottom: 16px; }
  .narrow { max-width: 430px; margin: 12vh auto 0; }
  .counts { display: grid; grid-template-columns: repeat(3, 1fr); gap: 12px; margin: 0 0 16px; }
  .counts .card { margin: 0; }
  .counts dt { color: #4e5d72; }
  .counts dd { margin: 0; font-size: 29px; font-weight: 700; line-height: 1.2; }
  .actions { display: flex; flex-wrap: wrap; align-items: end; gap: 10px; margin: 0 0 12px; }
  label { display: grid; gap: 4px; }
  input, button, select, .button { font: inherit; border: 1px solid #b6c1d0; border-radius: 6px; padding: 8px 12px; }
  button, .button { background: #fff; color: #1b2230; text-decoration: none; cursor: pointer; display: inline-block; }
  .primary { background: #204fb5; border-color: #204fb5; color: white; }
  .remove { color: #8a253b; }
  :focus-visible { outline: 2px solid #204fb5; outline-offset: 2px; }
  .table-wrap { overflow: auto; }
  table { border-collapse: collapse; width: 100%; text-align: left; }
  th, td { border-bottom: 1px solid #e6eaf0; padding: 10px; vertical-align: top; }
  th { background: #f6f8fa; white-space: nowrap; }
  code, time { white-space: nowrap; }
  caption { text-align: left; padding: 0 0 8px; }
  .notice { background: #edf4ff; padding: 9px 12px; border-radius: 6px; }
  .navigation { display: flex; gap: 12px; align-items: center; margin: 12px 0 0; }
  @media (max-width: 560px) {
    main { padding: 22px 12px; }
    .card { padding: 12px; }
    .counts { gap: 6px; }
    .counts dd { font-size: 23px; }
  }
`;

const FILTER_LABELS = {
  all: "All milestones", downloaded: "Download only", installed: "Installed", activated: "Activated",
};

const NOTICE_TEXT = {
  grant: "Complimentary access saved.",
  remove: "Complimentary access removed.",
  invalid: "Enter a valid email address and try again.",
};

export function adminPage(title, contents, narrow = true) {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1"><title>${title}</title>
  <style>${CSS}</style></head><body><main>${narrow ? '<section class="card narrow"><h1>' + title + '</h1>' + contents + '</section>' : contents}</main></body></html>`;
}

export function loginPage(message = "", destination = "/admin") {
  const link = destination === "/admin" ? "/admin/google" : `/admin/google?return=${encodeURIComponent(destination)}`;
  return adminPage("Office Resume dashboard", `
    ${message ? `<p class="notice" role="status">${message}</p>` : ""}
    <p class="muted">Sign in to the Office Resume dashboard.</p>
    <a class="button primary" href="${link}">Sign in with Google</a>`);
}

function utcTime(value) {
  if (!Number.isFinite(value)) return "—";
  const stamp = new Date(value).toISOString();
  return `<time datetime="${stamp}">${stamp.slice(0, 16).replace("T", " ")}</time>`;
}

export function dashboard(data, escape) {
  const { totals, rows, emails, email, state, query, previous, next, notice } = data;
  const filterOptions = Object.entries(FILTER_LABELS).map(([value, label]) =>
    `<option value="${value}"${value === state ? " selected" : ""}>${label}</option>`).join("");
  const downloadRows = rows.map(row => `<tr><td><code>${escape(row.id)}</code></td><td>${row.source === "in_app" ? "In-app update" : "Website"}</td>
    <td>${utcTime(row.downloaded_at)}</td><td>${utcTime(row.installed_at)}</td>
    <td>${utcTime(row.activated_at)}</td><td>${escape(row.email ?? "—")}</td></tr>`).join("");
  const grantRows = emails.map(address => `<tr><td>${escape(address)}</td><td>
    <form method="post" action="/admin/complimentary"><input type="hidden" name="email" value="${escape(address)}">
    <button class="remove" name="action" value="remove" aria-label="Remove access for ${escape(address)}">Remove</button></form>
    </td></tr>`).join("");
  const pageButton = (cursor, label) => `<form method="post" action="/admin/downloads">
    <input type="hidden" name="q" value="${escape(query)}"><input type="hidden" name="state" value="${state}">
    <button name="cursor" value="${escape(cursor)}">${label}</button></form>`;
  const message = Object.hasOwn(NOTICE_TEXT, notice) ? NOTICE_TEXT[notice] : "";
  return adminPage("Office Resume dashboard", `
    <header><div><h1>Office Resume dashboard</h1><p class="muted">${escape(email)}</p></div>
    <div class="actions"><a class="button" href="/admin/accounts">Account lookup</a>
    <a class="button" href="/admin/billing-check">Stripe release check</a>
    <a class="button" href="/admin/tokens">Back-office tokens</a>
    <a class="button" href="/admin/installations">Version installs</a>
    <a class="button" href="/admin/incidents">Support incidents</a>
    <form method="post" action="/admin/sign-out"><button>Sign out</button></form></div></header>
    <dl class="counts" aria-label="All-time totals">
      <div class="card"><dt>Downloaded</dt><dd>${totals.downloaded}</dd>
        <small class="muted">${totals.website} website · ${totals.in_app} in-app</small></div>
      <div class="card"><dt>Installed</dt><dd>${totals.installed}</dd></div>
      <div class="card"><dt>Activated</dt><dd>${totals.activated}</dd></div>
    </dl>
    <section class="card" id="downloads">
      <h2>Downloads</h2>
      <form class="actions" method="post" action="/admin/downloads">
        <label>Email or download ID <input type="search" name="q" value="${escape(query)}" maxlength="254"></label>
        <label>Milestone <select name="state">${filterOptions}</select></label>
        <button class="primary">Filter</button><a class="button" href="/admin#downloads">Reset</a>
      </form>
      <div class="table-wrap"><table>
        <caption>Timestamps in UTC. Downloaded counts website installers and in-app update archives served.</caption>
        <thead><tr><th scope="col">Download ID</th><th scope="col">Source</th><th scope="col">Downloaded</th><th scope="col">Installed</th>
        <th scope="col">Activated</th><th scope="col">Verified email</th></tr></thead>
        <tbody>${downloadRows || '<tr><td colspan="6">No matching downloads.</td></tr>'}</tbody>
      </table></div>
      ${previous || next ? `<div class="navigation">
        ${previous ? pageButton(previous, "Previous") : ""}
        ${next ? pageButton(next, "Next") : ""}</div>` : ""}
    </section>
    <section class="card" id="complimentary">
      <h2>Complimentary access</h2>
      <p class="muted">The recipient must verify this email in the app. Existing paid subscriptions continue until canceled.</p>
      ${message ? `<p class="notice" role="status">${message}</p>` : ""}
      <form class="actions" method="post" action="/admin/complimentary">
        <label>Email address <input type="email" name="email" autocomplete="off" maxlength="254" required></label>
        <button class="primary" name="action" value="grant">Grant access</button>
      </form>
      <div class="table-wrap"><table><caption>Emails with complimentary access</caption>
        <thead><tr><th scope="col">Email</th><th scope="col">Access</th></tr></thead>
        <tbody>${grantRows || '<tr><td colspan="2">No complimentary accounts.</td></tr>'}</tbody>
      </table></div>
    </section>`, false);
}

export function accountsPage({ account, email, notice }, escape) {
  const sessions = account?.sessions.map(session =>
    `<li>Signed in ${utcTime(session.created_at)} · expires ${utcTime(session.expires_at)}</li>`).join("");
  const checkouts = account?.checkouts.map(checkout => `<tr>
    <td><code>${escape(checkout.id)}</code></td>
    <td>${escape(checkout.plan ?? "—")}</td>
    <td>${escape(checkout.license_revoked_at != null ? "Revoked" : checkout.subscription_status ?? checkout.state)}</td>
    <td>${utcTime(checkout.paid_at)}</td><td>${utcTime(checkout.updates_until)}</td>
    <td>${checkout.refunded_cents}¢${checkout.dispute_status ? " · " + escape(checkout.dispute_status) : ""}</td>
    <td><form method="post" action="/admin/accounts/recheck">
      <input type="hidden" name="account" value="${escape(account.id)}">
      <button name="checkout" value="${escape(checkout.id)}">${checkout.plan === "lifetime" ? "Recheck in Stripe" : "Recheck subscription in Stripe"}</button>
    </form></td></tr>`).join("");
  return adminPage("Account lookup", `<header><h1>Account lookup</h1><a href="/admin">Dashboard</a></header>
    <form class="actions card" method="post" action="/admin/accounts">
      <label>Account email <input type="email" name="email" value="${escape(email)}" required maxlength="254"></label>
      <button>Look up account</button>
    </form>
    ${notice ? `<p role="status">${escape(notice)}</p>` : ""}
    ${account ? `<section class="card"><h2>${escape(account.email)}</h2>
      <dl>
        <dt>Current access</dt><dd>${escape(account.access)}</dd>
        <dt>Email verified</dt><dd>${utcTime(account.email_verified_at)}</dd>
        <dt>Trial ends</dt><dd>${utcTime(account.trial_ends_at)}</dd>
        <dt>Subscription</dt><dd>${account.plan ? escape(account.plan + " · " + account.status) : "—"}</dd>
        <dt>Subscription period ends</dt><dd>${utcTime(account.period_ends_at)}</dd>
        <dt>Last Stripe subscription sync</dt><dd>${utcTime(account.stripe_synced_at)}</dd>
        <dt>Lifetime updates through</dt><dd>${utcTime(account.updates_until)}</dd>
      </dl>
      <form method="post" action="/admin/accounts/deletion-preview">
        <button name="account" value="${escape(account.id)}">Preview account deletion</button>
      </form>
      <h3>Active app sessions</h3>
      ${sessions ? `<ul>${sessions}</ul>
        <form class="actions" method="post" action="/admin/accounts/sign-out">
          <input type="hidden" name="account" value="${escape(account.id)}">
          <label><input type="checkbox" name="confirm" value="yes" required> Confirm sign-out on all Macs</label>
          <button class="remove">Sign out all Macs</button>
        </form>` : "<p>No active app sessions.</p>"}
      <h3>Recent Stripe checkouts</h3>
      ${checkouts ? `<div class="table-wrap"><table><thead><tr><th>Checkout</th><th>Plan</th><th>Status</th>
        <th>Paid</th><th>Updates through</th><th>Refunds and disputes</th><th>Action</th>
        </tr></thead><tbody>${checkouts}</tbody></table></div>` : "<p>No Stripe checkouts.</p>"}
    </section>` : ""}`, false);
}

export function billingCheckPage(checks, escape) {
  const rows = checks?.map(check => `<tr><td>${escape(check.name)}</td>
    <td>${check.ok ? "Pass" : "Fail"}</td><td>${escape(check.detail)}</td></tr>`).join("");
  return adminPage("Stripe release check", `<header><h1>Stripe release check</h1><a href="/admin">Dashboard</a></header>
    <section class="card">
      <p>Verify prices, coupons, and read permissions using this Worker’s Stripe key.</p>
      <form method="post" action="/admin/billing-check"><button class="primary">Run read-only check</button></form>
      ${rows ? `<div class="table-wrap"><table><thead><tr><th>Check</th><th>Result</th>
        <th>Details</th></tr></thead><tbody>${rows}</tbody></table></div>` : ""}
    </section>`, false);
}

export function deletionPreviewPage(preview, escape) {
  const header = '<header><h1>Account deletion preview</h1><a href="/admin/accounts">Account lookup</a></header>';
  if (!preview) return adminPage("Account deletion preview", header + '<p>Account not found.</p>', false);
  const items = [
    ["App and admin sessions", preview.sessions, "Revoke"],
    ["Pending sign-in challenges", preview.challenges, "Remove"],
    ["Paid checkout receipts", preview.receipts, "Preserve receipt and license history"],
    ["Open checkouts", preview.pending_checkouts, "Resolve in Stripe first"],
    ["Unused, expired, or canceled checkouts", preview.unused_checkouts, "Review for removal"],
    ["Stripe subscriptions", preview.subscriptions, "Review billing and access before closing"],
    ["Download records", preview.downloads, "Remove account association"],
    ["Installation records", preview.installations, "Remove account association"],
    ["Support incidents", preview.incidents, "Remove account association"],
    ["Stored incident logs", preview.incident_logs, "Review for removal"],
    ["Records to check in Notion", preview.notion_pages, "Review copies and remove personal information"],
  ];
  return adminPage("Account deletion preview", header + `<section class="card">
    <h2>${escape(preview.email)}</h2>
    <p>This preview reads the records. Verify the requester's identity before changing account data.</p>
    ${preview.is_admin ? '<p><strong>Administrator account.</strong> Arrange another authorized administrator before processing deletion.</p>' : ""}
    <div class="table-wrap"><table><thead><tr><th>Records</th><th>Count</th><th>Operator step</th></tr></thead>
      <tbody>${items.map(([label, count, step]) => `<tr><td>${label}</td><td>${count}</td><td>${step}</td></tr>`).join("")}</tbody>
    </table></div>
    <p>Search Stripe and Notion for any unlinked records before closing the request.</p>
  </section>`, false);
}

export function incidentsPage({ rows, previous, next }, escape) {
  const entries = rows.map(row => `<tr><td><a href="/admin/incidents/${escape(row.id)}"><code>${escape(row.id)}</code></a></td>
    <td>${utcTime(row.received_at)}</td><td>${escape(row.app_version)} (${escape(row.build ?? "—")})</td>
    <td>${escape(row.account_email ?? "Signed out")}</td><td>${row.resolved_at === null ? "Open" : "Resolved"}</td></tr>`).join("");
  return adminPage("Support incidents", `<header><h1>Support incidents</h1><a href="/admin">Dashboard</a></header>
    <section class="card"><div class="table-wrap"><table><caption>Timestamps in UTC</caption>
    <thead><tr><th scope="col">Incident ID</th><th scope="col">Received</th><th scope="col">App version</th>
    <th scope="col">Verified account</th><th scope="col">Status</th></tr></thead>
    <tbody>${entries || '<tr><td colspan="5">No reports yet.</td></tr>'}</tbody></table></div>
    <nav class="navigation" aria-label="Incident pages">
    ${previous ? `<a href="/admin/incidents?cursor=${encodeURIComponent(previous)}">Previous</a>` : ""}
    ${next ? `<a href="/admin/incidents?cursor=${encodeURIComponent(next)}">Next</a>` : ""}</nav></section>`, false);
}

export function incidentPage(row, escape) {
  const path = `/admin/incidents/${escape(row.id)}`;
  return adminPage("Support incident", `<p><a href="/admin/incidents">All support incidents</a></p>
    <p><code>${escape(row.id)}</code></p>
    <p>Received ${utcTime(row.received_at)} UTC<br>Office Resume ${escape(row.app_version)} (build ${escape(row.build ?? "—")})<br>
    ${escape(row.account_email ?? "Submitted while signed out")}</p>
    <p>${row.resolved_at === null ? "Open" : `Resolved ${utcTime(row.resolved_at)} UTC`}</p>
    ${row.log_available ? `<p><a class="button primary" href="${path}/log.txt">Download log.txt</a></p>` : "<p>The diagnostic log has expired.</p>"}
    ${row.resolved_at === null ? `<form method="post" action="${path}/resolve"><button>Mark resolved</button></form>` : ""}`);
}

export function installationsPage({ total, rows, query, previous, next }, escape) {
  const items = rows.map(row => `<tr><td>${escape(row.email)}</td><td>${escape(row.build)}</td>
    <td>${utcTime(row.recorded_at)}</td><td><code>${escape(row.installation_id)}</code></td></tr>`).join("");
  return adminPage("Version installs", `
    <header><h1>Version installs</h1><a class="button" href="/admin">Dashboard</a></header>
    <section class="card">
      <form class="actions" method="post">
        <label>Email or installation ID <input type="search" name="q" value="${escape(query)}" maxlength="254"></label>
        <button class="primary">Filter</button><a class="button" href="/admin/installations">Reset</a>
      </form>
      <div class="table-wrap"><table>
        <caption>${escape(total)} matching installs. Each build counts once per app installation.</caption>
        <thead><tr><th scope="col">Verified email</th><th scope="col">Build</th>
        <th scope="col">Recorded (UTC)</th><th scope="col">Installation ID</th></tr></thead>
        <tbody>${items || '<tr><td colspan="4">No matching installs.</td></tr>'}</tbody>
      </table></div>
      ${previous || next ? `<form class="navigation" method="post">
        <input type="hidden" name="q" value="${escape(query)}">
        ${previous ? `<button name="cursor" value="${escape(previous)}">Previous</button>` : ""}
        ${next ? `<button name="cursor" value="${escape(next)}">Next</button>` : ""}</form>` : ""}
    </section>`, false);
}
