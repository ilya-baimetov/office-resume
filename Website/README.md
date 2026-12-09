# Office Resume website and billing

The Cloudflare Worker serves the existing website and its `/api` routes. The macOS app authenticates against those routes. The first verified sign-in starts one 15-day trial per account. D1 stores accounts, sign-in credentials, billing state, and reporting data. Access ends at the recorded timestamp. Choosing a paid plan opens Stripe Checkout. The app checks its current access at launch and every 15 minutes while running. Trial, subscription and complimentary access cache for up to 24 hours, bounded by the access expiry. A verified lifetime license keeps eligible builds usable offline indefinitely.

## Production configuration

| Setting | Purpose |
| --- | --- |
| `STRIPE_LAUNCH_PRICE_MONTHLY/YEARLY/LIFETIME` | Three separate settings for the current USD plan price IDs. |
| `STRIPE_LAUNCH_COUPON_MONTHLY/YEARLY/LIFETIME` | Corresponding Stripe coupons, capped at 100 redemptions each. Monthly repeats for 12 months. Annual and lifetime apply once. |
| `STRIPE_SECRET_KEY` | Server-only credential for Checkout creation, retrieval and expiry, billing portal sessions, and coupon, Checkout line item and subscription reads |
| `STRIPE_WEBHOOK_SECRET` | Signing secret for the live `/api/webhooks/stripe` endpoint |
| `STRIPE_PORTAL_CONFIGURATION` | Office Resume's Customer Portal configuration |
| `STRIPE_BILLING_RETURN_URL` | Website customers return to after using the Stripe portal. Defined in `wrangler.jsonc`. |
| `RESEND_API_KEY` | Cloudflare Worker secret for a Resend sending-only key restricted to `notify.officeresume.com` |
| `RESEND_FROM_EMAIL` | Sign-in sender on the verified Resend domain. Defined in `wrangler.jsonc`. |
| `ADMIN_GOOGLE_CLIENT_ID`, `ADMIN_GOOGLE_CLIENT_SECRET` | Google web OAuth credentials for dashboard sign-in. Keep the client secret in Cloudflare. |

### Production D1

The production `ENTITLEMENTS_DB` binding points to `office-resume-entitlements-v2`. The `staging` Preview binds `ENTITLEMENTS_DB` to `office-resume-entitlements-staging`. The production cron uses its `STAGING_DB` binding to clear expired staging challenges, sessions, limits, and draft checkouts.

When provisioning a replacement database, set the new binding name and UUID first. Apply the baseline with `npx wrangler d1 migrations apply office-resume-entitlements-v2 --remote --config Website/wrangler.jsonc`, substituting the new database name. It creates nine empty application tables. Seed the verified owner email with the existing perpetual complimentary grant.

```sql
INSERT INTO accounts (email, created_at, is_admin, complimentary_enabled, complimentary_version)
VALUES (lower(trim('OWNER_EMAIL')), unixepoch() * 1000, 1, 1, 1);
```

After seeding, verify that `accounts` contains only the owner with empty trial timestamps and that the other application tables are empty. Sign in again after cutover to create fresh sessions. D1 is the only app storage binding.

Run `python3 scripts/publish-release.py --migrate-d1 staging` and verify the staging Worker before running the same command with `production`. The command checks the migration history and foreign keys, records a Time Travel bookmark before applying pending SQL, and checks the result. `--check-d1` checks both databases without writing. Practice restoration on a disposable D1 database with representative data before relying on a production bookmark. [D1 Time Travel](https://developers.cloudflare.com/d1/reference/time-travel/)

### Stripe webhook

Keep the existing prices, coupons, and webhook signing secret. The existing snapshot endpoint is `/api/webhooks/stripe`. Configure it for:

- `checkout.session.completed`, `checkout.session.expired`, `checkout.session.async_payment_succeeded`, and `checkout.session.async_payment_failed`.
- `customer.subscription.created`, `customer.subscription.updated`, and `customer.subscription.deleted`.
- `charge.refunded`, `charge.dispute.created`, `charge.dispute.updated`, and `charge.dispute.closed`.

The last group records payment adjustments and revokes online lifetime access after a full refund or lost dispute. Customer Portal plan switching is optional. If enabled, allow the supported recurring prices. [Stripe webhook setup](https://docs.stripe.com/webhooks), [Stripe Customer Portal](https://docs.stripe.com/customer-management/configure-portal)

The production cron also refreshes active subscriptions from Stripe at their recorded renewal boundary. If Stripe has yet to advance the billing period, D1 schedules another lookup. Staging receives Stripe test webhooks and temporary-record cleanup.

### Operational logs

Workers Logs records structured billing and sync failures and overdue work. Search by the `operation` field. Automatic request logs and traces are disabled, and the messages exclude sign-in URLs, credentials, and report contents. Usage shares the account's Workers Logs allowance. [Cloudflare Observability pricing](https://developers.cloudflare.com/observability/pricing/)

For sign-in mail, filter by `operation = resend.sign_in`. An `operation_failed` entry shows the provider HTTP status or transport error class. An `email_accepted` entry includes the Resend message ID. Look that ID up in the Resend email dashboard to check delivery, suppression, or bounce status. [Resend sending dashboard](https://resend.com/docs/dashboard/emails/introduction)

For access changes, filter by `event = admin_action`. Successful complimentary changes, account-wide sign-outs, and completed receipt rechecks show the operation, opaque account IDs and outcome. Changes initiated from the Notion roster identify Notion as the actor.

The Mac app signs out locally and sends `POST /api/auth/sign-out` with the session being revoked. The endpoint accepts repeated requests and revokes only that Mac's app session. Server-side revocation requires the app to reach the backend.

Verify `notify.officeresume.com` for sending in Resend and leave click tracking off for sign-in links. Add the required sending records to the subdomain and its return path. [Resend domain verification](https://resend.com/docs/dashboard/domains/introduction)

Run `npm test --prefix Website` to test the Worker. Deploy the named Preview with `npx wrangler preview --config Website/wrangler.jsonc --name staging --ignore-base-config`. Use its separate Stripe sandbox and D1 database to verify sign-in, Checkout, and the resulting entitlement. The Preview has its own Resend and Stripe secrets.

Run **Stripe release check** from the admin dashboard before promoting a Worker from staging and again after updating production or rotating its Stripe key. It uses the deployed credential to read the catalog and probe Checkout Sessions, subscriptions, PaymentIntents with latest-charge expansion, and disputes. The staging purchase smoke test verifies operations that write to Stripe.

Run `python3 scripts/publish-release.py --build --deploy` from a release checkout with the signing credentials configured. Omit `--build` to use an existing signed package, or pass its directory with `--artifacts`. The command checks the D1 binding, verifies the notarized DMG and Sparkle signatures, preserves earlier public archives even in a fresh checkout, deploys the Worker and assets together, and compares the live files byte for byte. Run without flags for preflight or with `--verify-live` to check an already published release. The command uses macOS signing tools and OpenSSL with Ed25519 support. [Cloudflare deployments](https://developers.cloudflare.com/workers/versions-and-deployments/)

Public packaging runs the headless Mac and website regression tests before signing. Publishing existing artifacts runs the same gate before uploading. Run `python3 scripts/publish-release.py --check-tests` to run it without signing, production access or live Office fixtures.

The website suite includes a smoke test of the real Worker with a fresh local D1 database and simulated Resend and Stripe responses. Install the pinned test dependencies with `npm ci --prefix Website` before running the suite directly.

Increase `CFBundleVersion` for each public Mac release. Keep the earlier signed appcast entries and ZIPs available so lifetime buyers can install their newest eligible build.

## Download attribution

The Worker issues a fresh download ID in the redirect URL. Each ID counts once when a full DMG response is served. The bytes and `OfficeResume.dmg` filename are the same for every download.

On macOS, Setup reads the ID from the browser's download-source metadata, keeps it temporarily under `~/.OfficeResume`, and reports installation after Setup succeeds. The first app sign-in with that ID links the download to the verified account. The app clears the local ID after the server confirms the link. Downloads without source metadata still install and sign in, and their reports can remain unmatched. A served response does not confirm the browser received every byte.

In the Cloudflare D1 console for `office-resume-entitlements-v2`, run these queries:

```sql
SELECT count(*) AS downloaded, count(installed_at) AS installed,
       count(activated_at) AS activated FROM downloads;
SELECT d.id, datetime(d.downloaded_at / 1000, 'unixepoch') AS downloaded_utc,
       datetime(d.installed_at / 1000, 'unixepoch') AS installed_utc,
       datetime(d.activated_at / 1000, 'unixepoch') AS activated_utc, a.email
FROM downloads d LEFT JOIN accounts a ON a.id = d.account_id ORDER BY d.downloaded_at DESC;
```

## Dashboard

See the [D1 design](D1-schema.md) for table keys, ownership, checkout eligibility and dashboard relationships. Complimentary access is perpetual until an administrator resets it.

Open [officeresume.com/admin](https://officeresume.com/admin) and sign in with Google. The dashboard shows downloads, installations, and activations. Filter by milestone or search for an email or download ID.

Use **Complimentary access** to grant or remove free product access. The recipient verifies their email through the app's regular sign-in. A complimentary grant leaves existing Stripe subscriptions in place. When a grant is removed, the app falls back to the account's trial or paid access when it next checks the server.

`accounts.is_admin` grants dashboard eligibility. Google sign-in issues an admin session. The Google OAuth client uses `https://officeresume.com/admin/google/callback` and requests the `openid email` scopes. Add authorized dashboard administrators to Google Auth Platform's test audience while the project is in testing mode.

Use **Account lookup** to inspect access and active app sessions by email or revoke all app sessions for an account. **Recheck in Stripe** re-reads a lifetime checkout, its successful charge and disputes. Use it when a refund or dispute event was missed or a D1 restore rolled back a bound checkout or receipt. Stripe API keys used for billing need read access to PaymentIntents, charges and disputes.

For an account-deletion request, verify the requester's identity and open **Preview account deletion** in Account lookup. Use the inventory to plan session revocation, diagnostic log removal, and detachment of analytics and support data. For paid accounts, review active subscriptions, open Checkout Sessions, and lifetime entitlements before touching the account. Keep the billing history and check Stripe and Notion for copies that lack a current D1 link. The preview is read-only.

The installed app reports each observed build with a random installation ID and its existing account session. Each installation and build pair counts once and belongs to the verified email on its first report. A returning customer can link a fresh DMG download or in-app update to the same verified account after installation. A release before 0.4.4 can download an update that counts in **Downloads**, though the older app does not carry its download ID across the relaunch.

## Notion reporting

The Cloudflare Worker sends a JSON `records.changed` event after it commits changes to reporting data. Change the encrypted `REPORTING_WEBHOOK_URL` and `REPORTING_WEBHOOK_TOKEN` bindings to use a different HTTPS receiver. The receiver gets an event ID, time, format version and affected table names. It can read the current report from `GET /api/reporting/snapshot` with `Authorization: Bearer <REPORTING_READ_TOKEN>`. The Worker never follows webhook redirects. Failed deliveries are logged and leave the D1 change committed.

Deploy the [Notion reporting Worker](notion-reports/) with `ntn workers deploy`. Its webhook refreshes the views affected by each change, using complete snapshots of those views. The five-minute schedule reads all views, reconciles missed changes and deletions, and applies Free Users roster changes. Configure the encrypted `REPORTING_ORIGIN`, `REPORTING_READ_TOKEN`, `REPORTING_WEBHOOK_TOKEN` and `REPORTING_NOTION_TOKEN` settings. Scope the Notion connection to the private OfficeResume page. Set `REPORTING_USERS`, `REPORTING_DOWNLOADS`, `REPORTING_INSTALLS` and `REPORTING_INCIDENTS` to the existing data source IDs. Set `REPORTING_HOME_PAGE` and `REPORTING_FUNNEL_PAGE` to the dashboard and **Funnels** page IDs. Notion creates a separate sync status database. Use separate tokens and Notion databases in staging, and verify webhook delivery and a scheduled pull before switching production.

The Notion run acquires a short D1 lease when requesting a snapshot so a webhook and scheduled pull cannot write overlapping snapshots. During this request the Cloudflare Worker also processes the existing **Free Users** roster using its scoped `NOTION_SYNC_TOKEN` secret. Add an email as a new Free Users row to grant complimentary access, or move that same row to Trash to revoke it. The recipient still verifies their email. `NOTION_FREE_USERS_ACCEPT_AFTER` keeps pre-cutover rows from becoming new grant requests.

## Support incidents

**Send Report** submits a bounded, structured version of the preview to `/api/support/incidents`. The incident row holds the log and, for a valid signed-in session, the verified account ID. Signed-out submissions are allowed and rate-limited. The same incident ID is reused on retry.

The **Incidents** Notion database mirrors incident metadata. The **incident** link opens the details, and **log** retrieves the text export. Both require dashboard sign-in. Use the [support queue](https://officeresume.com/admin/incidents) to mark incidents resolved. The Cloudflare Worker removes expired log contents, and the next reporting refresh clears the direct download link. The exported text leaves out the account email.

### D1 backup export

Run `python3 scripts/backup-d1.py production --directory <private-backup-directory>` with the project dependencies installed and Wrangler authenticated for D1 Write. Staging is also supported. The script stores a compressed daily export in a directory accessible only to your user. If the connected Cloudflare API supplies the export URL, pass it through standard input with `--download-url-stdin`. Keep presigned export URLs out of logs.

For a restore drill, decompress into a temporary local database and run SQLite integrity and foreign-key checks. Cloudflare retains point-in-time recovery separately. [D1 export API](https://developers.cloudflare.com/api/d1/methods/export/) · [D1 Time Travel](https://developers.cloudflare.com/d1/reference/time-travel/)
