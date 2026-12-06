---
title: VBA-free planned recovery for Office on Mac
type: technical
topic: VBA-free Office recovery
decision: Choose the next native prototype and identify the conditions for enabling Quit Office.
source: Microsoft and Apple API references, installed scripting dictionaries, disposable Word tests
status: complete
preset: standard
validation: normal
verified_claims: 3
unverified_claims: 2
created: 2026-12-05
updated: 2026-12-05
---

# VBA-free planned recovery for Office on Mac

**Current decision.** Save named files in place. Untitled recovery is best effort. See the [named-file tests](digests/named-saves.md) for the revised decision and results.

**Earlier experiment under the unchanged-original requirement.** Mac Word 16.119 preserved an edit made after the initial snapshot when it closed a document already bound to a private DOCX. Both a dirty named document and a pathless document passed. The named source file stayed byte-identical. A separate test found that giving Word a different destination *only at close* wrote the edit into the original. The requested destination still contained our sentinel. [1] [2]

**The full four-app contract remains open.** Save As changes which file the live window owns. If Excel or Outlook subsequently fails preparation, the Word window may still be open on the private file. A late edit saved at close also lands after the initial capture. The experiment establishes a way to preserve that edit on orderly close. It does not establish a complete and immutable final session before the first close, or a way to undo a partially prepared session. Each Word fixture had one view. Keep the production Quit command disabled for that contract. [1]

## What can each adapter do?

| Host | Best VBA-free candidate | What remains to demonstrate |
|---|---|---|
| **Word** | External Apple events. Record original file identity or untitled status, template and windows. Save As to an app-owned working DOCX; verify Word reports that exact path. Close that specific document with saving enabled; reopen and validate the result. The test preserved a bold late edit and a primary header. [1] | Multi-section documents, embedded objects, real content under AutoSave, errors after rebinding, a late edit racing the close itself, and an interruption during finalization. For a named dirty original, a generic reopen of the private DOCX gives ⌘S the wrong destination. Verify that rich edits can return to the unchanged original in memory. For an untitled item verify template, pathless status and the actual first-save dialog. |
| **Excel** | Investigate native Save As to a private workbook and saving that working workbook on close. The installed dictionary exposes Save As; Excel’s documented VBA SaveCopyAs method is not declared as a workbook command there. An already-active Office.js add-in can request the complete compressed file. [3] [4] | Actual write destination, uncommitted cell entry, formulas, defined names, charts, more than one view of a workbook, first save after restoring an untitled workbook, and original-path ⌘S for a named workbook. Qualify signed or protected files separately. |
| **PowerPoint** | Test a native private presentation capture and Office.js compressed presentation export. The latter is a whole-package route from an active presentation. The installed AppleScript dictionary does not establish a presentation-level copy that leaves the live file association untouched. [3] [4] | Test native save/close against explicit paths, a shape being edited, slide masters, speaker notes, embedded media, editable slides and the first save of an untitled deck. A slide-copy test cannot establish whole-deck recovery. |
| **Outlook** | Save the actual compose item with Office.js `item.saveAsync` and retain mailbox identity and its returned EWS item ID. From a suitable Outlook add-in context, try reopening that ID with `displayMessageFormAsync`. Prefer the original draft to rebuilding an email from text. [6] [7] | Verify native editing on the **same** unsent item after relaunch. Include an inline reply, account and conversation, duplicate subjects, rich body, attachment bytes and offline synchronization. Check both callback status and the observed editable window. Microsoft’s missing-item prose and async example describe different error reporting. Compose close can prompt, and has no effect on a Mac Reading Pane reply. Cold-start activation, account eligibility and complete window inventory are separate gates. [6] [7] |

## What the Swift process can own

Keep window observation, reconciliation, attempt IDs, local storage and recovery journals in the per-user Swift service. Use short-lived native automation for host operations. Record stable item identity separately from per-window geometry so two views do not create two recovered documents. Treat notifications as triggers for reconciliation. An observed window or a pause in events cannot certify that the host’s latest editable contents have been saved. Swift can own the session ledger while each Office app remains responsible for serializing its document. [1] [3] [4] [7]

**Office.js offers better package coverage with an activation cost.** Microsoft documents compressed-file reads from the current Word, Excel and PowerPoint document on Mac, with format-specific limits. Its app-wide `OnDocumentOpened` support table still lists Mac as forthcoming. The per-document shared-runtime alternative requires an initial manual launch for that document. The create-new APIs are candidates for opening recovered bytes; native pathless identity, original template and ⌘S behavior need a test on each Mac host. Mac development sideloading also uses Office-managed locations, which conflicts with a strictly profile-only installer. An add-in is therefore an optional architecture choice for enrolled documents and supported deployments. A Swift-only resident process cannot call the document-scoped API in every unseen window by itself. [4] [5]

**Outlook needs its own recovery model.** An online Microsoft Graph read can corroborate a synced draft, its identity and message data when the account, connectivity and delegated permissions permit. A Graph message URL opens a web view. A new draft is a new mailbox item. Neither operation proves native reopening of the original reply or recovers an edit still confined to an offline compose window. Native AppleScript support should be tested against the exact Outlook client and account, irrespective of the dictionary shipped in the bundle. [6] [7]

**AutoRecover belongs to the crash path.** Microsoft describes periodic recovery files and documents their removal after a deliberate “Don’t Save.” A planned quit cannot use these as its authoritative final copy. Their default Office-managed locations also conflict with using the app’s private profile for app-owned recovery. [8]

## Prototype protocol and failure tests

1. **Preflight every running host.** Inventory affected items, editable surfaces and views without initiating closure. Reject unknown coverage before rebinding any source. Record the original path and checksum, template and prior dirty state, or the fact that a document has never been saved. Keep existing generations immutable. These are proposed design rules; only the scoped Word operations in [1] ran here.
2. **Prepare into a separate working area.** Journal intent under `~/.OfficeResume/` before each side effect. Use unique format-preserving destinations. The Word probe first opened an empty destination in Word via LaunchServices and closed it again. Qualify the effect of that helper window on focus, window inventory and zero-prompt operation; direct unattended writes to previously unopened targets remain untested. Read back file identity from the host and verify the package. Store a separate immutable baseline. Never let a file Office is still editing double as a committed immutable checkpoint.
3. **Fault-inject before choosing semantics.** After the first rebind, fail another host, edit the Word window again, interrupt the coordinator, and check what ordinary ⌘S does. A valid rollback must preserve those edits and the original named or untitled behavior without leaving a ghost window. Simply copying bytes back to the original would silently save a user’s edits. If rollback cannot meet the requirement, this protocol needs an explicit product decision.
4. **Exercise final close and recovery.** Direct an exact, verified private working document to close with saving enabled. Confirm closure, independently read and validate the final package, and journal the outcome before advancing. Test disk-full, a permission error, a new document appearing mid-operation and process death on either side of close. Continue to distinguish an ordinary app relaunch from a physical OS restart. Do not retry a destructive close solely from a stale journal.
5. **Keep the release gate specific.** Require no lost, duplicate or misdirected edits, no save/discard or administrator prompt, correct original-path or first-save behavior, and correct draft identity. A multi-host commit requires a demonstrated way to exclude or absorb all late edits without violating the before-first-close guarantee. No public cross-host transaction with those semantics was found in the interfaces reviewed. If that guarantee remains mandatory, an unsupported host or uncertain item must leave the session open.

**Decision if the Word rollback test fails.** One option is to retain strict Quit Office and offer only a non-destructive checkpoint for sessions whose contents can be captured without rebinding. Another is to adopt a journaled, per-document save-and-close operation that can report partial completion. That changes the product promise. A physical-restart test comes after one of those contracts is proven locally.

## Sources and recheck

| Ref | Claim supported | Source | Date / scope |
|---|---|---|---|
| [1] | Actual write destinations, identity change and late-edit result | [Native experiment and environment](digests/word-native.md) · [Reproduction script](digests/word-probe.py) | Local Word 16.119 / macOS 27.2.1, 2026-12-05. High confidence for the tested fixtures only. |
| [2] | Generic close arguments and native save semantics | [Apple NSDocument close handler](https://developer.apple.com/documentation/appkit/nsdocument/handleclose%28_%3A%29) · [Microsoft Save a Copy](https://support.microsoft.com/en-us/office/collab-files/save-a-copy-before-editing-to-prevent-changing-the-original-file) | Live references checked 2026-12-05. Actual Word behavior supplied by [1]. |
| [3] | Mac Excel and PowerPoint command inventory and host-specific gaps | [Installed dictionaries, command locations and Microsoft method comparisons](digests/editors.md) | Installed 16.119 builds, inspected 2026-12-05. Declared interfaces only. |
| [4] | Mac whole-document export, formats and create-new alternatives | [Microsoft Office.Document](https://learn.microsoft.com/en-us/javascript/api/office/office.document?view=common-js) · [Office.FileType](https://learn.microsoft.com/en-us/javascript/api/office/office.filetype?view=common-js) · [Creation APIs by host](digests/office-js.md) | Live API references checked 2026-12-05. Host acceptance tests pending. |
| [5] | Per-document vs application-wide activation and installation | [Microsoft event support matrix](https://learn.microsoft.com/en-us/office/dev/add-ins/develop/event-based-activation#excel-powerpoint-word-events) · [Document-scoped startup](https://learn.microsoft.com/en-us/office/dev/add-ins/excel/run-code-on-document-open) · [Mac sideloading](https://learn.microsoft.com/en-us/office/dev/add-ins/testing/sideload-an-office-add-in-on-mac) | Checked 2026-12-05. Platform support can change independently of this project. |
| [6] | Draft save/close, EWS ID and native display caveats | [Microsoft MessageCompose](https://learn.microsoft.com/en-us/javascript/api/outlook/office.messagecompose) · [Microsoft Mailbox](https://learn.microsoft.com/en-us/javascript/api/outlook/office.mailbox) | Checked 2026-12-05. Mailbox requirements depend on the client and account. |
| [7] | Mailbox and Graph limits, attachment and account-specific acceptance | [Outlook source digest](digests/outlook.md) · [Microsoft Graph message resource](https://learn.microsoft.com/en-us/graph/api/resources/message?view=graph-rest-1.0) | Checked 2026-12-05. No live mailbox was accessed. |
| [8] | Crash-recovery interval and cleanup | [Microsoft Support, Recover files in Office for Mac](https://support.microsoft.com/en-gb/office/collab-files/recover-files-in-office-for-mac) | Checked 2026-12-05. Host-managed crash recovery. |

Recheck platform support before implementing an adapter and after an Office update. Rerun the destination and rollback tests on every build proposed for supported use. Priority for refresh is the Mac activation matrix, Outlook account support and observed native close behavior.
