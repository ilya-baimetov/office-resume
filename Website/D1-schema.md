# Office Resume database
Cloudflare D1 database `office-resume-entitlements`. Checked against the deployed SQLite catalog on December 7, 2026. There are 14 application tables. This release adds one, `launch_checkouts`. Cloudflare's internal `_cf_KV` table is excluded.

## Entities and relationships
A verified email identifies a person across these records. “Account” below is a logical identity, with no separate users table. Notion Users is a reporting view assembled by the Worker. The lines show application relationships; they do not imply foreign-key constraints.
```mermaid
erDiagram
    ACCOUNT ||--o| TRIALS : starts
    ACCOUNT ||--o| COMPLIMENTARY_ACCESS : receives
    ACCOUNT ||--o{ LAUNCH_CHECKOUTS : purchases
    ACCOUNT ||--o| SUBSCRIPTIONS : holds
    ACCOUNT o|--o{ DOWNLOADS : activates
    ACCOUNT ||--o{ APP_INSTALLATIONS : installs
    ACCOUNT o|--o{ INCIDENTS : reports
    BILLING_ENTRIES ||--o| LAUNCH_CHECKOUTS : opens
```

| Table | One row represents | Key | Purpose |
|---|---|---|---|
| trials | A verified email's first trial | email | Start the 30-day clock once, including across reinstalls. |
| complimentary_access | An administrator's grant decision | email | Enabled with no expiry means perpetual until revoked. An expiry supports invited free years. An explicit revocation overrides the legacy allowlist. |
| launch_checkouts | One checkout attempt for any of the three offers | entry_token | Holds a discount while Stripe Checkout is open. A verified payment records the paid amount and counts toward the chosen plan's 100. A paid lifetime row also stores the last eligible release date. |
| subscriptions | Latest recurring access state for one email | email | Monthly or annual plan, Stripe customer, status and paid-through date. Stripe maintains individual invoices. |
| downloads | A website or updater download | id | Tracks download, install and activation milestones. Email can start empty. |
| app_installations | One build installed on one installation | installation_id + build | Links a verified email to version history. Repeated reports for the same build are idempotent. |
| incidents | A support incident and its optional previewed log | id | Tracks reporting account, build, status, resolution, log retention and Notion sync. |
| sessions | An authenticated app session | token | Authorizes entitlement and account requests. |
| device_logins | An in-progress email/device verification | token_hash | Binds an expiring sign-in to the requesting device's challenge. |
| magic_links | A legacy email sign-in link | token | Preserves the earlier verification flow. |
| login_limits | A rate-limit counter | key | Limits repeated sign-in attempts in a time bucket. |
| billing_entries | A short-lived handoff from the signed-in app to web billing | token | Maps checkout to the verified email before a Stripe session is created. |
| admin_accounts | A website administrator | email | Controls access to the administration interface. |
| admin_sessions | An administrator login session | token_hash | Keeps administrator authorization and expiry separate from customer sign-in. |

## Why one new table suffices
The offer definitions are three fixed prices in configuration. Stripe holds the price and coupon objects. D1 records the actual purchase and identifiers needed to reconcile Stripe notifications. Counting discounted paid rows grouped by plan supplies all three dashboard counters. Reserved rows also reduce availability while payment is pending. A uniqueness constraint on email prevents a customer claiming a second launch discount. The lifetime purchase date, update coverage, and checkout outcome stay on the same row.

The complimentary list and the paid ledger have different owners. Deleting a row from Free Users revokes the grant; it preserves any paid license, subscription or remaining trial. A one-year update cutoff limits eligible lifetime releases while preserving use of the last covered release. There is no automatic renewal charge for this license.

## Exact deployed schema
The following snapshot lists the production application tables. Indexes enforcing checkout eligibility are in [migration 0009](migrations/0009_launch_checkouts.sql). All timestamps are interpreted by the owning feature; numeric event times are epoch milliseconds and subscription coverage dates are ISO UTC strings.
```sql
CREATE TABLE admin_accounts (
  email TEXT PRIMARY KEY NOT NULL
);

CREATE TABLE admin_sessions (
  token_hash TEXT PRIMARY KEY NOT NULL,
  email TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);

CREATE TABLE app_installations (installation_id TEXT NOT NULL, build INTEGER NOT NULL, email TEXT NOT NULL, recorded_at INTEGER NOT NULL, notion_page_id TEXT, PRIMARY KEY (installation_id, build));

CREATE TABLE billing_entries (token TEXT PRIMARY KEY, email TEXT NOT NULL, expires_at INTEGER NOT NULL, used_at INTEGER);

CREATE TABLE complimentary_access (
  email TEXT PRIMARY KEY NOT NULL,
  enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
  changed_at INTEGER NOT NULL
, notion_page_id TEXT, notion_synced_at INTEGER, expires_at INTEGER);

CREATE TABLE device_logins (token_hash TEXT PRIMARY KEY, email TEXT NOT NULL, challenge TEXT NOT NULL, expires_at INTEGER NOT NULL, approved INTEGER NOT NULL DEFAULT 0);

CREATE TABLE downloads (
  id TEXT PRIMARY KEY NOT NULL,
  downloaded_at INTEGER NOT NULL,
  installed_at INTEGER,
  activated_at INTEGER,
  email TEXT
, source TEXT NOT NULL DEFAULT 'website' CHECK (source IN ('website', 'in_app')), notion_page_id TEXT, notion_dirty INTEGER NOT NULL DEFAULT 1);

CREATE TABLE incidents (
  id TEXT PRIMARY KEY,
  received_at INTEGER NOT NULL,
  account_email TEXT,
  app_version TEXT NOT NULL,
  build INTEGER,
  log_json TEXT CHECK (log_json IS NULL OR (json_valid(log_json) AND length(CAST(log_json AS BLOB)) <= 65536)),
  resolved_at INTEGER,
  log_expires_at INTEGER,
  notion_page_id TEXT,
  notion_dirty INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE launch_checkouts (
  entry_token TEXT PRIMARY KEY NOT NULL,
  email TEXT NOT NULL,
  plan TEXT NOT NULL CHECK (plan IN ('monthly', 'yearly', 'lifetime')),
  intro INTEGER NOT NULL CHECK (intro IN (0, 1)),
  state TEXT NOT NULL CHECK (state IN ('reserved', 'paid', 'expired')),
  price_id TEXT NOT NULL,
  amount_due INTEGER NOT NULL CHECK (amount_due > 0),
  stripe_session_id TEXT UNIQUE,
  stripe_subscription_id TEXT UNIQUE,
  expires_at INTEGER NOT NULL,
  paid_at INTEGER,
  updates_until TEXT
);

CREATE TABLE login_limits (key TEXT PRIMARY KEY, bucket INTEGER NOT NULL, requests INTEGER NOT NULL);

CREATE TABLE magic_links (token TEXT PRIMARY KEY, email TEXT NOT NULL, expires_at INTEGER NOT NULL);

CREATE TABLE sessions (token TEXT PRIMARY KEY, email TEXT NOT NULL, created_at INTEGER NOT NULL);

CREATE TABLE subscriptions (email TEXT PRIMARY KEY, status TEXT NOT NULL, plan TEXT NOT NULL, valid_until TEXT, trial_ends_at TEXT, customer_id TEXT);

CREATE TABLE trials (email TEXT PRIMARY KEY, started_at INTEGER NOT NULL);
```
