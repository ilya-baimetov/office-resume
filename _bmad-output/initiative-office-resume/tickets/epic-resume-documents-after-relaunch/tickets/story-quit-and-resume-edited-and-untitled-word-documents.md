---
id: 1
type: "story"
title: "Quit and resume edited and untitled Word documents"
covers: ["E01-REQ-01", "E01-REQ-02", "E01-REQ-03", "E01-REQ-04", "E01-REQ-05", "E01-REQ-06"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md"]
after: []
hitl: true
risk: "high"
parent: "epic-resume-documents-after-relaunch"
refined: true
---

# Quit and resume edited and untitled Word documents

Save edited named Word documents to their originals and bring back editable untitled work.

## Requirements

- **E01-REQ-01** — When the user selects Quit Office, Word shall save each changed named file to its original location.
- **E01-REQ-02** — Office Resume shall recover as much editable untitled content as the host permits.
- **E01-REQ-03** — When the user resumes, the recovered untitled window shall request a destination on its first Save.
- **E01-REQ-04** — If a native save fails, Office Resume shall preserve successful named saves and leave the affected work open.
- **E01-REQ-05** — The test shall compare final edits, native editability, original paths and window counts.
- **E01-REQ-06** — The user shall complete the planned round trip with two menu actions and zero intervening prompts.

## Verification

| Case | Action | Expected result |
|---|---|---|
| Named original | Open a clean file alongside an edited file containing a bold paragraph and a primary header. Quit and resume. | Inspect the original on disk after quit. Both saved files reopen at their original paths and recorded positions. |
| Untitled | Create a never-saved file containing a bold paragraph and a primary header. Resume from the saved session. | Edit the recovered content. The first ⌘S opens the native Save dialog. Cancel leaves the file pathless. |
| Partial transfer | Interrupt an untitled transfer after recovering some editable content. | Keep the earlier named save. Resume the available untitled content directly without a separate report. |
| Retry and conflict | Change a named original while the app is closed. After resume make another edit and select Resume again. | Keep the newer file and the subsequent live edit. Verify the window count and absence of duplicate recovered copies. |
| Word template | Compare the attached template before quit and after resume. Remove the transfer file. | The template matches, the recovered document remains editable and its next Save still requests a destination. |

Run native checks in the existing macOS login with disposable fixtures. Record host versions, observed prompts (OKR-2), missing or duplicate items and editable content (OKR-1).

Decision: 2026-12-05. This story supersedes the former all-or-nothing Word acceptance contract. The existing build plan preserves historical VBA experiments. Completion requires the current menu app and native adapters.

## Installed menu evidence, December 5, 2026

On macOS 27.2.1 with Office 16.119, the installed 0.3.9 (12) menu ran Quit Office and Resume Office with all four hosts open. Both named Word files reopened at their original paths. The dirty DOCX on disk contained the final bold paragraph and primary header after quit. The clean DOCX retained its checksum until the test edited it externally while Word was closed. Resume opened that newer version. The untitled document retained its bold body, primary header and original attached template. Its transfer file was gone. Its first ⌘S opened Save and Cancel left it pathless.

| Host | Native result | Windows and prompts |
|---|---|---|
| Word | A later edit in the pathless document survived repeated Resume. | All three document frames matched. Zero missing or duplicate documents and zero observed Office prompts. |
| Excel | Three fixtures and the pre-existing OneDrive workbook reopened. The pathless workbook recalculated after a further edit. ⌘S opened Save. | Four workbooks, zero missing or duplicates. Two named fixture windows reopened at the available width of 1876 pixels. Build 12 expected the original 1920 pixels and reported the mismatch. |
| PowerPoint | The edited shape and second slide survived. A subsequent edit survived retry. ⌘S opened Save. | All three frames matched, with zero missing or duplicate presentations. |
| Outlook | Both previously open main views returned. No compose window was open in this run. | Two views with matching frames. |

The four processes exited before Resume. The three dirty editor originals contained their final edits and all three clean fixture checksums matched before the external Word edit. The installed 0.3.10 (13) update then completed Resume against the same live session and verified Excel's available-screen layout. The installed menu binaries had CDHashes `b6b84ca2e2fde40f4b3e842315881989555acc05` for build 12 and `e68df33ac2924fa269062f0ab8adfb1c71ab686d` for build 13.

The observers recorded zero prompt appearances for every host. They sampled both process lifetimes and recorded intervening system input, 70 incomplete Word samples, 28 Excel, 18 PowerPoint and 13 Outlook. Four visible Excel windows and one PowerPoint window remained unidentified during those gaps. Unattended, gap-free prompt acceptance remains open. The intentional first-save checks ran afterward. [Prompt observer](../../../../../scripts/observe-word-prompts.swift)

## References

[Parent epic](../epic-resume-documents-after-relaunch.md) · [Product requirements](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)
