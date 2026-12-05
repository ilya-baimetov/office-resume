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

Word, Excel and PowerPoint reopen editable documents with their final pre-quit changes.

## Requirements

- **E01-REQ-01 — Capture final edits.** On Quit Office, Office Resume shall checkpoint the current editable contents of each open document before requesting quit.
- **E01-REQ-02 — Prompt-free quit.** After successful capture, Office Resume shall quit each running editor without prompting.
- **E01-REQ-03 — Editable resume.** On Resume Office, Office Resume shall reopen each captured document window with its final pre-quit edits.
- **E01-REQ-04 — Incomplete capture.** IF capture fails, THEN Office Resume shall leave the session open with the previous complete checkpoint available.
- **E01-REQ-05 (OKR-1)** After resume, the native test shall compare window inventory and editable content against the pre-quit fixtures.
- **E01-REQ-06 (OKR-2)** During the round trip, the native test shall count user actions and prompts.

## Delivery order

The first story exercises these requirements in Word. Excel formula and PowerPoint object fixtures follow once the Word round trip has been observed.

## Done when

In each editor, reopen clean, changed and untitled fixtures. Verify formatted text in Word, recalculation in Excel and editable shapes in PowerPoint.

## Boundaries

This epic covers document editors. Outlook owns draft identity. The whole-session epic owns coordination across apps and login.

## References

[Initiative capabilities](../../initiative-office-resume.md#capabilities) · [PRD delivery order](../../prd-office-resume/prd-office-resume.md#epic-map)
