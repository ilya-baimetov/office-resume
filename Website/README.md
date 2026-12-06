# Office Resume website and billing

The Cloudflare Worker serves the existing website and its `/api` routes. The macOS app authenticates against those routes. The first verified sign-in starts one 30-day trial per email. Trial creation uses D1 and doesn't call Stripe. Access ends at the recorded timestamp. Choosing a paid plan opens Stripe Checkout. The app checks its current access at launch and every 15 minutes while running. A previously verified entitlement works offline for up to 24 hours, bounded by the subscription or trial expiry.

## Production configuration

| Setting | Purpose |
| --- | --- |
| `STRIPE_PRICE_MONTHLY`, `STRIPE_PRICE_YEARLY` | Live USD recurring prices for one Office Resume product |
| `STRIPE_SECRET_KEY` | Server-only Stripe credential for Checkout, portal sessions, and subscription reads |
| `STRIPE_WEBHOOK_SECRET` | Signing secret for the live `/api/webhooks/stripe` endpoint |
| `STRIPE_PORTAL_CONFIGURATION` | Office Resume's Customer Portal configuration |
| `STRIPE_BILLING_RETURN_URL` | Website customers return to after using the Stripe portal. Defined in `wrangler.jsonc`. |
| `RESEND_API_KEY` | Cloudflare Worker secret for a Resend sending-only key restricted to `notify.officeresume.com` |
| `RESEND_FROM_EMAIL` | Sign-in sender on the verified Resend domain. Defined in `wrangler.jsonc`. |
| `FREE_PASS_EMAILS` | Optional server-side allowlist for existing complimentary accounts |

Configure the Stripe webhook for `customer.subscription.created`, `customer.subscription.updated`, and `customer.subscription.deleted`. Retain the existing D1 and KV bindings when updating the Worker. Deploy with secrets supplied through Cloudflare. The app, public checkout and source tree carry no Stripe secret keys. [Stripe webhook setup](https://docs.stripe.com/webhooks)

Verify `notify.officeresume.com` for sending in Resend and leave click tracking off for sign-in links. Add the required sending records to the subdomain and its return path. [Resend domain verification](https://resend.com/docs/dashboard/domains/introduction)

Run `npm test --prefix Website` to test the Worker. Use a separate Stripe sandbox and isolated test storage to verify sign-in, Checkout, portal cancellation, and the resulting macOS access changes.

After `scripts/build-package.sh` passes notarization and Gatekeeper checks, place `.build/distribution/release/Office Resume.dmg` at `Website/site/downloads/Office-Resume.dmg`. Deploy it with the landing page's download link and verify that the downloaded file matches the local release. Cloudflare serves the disk image as a static asset. Keep the current signed disk image in the assets directory when deploying website updates. [Cloudflare static asset limits](https://developers.cloudflare.com/workers/platform/limits/#account-plan-limits)
