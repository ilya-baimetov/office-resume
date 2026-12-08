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

### Clean D1 cutover

Create a fresh D1 database, for example `office-resume-entitlements-v2`. Point `ENTITLEMENTS_DB` in `wrangler.jsonc` to its name and UUID before applying migrations or deploying the Worker. The existing binding in this checkout identifies the previous database. Keep the previous database available during the cutover.

Apply the new baseline with `npx wrangler d1 migrations apply office-resume-entitlements-v2 --remote --config Website/wrangler.jsonc` after updating the binding. It creates nine empty application tables. To find the owner values, read the sole admin and their active grant from the previous database with this read-only SQL:

```sql
SELECT a.email, COALESCE(c.enabled, 0) AS complimentary_enabled
FROM admin_accounts a LEFT JOIN complimentary_access c ON c.email = a.email
  AND (c.expires_at IS NULL OR c.expires_at > unixepoch() * 1000);
```

In the fresh database, seed only the owner. Set `complimentary_enabled` and `complimentary_version` to `1` for the existing owner grant.

```sql
INSERT INTO accounts (email, created_at, is_admin, complimentary_enabled, complimentary_version)
VALUES (lower(trim('OWNER_EMAIL')), unixepoch() * 1000, 1, 1, 1);
```

After seeding, verify that `accounts` contains only the owner with empty trial timestamps and that the other application tables are empty. Sign in again after cutover to create fresh sessions. D1 is the only app storage binding.

### Stripe webhook

Keep the existing prices, coupons, and webhook signing secret. The existing snapshot endpoint is `/api/webhooks/stripe`. Configure it for:

- `checkout.session.completed`, `checkout.session.expired`, `checkout.session.async_payment_succeeded`, and `checkout.session.async_payment_failed`.
- `customer.subscription.created`, `customer.subscription.updated`, and `customer.subscription.deleted`.
- `charge.refunded`, `charge.dispute.created`, `charge.dispute.updated`, and `charge.dispute.closed`.

The last group records payment adjustments and revokes online lifetime access after a full refund or lost dispute. Customer Portal plan switching is optional. If enabled, allow the supported recurring prices. [Stripe webhook setup](https://docs.stripe.com/webhooks), [Stripe Customer Portal](https://docs.stripe.com/customer-management/configure-portal)

Verify `notify.officeresume.com` for sending in Resend and leave click tracking off for sign-in links. Add the required sending records to the subdomain and its return path. [Resend domain verification](https://resend.com/docs/dashboard/domains/introduction)

Run `npm test --prefix Website` to test the Worker. Use a separate Stripe sandbox and isolated test storage to verify sign-in, Checkout, portal cancellation, and the resulting macOS access changes.

After `scripts/build-package.sh` passes notarization and Gatekeeper checks, place `.build/distribution/release/Office Resume.dmg` at `Website/site/downloads/Office-Resume.dmg`. Deploy it with the landing page's download link and verify that the downloaded file matches the local release. Cloudflare serves the disk image as a static asset. Keep the current signed disk image in the assets directory when deploying website updates. [Cloudflare static asset limits](https://developers.cloudflare.com/workers/platform/limits/#account-plan-limits)

Copy the signed `appcast.xml` and versioned ZIP from `.build/distribution/release/updates/` to `Website/site/updates/` in the same deployment. Keep earlier versioned archives and signed feed entries available so lifetime buyers can install the highest eligible version. Increase `CFBundleVersion` for each public release and publish each versioned ZIP under its own URL. Verify the live feed and both binaries against the release output.

## Download attribution

The Worker issues a fresh download ID in the redirect URL. Each ID counts once when a full DMG response is served. The bytes and `OfficeResume.dmg` filename are the same for every download.

On macOS, Setup reads the ID from the browser's download-source metadata, keeps it temporarily under `~/.OfficeResume`, and reports installation after Setup succeeds. The first app sign-in with that ID links the download to the verified account. The app clears the local ID after the server confirms the link. Downloads without source metadata still install and sign in, and their reports can remain unmatched. A served response does not confirm the browser received every byte.

In the Cloudflare D1 console for `office-resume-entitlements`, run these queries:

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

The installed app reports each observed build with a random installation ID and its existing account session. Each installation and build pair counts once and belongs to the verified email on its first report. A returning customer can link a fresh DMG download or in-app update to the same verified account after installation. A release before 0.4.4 can download an update that counts in **Downloads**, though the older app does not carry its download ID across the relaunch.

## Notion reporting

Store `NOTION_SYNC_TOKEN` as an encrypted Worker secret and scope the connection to the private OfficeResume page and its databases. The Worker mirrors Downloads, Version Installs, Users, Free Users, and Incidents from D1. Use the web dashboard to change complimentary access. The scheduled Worker mirrors the committed decision to Free Users. Dashboard totals are computed in D1 and can lead the row views during a backfill.

## Support incidents

**Send Report** submits a bounded, structured version of the preview to `/api/support/incidents`. The incident row holds the log and, for a valid signed-in session, the verified account ID. Signed-out submissions are allowed and rate-limited. The same incident ID is reused on retry.

The **Incidents** Notion database mirrors incident metadata. The **incident** link opens the details, and **log** retrieves the text export. Both require dashboard sign-in. Set `NOTION_INCIDENTS` to that database’s data source ID and grant the existing Notion connection access through the private OfficeResume page. Use the [support queue](https://officeresume.com/admin/incidents) to mark incidents resolved. The scheduled Worker removes log contents seven days after resolution and clears the direct download link on the next sync. The exported text leaves out the account email.
