---
type: epic
title: Resume the whole session
parent: initiative-office-resume
covers: ["CAP-3"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
sources: [_bmad-output/initiative-office-resume/initiative-office-resume.md, _bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
refined: true
risk: high
---

# Resume the whole session

## Outcome

One menu action saves and quits the running Office apps. A second resumes that session after app relaunch or Mac login.

## Requirements

- **E03-REQ-01** — One per-user Swift process shall host the menu and monitor with short-lived automation, profile-local files, and no VBA or administrator installation.
- **E03-REQ-02** — Office Resume shall persist the session before closing captured work, quit only captured hosts and retain successful saves across failures.
- **E03-REQ-03** (OKR-1) — After intentional quit, Office Resume shall wait for explicit Resume and reconcile the pending session on retry.
- **E03-REQ-04** — Office Resume shall observe launches and window events, reconcile about once per minute and recover available checkpoints after crashes.
- **E03-REQ-05** (OKR-1) (OKR-2) — Native acceptance tests shall count prompts and duplicate windows across both menu actions, all four apps and a physical restart.

## Done when

Run mixed Office fixtures through both menu actions, restart the Mac, resume explicitly and repeat Resume without duplicates.

## Boundaries

This epic coordinates captures from the document and Outlook epics. The user runs any updater independently.

## References

[Initiative capabilities](../../initiative-office-resume.md#capabilities) · [PRD delivery order](../../prd-office-resume/prd-office-resume.md#epic-map)

## Notes

Decision: 2026-12-05. Align delivery with the current menu-only PRD, named saves in place and best-effort untitled recovery.

Decision: 2026-12-05. The mixed-app story combines the editor and Outlook adapters. The login story reuses the resulting durable session to verify restart and crash behavior. The native menu is the interaction contract; the user declined a separate design system.
