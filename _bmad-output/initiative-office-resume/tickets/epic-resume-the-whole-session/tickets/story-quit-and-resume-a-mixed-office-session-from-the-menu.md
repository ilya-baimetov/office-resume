---
id: 1
type: "story"
title: "Quit and resume a mixed Office session from the menu"
covers: ["E03-REQ-01", "E03-REQ-02", "E03-REQ-03", "E03-REQ-05"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-the-whole-session/epic-resume-the-whole-session.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
after: ["1.1", "1.2", "1.3", "2.1"]
hitl: true
risk: "high"
parent: "epic-resume-the-whole-session"
refined: true
---

# Quit and resume a mixed Office session from the menu

Save a mixed Office session with one menu action and restore its running applications and windows with one menu action.

## Requirements

- **E03-REQ-01** — Office Resume shall expose Quit Office and Resume Office in the resident menu bar app.
- **E03-REQ-02** — Office Resume shall durably record the captured session before requesting host exit.
- **E03-REQ-03** — When a close is interrupted, the next resume shall reconcile saved items with already open windows.
- **E03-REQ-05** — The test shall exercise both menu actions with all four supported applications running.

## Verification

| Case | Action | Expected result |
|---|---|---|
| Four-app session | Open named and untitled editor fixtures plus an unsent Outlook reply. Select Quit Office, then Resume Office. | Verify host exits, saved originals, editable recovered windows, placement, unsent reply and attachment. Count two menu actions and no intervening prompts. |
| Changed session | Repeat with one originally closed app and one running app with zero windows. Repeat Resume after editing. | Only captured host instances participate. An originally running app returns even with zero windows. Subsequent edits survive and the inventory has no duplicates. |
| Partial failure | Fail a named save, Outlook protection, checkpoint write or host quit in separate runs. | Keep successful named saves and live unprotected work. Retain a usable checkpoint for retry and identify any app that stayed running. |

Run native checks in the existing macOS login with disposable fixtures. Record host versions, observed prompts (OKR-2), missing or duplicate items and editable content (OKR-1).

## References

[Parent epic](../epic-resume-the-whole-session.md) · [Product requirements](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)
