# Admin console standard

Ilya runs two admin consoles: the VibeLoom CRM (`vibeloom.ai/admin`, this repo, `outreach/`) and Office Resume (`officeresume.com/admin`, `ilya-baimetov/office-resume`). Ilya, 2026-12-11: "I need these two admin consoles in sync." This file is the contract both follow. Each repo keeps a copy; when a change to either console touches anything below, update this file in both repos in the same round, and note the change in each repo's decisions log.

Neither console is simply the reference: each was ahead somewhere (compared 2026-12-11). Office Resume led on sign-in security and sidebar organisation; the CRM led on visual design and dead-weight removal. This standard takes the better of each. File paths are in this repo (`outreach/`) unless marked OR (`ilya-baimetov/office-resume`, `Website/`).

## 1. Where it lives

- **One admin URL per product, on the product's own domain, under `/admin`.** No second admin page, no stats page, no admin on `*.workers.dev`, no subdomain. (Ilya, 2026-12-10.)
- The workers.dev address serves only `/health` and machine APIs that take bearer tokens. Nothing there renders a page or accepts a session cookie.
- Old or unused admin screens are **deleted**, not disabled or hidden: their routes, templates, CSS and tests. That includes the admin kit's own screens that the console never shows (Ilya, 2026-12-10: "remove them completely, they're dead weight").
- The console is a static React build served by the product's back-end Worker from `[assets]` with `run_worker_first = true`, `html_handling = "none"`, `not_found_handling = "none"`. The Worker guards every file. Hashed assets get `cache-control: private, max-age=31536000, immutable`; everything else `no-store`. Hash routing (`/admin/#/contacts`).
- Reference: `outreach/src/admin.ts`, `outreach/src/panel.ts`, `outreach/wrangler.toml`.

## 2. Sign-in

- **Google sign-in, no password.** Worker-side OAuth with the product's own Google client, then an admin allowlist: a var (`ADMIN_EMAILS`, CRM) or a database flag (`accounts.is_admin`, OR). If the client is a Workspace "Internal" app, only that Workspace gets through Google at all; the allowlist is still checked.
- **PKCE (S256) plus state.** The state and the code verifier sit in a short-lived HttpOnly cookie (10 to 15 minutes); a callback whose state doesn't match is refused. The callback URL is built from the admin origin, never from the request.
- **Identity check:** `email_verified` true and the email on the allowlist. With an ID token from the token endpoint, also check `iss`, `aud` = client id and `exp`; with the userinfo endpoint (OR), the access token is used once and dropped. Log sign-ins and denials (email only).
- **Sessions are revocable on the server and last 8 hours.** OR stores hashed session tokens in a `sessions` table. The CRM has one admin and no sessions table, so its signed cookie carries a session epoch kept in settings; signing out bumps the epoch, which ends every CRM session.
- **Cookies:** `HttpOnly; Secure; SameSite=Lax`. Use the `__Host-` prefix (`Path=/`) when the product owns the whole origin (OR). When the origin is shared with another Worker (the CRM on vibeloom.ai, where vibeloom-site serves the rest), use `__Secure-` with `Path=/admin` so the cookie never reaches the other Worker.
- **Sign-out is a POST** from the console with an `Origin` check (a link or GET can't sign you out), and it revokes the session server-side.
- The sign-in page is the only server-rendered page: product name, one "Sign in with Google" button, an error line. Styled with the design tokens in section 5, `noindex`, the same security headers as the app. A signed-in visit to the sign-in page goes straight to the console.
- Local development only: a dev sign-in that works only when the request host is `localhost` and a flag is set in `.dev.vars` (CRM: `/admin/dev-login`, `DEV_LOGIN=1`).
- Reference: CRM `src/admin.ts` + `test/admin.test.ts`; OR `src/admin.js`, `src/admin-session.js`, `src/panel.js`.

## 3. Back end the console talks to

- **Front ends never touch the database.** The console uses the product's versioned API through a session bridge under `/admin` (CRM `/admin/api/v1/*`, OR `/admin/v1/*`; each keeps its path): same handler, principal = the admin (fixed actor, read and write), never the sync lease. The public API path stays bearer-only.
- **Writes are commands.** One request = one D1 batch = one transaction; preconditions are guard statements inside the batch; `expect` gives 409 on a concurrent change; `Idempotency-Key` required; errors are RFC 9457 problem+json; the OpenAPI spec is generated from the definitions that validate requests. Every change of a business table reaches the `events` outbox through triggers.
- **Ops endpoints** (state, settings, tokens, anything that isn't a business record) live under `/admin/system/*`, JSON in and out, session required.
- Cookie-authenticated writes must carry the admin origin in `Origin`; anything else is 403.
- Security headers on every console response: `content-security-policy: default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'` or stricter (OR adds `object-src 'none'` and `base-uri 'none'`), `x-content-type-options: nosniff`, `referrer-policy: same-origin`, `x-frame-options: DENY`, `x-robots-tag: noindex`.
- Secrets never reach the browser or a response body (the CRM's Gmail refresh token is read only on the server; API tokens are shown once at creation and stored as hashes).

## 4. Stack

- [shadcn-admin-kit](https://marmelab.com/shadcn-admin-kit/) (Marmelab, MIT) on `ra-core`, Vite, React 19, Tailwind 4, base-ui flavour of shadcn. Install from the official registry (`https://marmelab.com/shadcn-admin-kit/r/admin.json`), never the unofficial npm package of the same name. Components are copied into `src/components/` and owned by the repo.
- Product screens and shared pieces live in one folder (CRM: `src/crm/`). Restyle through the token stylesheet and that folder; edit `src/components/` only when a kit component itself must change, and keep a list of such edits in the README.
- Data provider speaks only the session bridge. Lists may load whole tables and sort, filter and paginate in the browser while tables are small. Edits are `<table>.update` commands with `expect`; actions are named commands behind buttons.
- Fonts are self-hosted with `@fontsource` (the CSP blocks font CDNs); Vite `assetsInlineLimit: 0` so fonts never become `data:` URLs.
- Reference: `outreach/control-panel/` (README, `vite.config.ts`, `src/lib/dataProvider.ts`, `src/lib/api.ts`).

## 5. Visual design

Both consoles use the **VibeLoom UI design system** (the `vibeloom-design` skill; officeresume.com's public site already uses the same tokens in its `style.css`). Office Resume keeps its own name and logo mark; everything else matches.

- **Tokens:** crimson `#e84057` / deep `#c43a50` / text `#9b1f38` / soft `#fbe6ea` as the only accent; cool greys `#0a0a0a #2a2a2a #5a5a5a #707070`, surfaces `#ffffff #f7f7f6 #efeeec`, borders `#e6e4e0 #d6d3cd`; obsidian `#0a0a0a` with ink `#f4f2ef` for inverted surfaces. Oswald (display, uppercase titles), Inter (text), JetBrains Mono (kickers, numbers, code). Radii 2/3/6 px (`--radius: 3px`). No emoji, no gradients, no second accent colour, no italics.
- **One stylesheet maps shadcn's variables onto the tokens** for light and `.dark`. Copy `outreach/control-panel/src/styles.css` and change only product-specific values.
- **Shell:** ink sidebar (obsidian, about 15rem, collapsible to icons on desktop, off-canvas with a scrim on mobile) with the product mark and name on top. Nav pattern from OR: an unlabeled first group with the home screen (and the daily work queue), then labeled groups by job (mono uppercase labels). CRM: Today, Review drafts / **Pipeline**: Contacts, Deals, Interactions / **System**: Sending, Import, Settings, API tokens. OR: Overview / **People** / **Activity** / **Billing** (plus a System group if it gains settings or tokens). Active item = lighter row plus a 2 px crimson inset bar on the left; a count badge where something waits for Ilya; "Sign out" (a POST form) in the sidebar footer. A skip-to-content link comes first.
- **Header:** thin and sticky: nav toggle, breadcrumb, the product's always-visible state pill (CRM: Dry run / Live / Sending paused and today's sends; OR: the environment, Production or Staging), the theme toggle, refresh where lists can go stale, and the signed-in account as an initial in a circle with the email in its tooltip.
- **Theme toggle:** one button, one click flips light and dark (no menu, no "system" choice in the UI; system only decides the very first paint). The choice is stored in localStorage and a small external script (`public/theme.js`; an inline script would break the CSP) applies it before React loads, so there is no flash of the wrong theme. Reference: `control-panel/src/crm/theme-toggle.tsx`, `control-panel/public/theme.js`.
- **Page anatomy:** mono kicker, then the Oswald title with the short crimson bar (`vl-bar`), then a meta line, actions on the right. KPI tiles (mono label, large Oswald number, crimson top bar on the lead tile), panels with kicker + title header, pills for states (ink, crimson, soft crimson, muted; no green/red traffic lights). Reference: `src/crm/ui.tsx` (`PageHeader`, `Kpi`, `Panel`, `Pill`, `Dl`, `When`, `Empty`).
- **Buttons:** primary = crimson deep, hovers to crimson; `ink` variant for selected segments; outline and ghost for the rest. Toasts use the kit's Sonner with `richColors={false}` and brand classes, never green/red.
- **Confirmation:** anything that sends, charges, revokes, deletes or turns a safety off asks first in a dialog that says what will happen (CRM: Approve in dry run, turning dry run off, resuming real sending, a tick while live, revoking a token).
- **State pills use the brand palette:** ink, crimson, soft crimson, muted. No green "good" pill, even for Production.
- **Dead-weight rule:** the kit's login page, access-denied, ready/welcome screen, default layout and app sidebar, and the three-way theme menu are deleted, not left unused. A console may use the kit's components or its own CSS, as long as the result matches this section.

## 6. Deploys and tests

- CI runs the back-end tests, the console's type check, tests and build on every PR. The deploy workflow builds the console before `wrangler deploy` and fails if `dist/admin/index.html` is missing.
- Auto-deploy only changes that can't move money, access or email (the API layer, the console app). Sign-in, settings, sending/billing paths, config and migrations wait for a manual Deploy button. Path lists live in files with a unit-tested classifier (`.github/crm-deploy-paths.txt`, `.github/crm-sending-paths.txt`, `.github/scripts/crm_deploy_gate.py`).
- A Worker route on a zone needs the deploy token to hold **Zone · Workers Routes · Edit** for that zone (learned 2026-12-11: the deploy uploaded the code, then failed on the route, leaving no console until the token was fixed).
- Required tests for the console back end: signed-out redirect and 401s, the nonce check, allowlist rejections (other account, other audience, unverified email), cross-origin write 403, idempotency replay, no sync lease for the console, secrets absent from responses, `/admin` refused on any host but the admin origin.

## 7. Working with Ilya on the console

- Claude designs, Ilya steers. He checks the live (or staging) version himself: send the link, not screenshots, unless he asks.
- He decides scope; don't relitigate the stack.
- Changes that alter this standard get recorded here and in both decisions logs.
