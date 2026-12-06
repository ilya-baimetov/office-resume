---
title: "Quit and resume edited and untitled PowerPoint presentations"
ticket: 3
status: done
covers: ["E01-REQ-01", "E01-REQ-02", "E01-REQ-03", "E01-REQ-04", "E01-REQ-05", "E01-REQ-06"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
---

## Implementation and acceptance

PowerPoint saves named originals and captures untitled presentations as editable PPTX packages. Resume opens a disposable POTX to create a pathless presentation. [Implementation](../../../../../Sources/OfficeResume/EditorSession.swift)

On macOS 27.2.1 and PowerPoint 16.119, the installed 0.3.9 (12) menu closed the host and reopened three presentations at their original frames. The clean file remained byte-identical, the edited original retained the changed shape and both slides, and the untitled presentation reopened pathless. A new shape-text edit survived repeated Resume and the update to 0.3.10 (13). The first ⌘S opened Save and Cancel kept the presentation pathless. Zero presentations were missing or duplicated. The observer saw zero prompts with one unidentified visible window during sampling gaps. The mixed test used one view per presentation. [Installed menu evidence](story-quit-and-resume-edited-and-untitled-word-documents.md#installed-menu-evidence-december-5-2026) · [Current story](story-quit-and-resume-edited-and-untitled-powerpoint-presentations.md)

### Installed menu acceptance, build 19

PowerPoint recovered the two-slide presentation, including its editable shape. Its temporary provenance marker was verified and removed from the private transfer’s restored slide master. The original did not acquire the marker. The complete editor window inventory and prompt counts were checked in the four-host menu run. [Native results](../../../initiative-office-resume.md#installed-menu-acceptance-build-19)
