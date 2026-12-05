---
id: 1
type: story
title: Quit and resume edited and untitled Word documents
parent: epic-resume-documents-after-relaunch
covers: ["E01-REQ-01", "E01-REQ-02", "E01-REQ-03", "E01-REQ-04", "E01-REQ-05", "E01-REQ-06"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md"]
after: []
refined: true
hitl: true
risk: high
---

# Quit and resume edited and untitled Word documents

## Description

With only Word running, the user selects **Quit Office**, then **Resume Office** in the same login session. A tester verifies both documents in native Word using disposable files.

## Requirements

- **E01-REQ-01 — Capture final edits.** When the user selects Quit Office, Office Resume shall capture the final edit in both documents before requesting Word to quit.
- **E01-REQ-02 — Prompt-free quit.** After capture succeeds, Office Resume shall quit Word without a save, filename or confirmation prompt.
- **E01-REQ-03 — Editable resume.** When the user selects Resume Office, Office Resume shall restore both editable windows with their respective final text and formatting.
- **E01-REQ-04 — Incomplete capture.** IF either capture fails, THEN Office Resume shall leave Word running.
- **E01-REQ-04 — Incomplete capture.** IF either capture fails, THEN Office Resume shall retain the previous complete checkpoint.
- **E01-REQ-04 — Incomplete capture.** IF either capture fails, THEN Office Resume shall identify the unresolved document.
- **E01-REQ-05 (OKR-1)** After resume, the tester shall compare each Word window with its pre-quit fixture.
- **E01-REQ-06 (OKR-2)** During quit and resume, the tester shall record action and prompt counts.

## Invariants & Boundaries

INV-1 preserves newer work. INV-3 makes retry safe. INV-4 exposes unresolved items. INV-5 requires complete capture before quit. INV-6 keeps Word closed until Resume Office.

This story covers one Word process and two document windows. Cross-app coordination, physical reboot and Outlook belong to later work.

## Verification

| Case | Action | Pass condition |
|---|---|---|
| Final edit | In a disposable Word session, save a named DOCX with baseline text. Create a second, never-saved document. Type a different bold marker in each. Immediately select Quit Office without saving either, enabling a per-document checkpoint, or waiting for a timer. | Word exits. No question or filename dialog appears. Word stays closed until Resume Office. |
| Native resume | Select Resume Office once. Inspect both windows, type another character in each, and compare placement on the same display configuration. | Each window contains its own final marker in bold and accepts the new character. Each returns to its recorded position. Across the two commands, record two actions and zero prompts. |
| Retry | Select Resume Office again with the recovered windows still open. | The same two windows remain open, including the characters typed after resume. |
| Partial capture | Start from a known good checkpoint. Edit both fixtures again. Make capture of the second fixture fail, then select Quit Office. | Word stays open with both edits intact. The failed document is identified. The previous complete session remains recoverable. |
| Newer original | After quit and before resume, place a distinguishably newer version at the named fixture’s original path. | Resume preserves the newer file. The user can identify what was recovered or which item remains unresolved. |

Record macOS and Word versions, prompt count, missing or duplicate windows, and the native result per case. A package export or simulated host callback alone cannot pass the round trip.

## References

[Editor epic requirements](../epic-resume-documents-after-relaunch.md#requirements) · [Planned restart actions](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)

## Notes

High impact if wrong: quitting could discard the only copy of an unsaved edit. Also interrupt checkpoint writing and verify the previous complete session is readable. Run native quit tests in an isolated session containing only disposable work.
