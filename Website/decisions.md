# Website decisions

## First-party back office

Host the web back office at `https://officeresume.com/admin/`. Reuse the administrator session and keep API access same-origin. Keep D1 as the source of truth. Record writes as named commands and retain the transactional outbox for incremental reads and optional delivery. This replaces the external reporting replica and its separate credentials, schedule, and manual layout setup. Applied migrations and audit history remain intact.

Use the Office Resume visual tokens and the MIT-licensed [Shadcn Admin Kit](https://marmelab.com/shadcn-admin-kit/) with React, Vite, Tailwind and ra-core. Keep runtime actions that move money or access behind the existing release gate. Deploy after passing CI and verify production before recording the live commit. Require manual approval for authentication, billing, and D1 schema changes. Use temporary Previews with Stripe test mode and a separate D1 database for end-to-end payment tests.
