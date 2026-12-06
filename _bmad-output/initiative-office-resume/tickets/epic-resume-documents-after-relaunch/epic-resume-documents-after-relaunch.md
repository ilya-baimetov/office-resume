---
type: epic
title: Resume documents after relaunch
parent: initiative-office-resume
covers: ["CAP-1"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
sources: [_bmad-output/initiative-office-resume/initiative-office-resume.md, _bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
refined: true
risk: high
---

# Resume documents after relaunch

## Outcome

Named documents reopen from their original paths with the latest edits. Each untitled document returns with as much editable content as its host can preserve.

## Requirements

- **E01-REQ-01** — Office Resume shall save edited named documents in place and retain successful saves when another item fails.
- **E01-REQ-02** — Office Resume shall try native untitled capture, use available editable fallbacks and keep each unprotected source open.
- **E01-REQ-03** — Office Resume shall reopen captured windows on originals or pathless recovered documents whose first save asks for a destination.
- **E01-REQ-04** — Office Resume shall preserve newer originals, live edits and Word templates, then remove disposable transfers after verified restoration.
- **E01-REQ-05** (OKR-1) — Native acceptance tests shall check formatting, workbook recalculation and editable slide objects and count missing or duplicate items.
- **E01-REQ-06** (OKR-2) — Both menu actions shall complete without asking the user to enter a filename or confirm a save.

## Done when

Verify clean, dirty and untitled fixtures in Word, Excel and PowerPoint through the menu.

## Boundaries

This epic covers document editors. Outlook owns draft identity. The whole-session epic owns coordination across apps and login.

## References

[Initiative capabilities](../../initiative-office-resume.md#capabilities) · [PRD delivery order](../../prd-office-resume/prd-office-resume.md#epic-map)

## Notes

Decision: 2026-12-05. Align delivery with the current menu-only PRD, named saves in place and best-effort untitled recovery.

Decision: 2026-12-05. Word establishes the editor recovery contract. Excel and PowerPoint then exercise their host-specific save and restore semantics. The native menu is the interaction contract; the user declined a separate design system.
