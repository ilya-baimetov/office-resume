# Office Resume website and billing

The Cloudflare Worker serves the existing website and its `/api` routes. The macOS app authenticates against those routes. The first verified sign-in starts one 30-day trial per email. Trial creation uses D1 and doesn't call Stripe. Access ends at the recorded timestamp. Choosing a paid plan opens Stripe Checkout. The app checks its current access at launch and every 15 minutes while running. Trial, subscription and complimentary access cache for up to 24 hours, bounded by the access expiry. A verified lifetime license keeps eligible builds usable offline indefinitely.

## Production configuration

| Setting | Purpose |
| --- | --- |
| `STRIPE_PRICE_MONTHLY`, `STRIPE_PRICE_YEARLY` | Original recurring price IDs used to recognize existing subscriptions |
| `STRIPE_LAUNCH_PRICE_MONTHLY/YEARLY/LIFETIME` | Three separate settings for the current USD plan price IDs. |
| `STRIPE_LAUNCH_COUPON_MONTHLY/YEARLY/LIFETIME` | Corresponding Stripe coupons, capped at 100 redemptions each. Monthly repeats for 12 months. Annual and lifetime apply once. |
| `STRIPE_SECRET_KEY` | Server-only credential for Checkout creation, retrieval and expiry, billing portal sessions, and coupon, Checkout line item and subscription reads |
| `STRIPE_WEBHOOK_SECRET` | Signing secret for the live `/api/webhooks/stripe` endpoint |
| `STRIPE_PORTAL_CONFIGURATION` | Office Resume's Customer Portal configuration |
| `STRIPE_BILLING_RETURN_URL` | Website customers return to after using the Stripe portal. Defined in `wrangler.jsonc`. |
| `RESEND_API_KEY` | Cloudflare Worker secret for a Resend sending-only key restricted to `notify.officeresume.com` |
| `RESEND_FROM_EMAIL` | Sign-in sender on the verified Resend domain. Defined in `wrangler.jsonc`. |
| `FREE_PASS_EMAILS` | Optional server-side allowlist for existing complimentary accounts |
| `ADMIN_GOOGLE_CLIENT_ID`, `ADMIN_GOOGLE_CLIENT_SECRET` | Google web OAuth credentials for dashboard sign-in. Keep the client secret in Cloudflare. |

Apply `migrations/0009_launch_checkouts.sql` before deploying. Configure the Stripe webhook for `checkout.session.completed`, `checkout.session.expired`, `customer.subscription.created`, `customer.subscription.updated`, and `customer.subscription.deleted`. Open checkout reservations hold availability until Stripe confirms an expiry or payment. A paid lifetime row stores the inclusive publication cutoff. If a completion webhook is delayed, scheduled recovery verifies the paid Stripe session and initially uses its creation timestamp. The signed completion event then sets the exact anniversary. Retain the existing D1 and KV bindings when updating the Worker. Deploy with secrets supplied through Cloudflare. The app, public checkout and source tree carry no Stripe secret keys. [Stripe webhook setup](https://docs.stripe.com/webhooks)

Verify `notify.officeresume.com` for sending in Resend and leave click tracking off for sign-in links. Add the required sending records to the subdomain and its return path. [Resend domain verification](https://resend.com/docs/dashboard/domains/introduction)

Run `npm test --prefix Website` to test the Worker. Use a separate Stripe sandbox and isolated test storage to verify sign-in, Checkout, portal cancellation, and the resulting macOS access changes.

After `scripts/build-package.sh` passes notarization and Gatekeeper checks, place `.build/distribution/release/Office Resume.dmg` at `Website/site/downloads/Office-Resume.dmg`. Deploy it with the landing page's download link and verify that the downloaded file matches the local release. Cloudflare serves the disk image as a static asset. Keep the current signed disk image in the assets directory when deploying website updates. [Cloudflare static asset limits](https://developers.cloudflare.com/workers/platform/limits/#account-plan-limits)

Copy the signed `appcast.xml` and versioned ZIP from `.build/distribution/release/updates/` to `Website/site/updates/` in the same deployment. Keep earlier versioned archives and signed feed entries available so lifetime buyers can install the highest eligible version. Increase `CFBundleVersion` for each public release and publish each versioned ZIP under its own URL. Verify the live feed and both binaries against the release output.

## Download attribution

Apply `migrations/0001_downloads.sql` to the `office-resume-entitlements` D1 database before deploying download tracking. The Worker issues a fresh download ID in the redirect URL. Each ID counts once when a full DMG response is served. The bytes and `OfficeResume.dmg` filename are the same for every download.

On macOS, Setup reads the ID from the browser's download-source metadata, keeps it temporarily under `~/.OfficeResume`, and reports installation after Setup succeeds. The first app sign-in with that ID records the verified email. The app clears the local ID after the server confirms the link. Downloads without source metadata still install and sign in, and their reports can remain unmatched. A served response does not confirm the browser received every byte.

In the Cloudflare D1 console for `office-resume-entitlements`, run these queries:

```sql
SELECT count(*) AS downloaded, count(installed_at) AS installed,
       count(activated_at) AS activated FROM downloads;
SELECT id, datetime(downloaded_at / 1000, 'unixepoch') AS downloaded_utc,
       datetime(installed_at / 1000, 'unixepoch') AS installed_utc,
       datetime(activated_at / 1000, 'unixepoch') AS activated_utc, email
FROM downloads ORDER BY downloaded_at DESC;
```

## Dashboard

See the [D1 design and production schema](D1-schema.md) for table keys, ownership, checkout eligibility and dashboard relationships. Free Users grants default to perpetual until revoked. At creation, select **One year** to issue a time-limited invitation.

Open [officeresume.com/admin](https://officeresume.com/admin) and sign in with Google. The dashboard shows downloads, installations, and activations. Filter by milestone or search for an email or download ID.

Use **Complimentary access** to grant or remove free product access. The recipient verifies their email through the app's regular sign-in. Dashboard changes take precedence over entries in `FREE_PASS_EMAILS`. A complimentary grant leaves existing Stripe subscriptions in place. When a grant is removed, the app falls back to the account's trial or paid access when it next checks the server.

Apply `migrations/0002_admin_and_complimentary_access.sql` to `office-resume-entitlements` before deploying. The `admin_accounts` table lists dashboard administrators separately from complimentary recipients. The Google OAuth client uses `https://officeresume.com/admin/google/callback` and requests the `openid email` scopes. Add authorized dashboard administrators to Google Auth Platform's test audience while the project is in testing mode.

Apply `migrations/0003_installations.sql` for **Version installs** and `migrations/0004_download_sources.sql` to distinguish website installers from in-app update archives in **Downloads**. The installed app reports each observed build with a random installation ID and its existing account session. Each installation and build pair counts once and belongs to the verified email on its first report. A returning customer can link a fresh DMG download or in-app update to the same verified account after installation. A release before 0.4.4 can download an update that counts in **Downloads**, though the older app does not carry its download ID across the relaunch.

## Notion administration

Apply `migrations/0005_notion_mirror.sql` and `migrations/0006_notion_users.sql` and store `NOTION_SYNC_TOKEN` as an encrypted Worker secret. Scope the connection to the private OfficeResume page and its databases. The Worker syncs every two minutes. Downloads, Version Installs, and Users are reporting views of D1. The Worker locks the pages it mirrors in Notion. A Notion owner can unlock a page, and reporting edits still stay in Notion. Users groups downloads with verified attribution, recorded version installs, and tracked activations by email. The latest build is the highest reported build number. Dashboard counts are computed in D1 and can lead the row views during a backfill.

Apply `migrations/0008_complimentary_expiry.sql` before deploying one-year invitations. In **Free Users**, a new email defaults to perpetual complimentary access; select **One year** on a new invitation for 365 days instead. The recipient signs in using that address. **Sync status** shows the confirmed term. Existing open-ended grants retain their terms. Move the row to Trash to revoke access or to replace it with a fresh invitation. If the connection cannot read a row, Cloudflare waits for evidence that it was trashed before revoking the grant.

## Support incidents

Apply `migrations/0007_incidents.sql` before deploying the support report endpoint. **Send Report** submits a bounded, structured version of the preview to `/api/support/incidents`. The incident row holds the log and, for a valid signed-in session, the verified account email. Signed-out submissions are allowed and rate-limited. The same incident ID is reused on retry.

The **Incidents** Notion database mirrors incident metadata. The **incident** link opens the details, and **log** retrieves the text export. Both require dashboard sign-in. Set `NOTION_INCIDENTS` to that database’s data source ID and grant the existing Notion connection access through the private OfficeResume page. Use the [support queue](https://officeresume.com/admin/incidents) to mark incidents resolved. The scheduled Worker removes log contents seven days after resolution and clears the direct download link on the next sync. The exported text leaves out the account email.
