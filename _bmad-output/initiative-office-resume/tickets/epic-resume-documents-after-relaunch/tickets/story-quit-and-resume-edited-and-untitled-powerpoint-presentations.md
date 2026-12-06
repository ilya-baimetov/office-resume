---
id: 3
type: "story"
title: "Quit and resume edited and untitled PowerPoint presentations"
covers: ["E01-REQ-01", "E01-REQ-02", "E01-REQ-03", "E01-REQ-04", "E01-REQ-05", "E01-REQ-06"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
after: [1]
hitl: true
risk: "high"
parent: "epic-resume-documents-after-relaunch"
refined: true
---

# Quit and resume edited and untitled PowerPoint presentations

Save named slide decks in place and recover untitled slides with editable shapes.

## Requirements

- **E01-REQ-01** — When the user selects Quit Office, PowerPoint shall save each changed named file to its original location.
- **E01-REQ-02** — Office Resume shall recover as much editable untitled content as the host permits.
- **E01-REQ-03** — When the user resumes, the recovered untitled window shall request a destination on its first Save.
- **E01-REQ-04** — If a native save fails, Office Resume shall preserve successful named saves and leave the affected work open.
- **E01-REQ-05** — The test shall compare final edits, native editability, original paths and window counts.
- **E01-REQ-06** — The user shall complete the planned round trip with two menu actions and zero intervening prompts.

## Verification

| Case | Action | Expected result |
|---|---|---|
| Named original | Open a clean file alongside an edited file containing an editable text shape and a second slide. Quit and resume. | Inspect the original on disk after quit. Both saved files reopen at their original paths and recorded positions. |
| Untitled | Create a never-saved file containing an editable text shape and a second slide. Resume from the saved session. | Edit the recovered content. The first ⌘S opens the native Save dialog. Cancel leaves the file pathless. |
| Partial transfer | Interrupt an untitled transfer after recovering some editable content. | Keep the earlier named save. Resume the available untitled content directly without a separate report. |
| Retry and conflict | Change a named original while the app is closed. After resume make another edit and select Resume again. | Keep the newer file and the subsequent live edit. Verify the window count and absence of duplicate recovered copies. |

Run native checks in the existing macOS login with disposable fixtures. Record host versions, observed prompts (OKR-2), missing or duplicate items and editable content (OKR-1).

## References

[Parent epic](../epic-resume-documents-after-relaunch.md) · [Product requirements](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)
