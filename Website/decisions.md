# Website decisions

## First-party back office

Serve the back office at `https://officeresume.com/admin/`. Reuse the administrator session and keep API access same-origin. Keep D1 as the source of truth. Record writes as named commands and retain the transactional outbox for incremental reads and optional delivery. This replaces the external reporting replica and its separate credentials, schedule, and manual layout setup. Applied migrations and audit history remain intact.

Use React, Vite, Tailwind and ra-core with the confirmation component from the MIT-licensed [Shadcn Admin Kit](https://marmelab.com/shadcn-admin-kit/). Keep runtime actions that move money or access behind the existing release gate. Validate every deployment on staging first.

## Shared admin console standard

Adopt the [shared admin console standard](../docs/admin-console-standard.md) and the VibeLoom light and dark tokens. Keep the established Office Resume Google callback, D1 sessions and `/admin/v1` bridge. The named staging Preview uses its own admin origin and staging D1 for review. Record changes to the contract in both repositories.
