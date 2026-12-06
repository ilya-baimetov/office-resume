---
type: epic
title: Resume Outlook work
parent: initiative-office-resume
covers: ["CAP-2"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
sources: [_bmad-output/initiative-office-resume/initiative-office-resume.md, _bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
refined: true
risk: high
---

# Resume Outlook work

## Outcome

Return Outlook windows and unfinished messages to the same account and conversation.

## Requirements

- **E02-REQ-01** (OKR-2) — Office Resume shall quit Outlook when each open compose item, including replies, is verified in the correct account’s Drafts folder.
- **E02-REQ-02** (OKR-1) — On resume or retry, Outlook shall reopen or reuse the same editable draft with its recipients, formatted body and attachments.
- **E02-REQ-03** — Office Resume shall leave unprotected drafts open and unsent, preserve newer mailbox edits and avoid opening ambiguous matches.

## Done when

Verify editable unsent drafts and replies in native Outlook, including attachment bytes and account identity. When compose reopening fails, the saved mailbox item survives quit and remains pending for another Resume.

## Boundaries

This epic covers Outlook windows and mail identity. The whole-session epic owns coordination across apps and login.

## References

[Initiative capabilities](../../initiative-office-resume.md#capabilities) · [PRD delivery order](../../prd-office-resume/prd-office-resume.md#epic-map)

## Notes

Decision: 2026-12-05. Align delivery with the current menu-only PRD, named saves in place and best-effort untitled recovery.

Decision: 2026-12-05. A single round-trip story owns main views, standalone drafts and replies because they share mailbox identity and compose-window reconciliation. The native menu is the interaction contract; the user declined a separate design system.
