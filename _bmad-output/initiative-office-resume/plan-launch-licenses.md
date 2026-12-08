---
title: Launch pricing, licenses and storefront
type: feature
status: done
risk: high
route: full
baseline_revision: c2d7315a5a333ef9f3a908334fde0336659522ce
---
## Intent
Implement the approved three direct offers across Stripe, Office Resume and its website. Verify first checkout amounts and update coverage without buying an offer or changing existing customers.
## Purchase terms
Monthly $2.99 with $2 off for 12 months, annual $19.99 with $10 off its first invoice, perpetual $29.99 with $10 off once. Each plan gets 100 paid introductory purchases, one launch discount per person across plans. Verified email starts a 30-day card-free trial. Perpetual includes releases published within one year; the eligible version remains usable afterward. Active free-list members keep complimentary use and updates until revocation, including existing time-limited invites for their original term. No automatic paid update renewal.
## Code map and acceptance
- Website/src/billing.js and D1 migration: check eligibility, avoid duplicate grants, distinguish subscription and paid one-time events, ensure concurrent checkouts cannot stack or exceed limits, authorize actual paid amount and genuine Office Resume price. Preserve verified-email identity and complimentary access.
- Sources/OfficeResume/Subscription.swift and OfficeUpdates.swift: display lifetime license, validate eligible build date and restrict updater to eligible releases while retaining previously earned builds and revocable free access.
- Website/site/: responsive storefront with matching pricing, accurate availability and renewal terms, preserved public download and trial flow.
- Live Stripe: add separate prices/coupons to existing product, preserve legacy customers. Worker deployment and signed app rollout must agree before advertising live offers.
- Verify Node billing suite, targeted native tests, signed packaging, public feed, public storefront, production read-only amounts and no-charge checkout paths.
- Notion dashboard and D1: display plan, paid license and update coverage on Users records, and discount usage by plan. Retain Free Users as manually granted/revoked complimentary access, separate from purchased lifetime. Verify schema compatibility and mirroring. Cloudflare D1 remains authoritative.
## Coordination
Implementation agent owns local backend logic and tests and integrates bounded subtask outputs; delegate Mac licensing/update tests and website redesign if capacity allows. Root agent handles live Stripe/catalog, Cloudflare/Notion operations, signing and publication, and owns local Notion/D1 mirror code, config values and release version bumps. Use checkout contract monthly, yearly, lifetime; use updatesUntil for date returned by backend; freePass takes precedence. New Worker variable names STRIPE_LAUNCH_PRICE_MONTHLY/YEARLY/LIFETIME and STRIPE_LAUNCH_COUPON_MONTHLY/YEARLY/LIFETIME. Retain legacy keys for existing subscriptions.

## Verification
The three production checkouts showed $0.99, $9.99, and $19.99. All were closed unpaid and their reservations expired. The public offer endpoint then showed 100 remaining per plan. Verified the signed public DMG and updater for 0.5.0 build 47, the deployed D1 schema, and the Notion dashboard. Automated billing and native tests passed.
