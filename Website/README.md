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

The production `ENTITLEMENTS_DB` binding points to `office-resume-entitlements-v2`. Temporary Stripe test Previews bind `ENTITLEMENTS_DB` to the separate `office-resume-entitlements-staging` test database. Production has no connection to the test database.

When provisioning a replacement database, set the new binding name and UUID first. Apply the baseline with `npx wrangler d1 migrations apply office-resume-entitlements-v2 --remote --config Website/wrangler.jsonc`, substituting the new database name. It creates nine empty application tables. Seed the verified owner email with the existing perpetual complimentary grant.

```sql
INSERT INTO accounts (email, created_at, is_admin, complimentary_enabled, complimentary_version)
VALUES (lower(trim('OWNER_EMAIL')), unixepoch() * 1000, 1, 1, 1);
```

After seeding, verify that `accounts` contains only the owner with empty trial timestamps and that the other application tables are empty. Sign in again after cutover to create fresh sessions. D1 is the only app storage binding.

Production migrations use the manual GitHub deployment workflow. It checks migration history and foreign keys, records a Time Travel bookmark before applying pending SQL, and checks the result. `python3 scripts/publish-release.py --check-d1` checks production without writing. Practice restoration on a disposable D1 database with representative data before relying on a production bookmark. [D1 Time Travel](https://developers.cloudflare.com/d1/reference/time-travel/)

### Stripe webhook

Keep the existing prices, coupons, and webhook signing secret. The existing snapshot endpoint is `/api/webhooks/stripe`. Configure it for:

- `checkout.session.completed`, `checkout.session.expired`, `checkout.session.async_payment_succeeded`, and `checkout.session.async_payment_failed`.
- `customer.subscription.created`, `customer.subscription.updated`, and `customer.subscription.deleted`.
- `charge.refunded`, `charge.dispute.created`, `charge.dispute.updated`, and `charge.dispute.closed`.

The last group records payment adjustments and revokes online lifetime access after a full refund or lost dispute. Customer Portal plan switching is optional. If enabled, allow the supported recurring prices. [Stripe webhook setup](https://docs.stripe.com/webhooks), [Stripe Customer Portal](https://docs.stripe.com/customer-management/configure-portal)

The production cron also refreshes active subscriptions from Stripe at their recorded renewal boundary. If Stripe has yet to advance the billing period, D1 schedules another lookup.

### Operational logs

Workers Logs records structured billing and sync failures and overdue work. Search by the `operation` field. Automatic request logs and traces are disabled, and the messages exclude sign-in URLs, credentials, and report contents. Usage shares the account's Workers Logs allowance. [Cloudflare Observability pricing](https://developers.cloudflare.com/observability/pricing/)

For sign-in mail, filter by `operation = resend.sign_in`. An `operation_failed` entry shows the provider HTTP status or transport error class. An `email_accepted` entry includes the Resend message ID. Look that ID up in the Resend email dashboard to check delivery, suppression, or bounce status. [Resend sending dashboard](https://resend.com/docs/dashboard/emails/introduction)

For access changes, filter by `event = admin_action`. Successful complimentary changes, account-wide sign-outs, and completed receipt rechecks show the operation, opaque account IDs and outcome.

The Mac app signs out locally and sends `POST /api/auth/sign-out` with the session being revoked. The endpoint accepts repeated requests and revokes only that Mac's app session. Server-side revocation requires the app to reach the backend.

Verify `notify.officeresume.com` for sending in Resend and leave click tracking off for sign-in links. Add the required sending records to the subdomain and its return path. [Resend domain verification](https://resend.com/docs/dashboard/domains/introduction)

Run `npm test --prefix Website` for the Worker tests. Run **Stripe release check** from the production admin console after a billing release or Stripe key rotation to verify catalog and read permissions.

### End-to-end Stripe tests

Use a temporary Cloudflare Preview when you need to verify the full checkout, webhook, and entitlement flow. Choose the name and URL before registering the webhook.

```sh
preview="stripe-e2e-$(date -u +%Y%m%d%H%M%S)"
origin="https://$preview.previews.officeresume.com"
```

In the Stripe sandbox, register `$origin/api/webhooks/stripe` for the events you are testing. Store `STRIPE_SECRET_KEY` (a test key), the endpoint's `STRIPE_WEBHOOK_SECRET`, and the send-only `RESEND_API_KEY` in a private secrets file outside the repository. Set `office_stripe_preview_secrets` to that file's path.

```sh
npm ci --prefix Website
npm ci --prefix Website/backoffice
npm run build --prefix Website
python3 scripts/publish-release.py --migrate-d1 stripe-test

./Website/node_modules/.bin/wrangler preview --config Website/wrangler.jsonc \
  --name "$preview" --ignore-base-config --secrets-file "$office_stripe_preview_secrets" \
  --var "SITE_ORIGIN:$origin" --var "STRIPE_BILLING_RETURN_URL:$origin/"
```

Sign in through the app email flow with the owner account in the test database. Complete a test Checkout and verify the signed webhook and resulting app access. The preview accepts only test-mode Stripe keys and events, and has no admin console. Remove the sandbox webhook and the temporary Preview when done.

```sh
./Website/node_modules/.bin/wrangler preview delete --config Website/wrangler.jsonc --name "$preview"
```

Keep the test database and sandbox catalog for later runs. [Cloudflare Previews](https://developers.cloudflare.com/workers/previews/get-started/) · [Stripe testing](https://docs.stripe.com/testing)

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

## Back-office operations

See the [D1 design](D1-schema.md) for table keys, ownership, checkout eligibility and dashboard relationships. Complimentary access is perpetual until an administrator resets it.

Open the [Office Resume admin console](https://officeresume.com/admin) and sign in with Google. The Overview shows downloads, installations, and activations. Use the sidebar to review records.

Use **Free Users** to grant or remove complimentary access. The recipient verifies their email through the app's regular sign-in. A complimentary grant leaves existing Stripe subscriptions in place. When a grant is removed, the app falls back to the account's trial or paid access when it next checks the server.

`accounts.is_admin` grants dashboard eligibility. Google sign-in issues an admin session. The Google OAuth client uses `https://officeresume.com/admin/google/callback` and requests the `openid email` scopes. Add authorized dashboard administrators to Google Auth Platform's test audience while the project is in testing mode.

Search by email in **Accounts**, then open **Details** to inspect access, app sessions, and Stripe receipts. The Accounts list can revoke all app sessions for an account. **Recheck in Stripe** re-reads a subscription or a lifetime checkout, including the successful charge and disputes for a lifetime payment. Use it when a refund or dispute event was missed or a D1 restore rolled back a bound checkout or receipt. Stripe API keys used for billing need read access to PaymentIntents, charges and disputes.

For an account-deletion request, verify the requester's identity and open **Preview account deletion** from the account’s details. Use the inventory to plan session revocation, diagnostic log removal, and detachment of analytics and support data. For paid accounts, review active subscriptions, open Checkout Sessions, and lifetime entitlements before touching the account. Keep the billing history and check Stripe for billing records that lack a current D1 link. The preview is read-only.

The installed app reports each observed build with a random installation ID and its existing account session. Each installation and build pair counts once and belongs to the verified email on its first report. A returning customer can link a fresh DMG download or in-app update to the same verified account after installation. A release before 0.4.4 can download an update that counts in **Downloads**, though the older app does not carry its download ID across the relaunch.

## Web back office

The Worker serves the sole admin console on production (`https://officeresume.com/admin/`). Google sign-in returns through `/admin/google/callback`. The console reads metrics and records through the cookie-authenticated `/admin/v1` API. Complimentary access, account-wide app sign-out and incident resolution use named commands. The Checkouts and Subscriptions pages link to the read-only Stripe release check.

The API requires same-origin writes and an `Idempotency-Key` for each command request. D1 guards check expected values in the same transaction as the change, audit and replay result.

The [shared admin console standard](../docs/admin-console-standard.md) governs the layout and tokens. The local shadcn button maps primary and destructive states to the brand palette.

Install dependencies in `Website/` and `Website/backoffice/`. Run `npm test --prefix Website`, `npm test --prefix Website/backoffice`, and `npm run build --prefix Website`. The build combines the public site with the panel in `Website/dist/`.

The deployment workflow classifies changes against the last verified production commit. Public site pages and assets, read projections, and safe panel changes deploy automatically after CI passes on `main`. Changes to the public site's response headers or launch-offer script, authentication, billing, entitlements, D1 migrations, and deployment configuration require a manual run on a green current `main`. The workflow reuses and verifies the signed Mac assets, smoke-tests production, and updates the live tag after verification. Keep the scoped Cloudflare credential in the GitHub `office-resume-production` environment.

## Support incidents

**Send Report** submits a bounded, structured version of the preview to `/api/support/incidents`. The incident row holds the log and, for a valid signed-in session, the verified account ID. Signed-out submissions are allowed and rate-limited. The same incident ID is reused on retry.

The back office **Incidents** list displays status and opens an incident’s details. The detail screen provides the text export while the diagnostic log is available. The Worker removes expired log contents. The exported text leaves out the account email.

### D1 backup export

Run `python3 scripts/backup-d1.py production --directory <private-backup-directory>` with the project dependencies installed and Wrangler authenticated for D1 Write. The script stores a compressed daily export in a directory accessible only to your user. If the connected Cloudflare API supplies the export URL, pass it through standard input with `--download-url-stdin`. Keep presigned export URLs out of logs.

For a restore drill, decompress into a temporary local database and run SQLite integrity and foreign-key checks. Cloudflare retains point-in-time recovery separately. [D1 export API](https://developers.cloudflare.com/api/d1/methods/export/) · [D1 Time Travel](https://developers.cloudflare.com/d1/reference/time-travel/)
