---
id: 2
type: "story"
title: "Resume the saved session after Mac login"
covers: ["E03-REQ-01", "E03-REQ-03", "E03-REQ-04", "E03-REQ-05"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-the-whole-session/epic-resume-the-whole-session.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
after: [1]
hitl: true
risk: "high"
parent: "epic-resume-the-whole-session"
refined: true
---

# Resume the saved session after Mac login

Resume an intentionally closed session after login and recover available work after an unplanned exit.

## Requirements

- **E03-REQ-01** — The app shall offer optional Open at Login for its single resident process and run automation only on demand.
- **E03-REQ-03** — After intentional quit, the monitor shall wait for explicit Resume Office across login.
- **E03-REQ-04** — The monitor shall use window and app events, with idle reconciliation about once a minute.
- **E03-REQ-05** — The native acceptance test shall exercise explicit resume after a physical Mac restart.

## Verification

| Case | Action | Expected result |
|---|---|---|
| Login preference | Inspect Open at Login, opt in, sign in again, then opt out and repeat. | macOS launches the menu app only while registered. Reading the status preserves the setting. Any pending intentional quit still requires explicit Resume. |
| Real login | Using the current account, quit Office from its menu action and restart macOS. | Office stays closed until explicit Resume. Reopen the saved session once with native editable content and no duplicated windows. |
| Ordinary exit and crash | Relaunch an editor outside a pending planned quit. Repeat with loss of the most recent editor process. | Use the last usable checkpoint on a best-effort basis. Unaffected apps retain their windows. |
| Runtime footprint | Observe the idle app, open and close a document window, then let the monitor reconcile. | One resident app handles the menu and events. Idle reconciliation is about once per minute. App-owned recovery state stays under ~/.OfficeResume/. |

Run native checks in the existing macOS login with disposable fixtures. Record host versions, observed prompts (OKR-2), missing or duplicate items and editable content (OKR-1).

## References

[Parent epic](../epic-resume-the-whole-session.md) · [Product requirements](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)
