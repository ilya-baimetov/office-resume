# Office Resume D1 schema

[The baseline SQL](migrations/0001_office_resume.sql) creates the core application tables below in an empty D1 database. The [deployment guide](README.md#clean-d1-cutover) covers seeding the owner and switching the Worker binding.

| Table | One row represents | Ownership and lifetime |
|---|---|---|
| `accounts` | One account with a unique normalized email, verified-email and trial timestamps, an admin flag, and a versioned complimentary flag | The first confirmed app sign-in sets the 15-day trial once. A complimentary grant stays active until reset. |
| `sessions` | An app or admin login credential, stored by hash | References its account. Deleting the account cascades to credentials. An admin session also requires current admin authorization. |
| `challenges` | A short-lived email confirmation and, for Mac sign-in, the initiating Mac's verifier hash | Links to the account on approval. The session insert and challenge deletion happen together. Expired challenges are swept. |
| `checkouts` | A pricing handoff, Stripe reservation, or purchase receipt | References its account. A canceled checkout can have one replacement within the same account. Checkout terms are snapshotted before Stripe creates a session. A paid lifetime record stores its update cutoff. |
| `subscriptions` | A Stripe subscription and its current status and price | Uses the Stripe subscription ID as its key and references the account and originating checkout. A composite foreign key enforces common ownership. |
| `limits` | A rate-limit window keyed by a scoped hash | Expiry indexed. Covers signed-out requests. |
| `downloads` | A website or updater download with installation and activation milestones | Attribution is optional. Account deletion clears the association. |
| `installations` | An observed build on one installation, keyed by installation ID and build | Account deletion clears the association. Counts are used for reporting. Accounts can use the app on multiple Macs. |
| `incidents` | A support incident and its optional diagnostic log | Attribution is optional. Account deletion clears the association. The payload expires 30 days after upload or seven days after resolution, whichever comes first. |

Application timestamps and durations use Unix epoch milliseconds, and price amounts use integer cents. Stripe identifiers and Notion page IDs identify objects in those systems. D1 foreign keys cover local relationships.

The [billing and audit migration](migrations/0004_billing_and_audit.sql) adds two operational tables. `stripe_events` records delivery IDs, completion, and attempts without storing event payloads. `admin_audit_log` stores action outcomes and internal IDs without copying email addresses or diagnostic logs.

## Access and payment invariants

- Sessions, billing records, and optional telemetry attribution use the account ID. An entitlement lookup reads the account and its billing records in one query.
- App and admin sessions carry separate scopes. The Worker uses the current D1 bindings for each invocation.
- A draft checkout carries a short-lived token hash. Stripe metadata carries the durable checkout ID. Active reservations and paid introductory purchases count against the launch allocation. The Stripe coupon is checked again when starting an introductory checkout.
- Stripe payment verification uses the stored currency, amounts, and price ID. A recurring receipt and its initial subscription state commit together. Subscription refreshes remain tied to the Stripe subscription ID when its price changes.
- Checkout and subscription recovery use retry timestamps on the affected rows. A full lifetime refund or a lost dispute revokes online access and keeps the receipt.
- D1 stores and enforces access. The Notion Free Users roster accepts explicit administrator grants and removals. The Notion Worker submits commands through the back-office API and reconciles the read-only views from the change feed.


## Back-office data

`0006_backoffice.sql` adds `events`, `outbox_state`, `tokens`, `consumers`, `idempotency`, and `guard`. Triggers append changes to events in the same transaction, using the existing record IDs. Related writes also enqueue an account refresh when they affect its projection. The cron removes events older than 30 days and records the purge floor atomically. A cursor behind the floor gets HTTP 410 and restarts at a snapshot.

`tokens` stores a bearer digest and its named scopes. `consumers` keeps a lease and state per token. `idempotency` saves the result of a command list in the same D1 batch as its changes and audit rows. A failed guard leaves all of them unapplied. The guard table has no persistent rows.
