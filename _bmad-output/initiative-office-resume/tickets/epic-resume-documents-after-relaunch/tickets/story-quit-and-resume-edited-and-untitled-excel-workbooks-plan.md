---
title: "Quit and resume edited and untitled Excel workbooks"
ticket: 2
status: done
covers: ["E01-REQ-01", "E01-REQ-02", "E01-REQ-03", "E01-REQ-04", "E01-REQ-05", "E01-REQ-06"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
---

## Implementation and acceptance

Excel saves named workbooks in place and captures editable untitled XLSX packages. Resume creates a pathless workbook from a disposable XLTX. Its named-window adapter can request another view by exact workbook path. [Implementation](../../../../../Sources/OfficeResume/EditorSession.swift)

On macOS 27.2.1 and Excel 16.119, the installed 0.3.9 (12) menu reopened the clean and edited XLSX originals, the pathless workbook and an existing OneDrive workbook. The edited original retained 23 and its formula on disk after quit. The untitled workbook recalculated from 74 to 86 when the input changed from 37 to 43. Repeated Resume kept the edit. The first ⌘S opened Save and Cancel kept it pathless. There were zero missing or duplicate workbooks. [Installed menu evidence](story-quit-and-resume-edited-and-untitled-word-documents.md#installed-menu-evidence-december-5-2026)

The two named fixture windows were 1920 pixels wide before quit. macOS allowed 1876 pixels beside the Dock on relaunch. Build 12 reported the mismatch. After a signed update, selecting Resume in 0.3.10 (13) verified the available frame and completed the pending host without reopening duplicates. The OneDrive workbook returned at its original size. Both copies had identical worksheets, formulas and values. The package differed only in the calculation-complete flag and modification timestamp. Excel's observer saw zero prompts, with four unidentified windows during sampling gaps. The mixed run used one view per workbook. A separate three-editor native test created a second view of an exact-path fixture in Excel, Word and PowerPoint. A second restore left each at two views and the test verified closure of all six views. [Native second-view test](../../../../../Tests/OfficeResumeTests/NamedWindowLayoutTests.swift) [Current story](story-quit-and-resume-edited-and-untitled-excel-workbooks.md)

### Installed menu acceptance, build 19

The installed build reopened the original OneDrive workbook and retained the pathless workbook when three Excel windows shared the same frame. A retry against the earlier generation verified the fix without creating another workbook. The complete editor window inventory and prompt counts were checked in the four-host menu run. [Native results](../../../initiative-office-resume.md#installed-menu-acceptance-build-19)
