---
type: initiative
title: Office Resume
parent: none
sources: [_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md]
companions: [_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md, _bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md, _bmad-output/initiative-office-resume/research-vba-free-office-recovery/research-vba-free-office-recovery.md]
okrs: ["OKR-1", "OKR-2"]
risk: high
---

# Office Resume

## Outcome

The Mac user can quit the running Office apps and resume the last saved editing session after a planned restart.

## OKRs

**Objective.** Resume work after a planned restart with all required work editable. The following bands define acceptance. Measure app relaunch and Mac restart separately.

| ID and measure | Passable | Good | Excellent | Evidence |
|---|---|---|---|---|
| **OKR-1 — Complete planned recovery** | Named originals and essential Outlook fixtures pass each restart path. Measure untitled recovery separately | Repeat both paths with all four apps open together | Repeat across the declared supported host versions and account types | Compare a pre-restart inventory with the reopened items and their final edits. Count missing and duplicate items separately. |
| **OKR-2 — Effort to resume** | One Quit Office action and one Resume Office action, with zero intervening questions | Repeat with all four apps open and unsaved work in each | Repeat across supported configurations | Count actions and prompts during the two commands. Any save or discard prompt fails the planned quit test. |

## Capabilities

| ID | Capability | Owning Epics | OKRs Moved |
|---|---|---|---|
| CAP-1 | Resume an editable document with its final pre-restart changes | E01 | OKR-1, OKR-2 |
| CAP-2 | Resume Outlook windows and editable drafts in the correct account | E02 | OKR-1, OKR-2 |
| CAP-3 | Quit and resume the complete Office session, including across Mac login | E03 | OKR-1, OKR-2 |

## Invariants

- **INV-1 — Preserve newer work.** IF a newer original or draft exists, THEN Office Resume shall preserve that version.
- **INV-2 — Keep mail unsent.** The restore operation shall leave every recovered draft unsent.
- **INV-3 — Safe retry.** The restore operation shall reuse an identifiable open item when the user repeats recovery.
- **INV-4 — Honest coverage.** Keep uncertain identities distinct. Restore available untitled content directly without a separate report.
- **INV-5 — Save before quitting.** Persist named edits in place, keep the best available untitled content, and protect unfinished Outlook work before closing.
- **INV-6 — Preserve intentional quit.** After **Quit Office**, Office Resume shall suspend automatic restoration of that session until the user selects **Resume Office**.

## Done when

- Every mandatory fixture passes in native Office after both an app relaunch and a Mac restart.
- One Quit Office and one Resume Office suffice, with zero intervening questions. A failed named save or unprotected draft leaves the affected work open. Other successful saves remain durable. Quit Outlook when every compose item is verified in its account’s Drafts folder, including when reopening its compose window needs a later retry.

## Boundaries

Office updates run independently. Crash recovery uses available checkpoints. Supported host configurations are established by native tests.

## Notes

Decision: 2026-12-05. Retain document, Outlook and session epics. The current PRD governs named saves, best-effort untitled recovery and menu-only control. The architecture and VBA-free research supply implementation evidence. Earlier host-guard proposals are historical design alternatives.

## Delivery status

The three document recovery stories passed their native app-relaunch checks. In installed build 19, one Quit Office and one Resume Office recovered all three editors, including an existing OneDrive workbook. The reply stayed unsent and editable after Outlook relaunched. Build 20 verified the same editable Outlook reply on retry and preserved a later edit on another Resume. The two-draft test subsequently restored the rich standalone draft and the reply together. Build 22 restored the four-host session and preserved a later Excel edit on repeat Resume in the changed-host case. The physical restart with Open at Login enabled passed on build 22. All six stories are complete. The user waived the separate disabled-login sign-in on December 6, 2026.

### Installed menu acceptance, build 19

On macOS 27.2.1 with Office 16.119, all four original processes exited. Each editor's named fixture contained the final edit on disk before Resume. Direct native reads after Resume identified the three named fixtures and three pathless fixtures with the expected values, plus the original OneDrive workbook. Each editor recorded successful recovery. The test also exercised an Outlook reply under the same two menu actions.

| Editor | Processes sampled | Incomplete Accessibility samples | Unidentified visible windows | Observed prompts, sheet events, dialog events and user inputs |
| --- | ---: | ---: | ---: | --- |
| Word | 2 | 19 | 0 | 0 each |
| Excel | 2 | 18 | 0 | 0 each |
| PowerPoint | 2 | 16 | 0 | 0 each |

The observer covered capture, native exit and relaunch. WindowServer identified the visible windows when an Accessibility read was incomplete. The host-specific tests also exercised native first Save, retry after edits and read-only originals. [Menu fixture](../../Tests/native_mixed_session.py) · [Prompt observer](../../scripts/observe-word-prompts.swift) · [Read-only originals](../../Tests/native_readonly_editors.py)

| Epic | Story | Native evidence and remaining work |
| --- | --- | --- |
| Document recovery | [1.1 Word](tickets/epic-resume-documents-after-relaunch/tickets/story-quit-and-resume-edited-and-untitled-word-documents.md) | Three menu-restored documents retained exact frames. Bold text, header, template, first Save, newer original and subsequent live edit passed. |
| Document recovery | [1.2 Excel](tickets/epic-resume-documents-after-relaunch/tickets/story-quit-and-resume-edited-and-untitled-excel-workbooks.md) | Three fixtures and an existing OneDrive workbook reopened. The formula recalculated and first Save passed. Build 13 verified the available screen width on retry. |
| Document recovery | [1.3 PowerPoint](tickets/epic-resume-documents-after-relaunch/tickets/story-quit-and-resume-edited-and-untitled-powerpoint-presentations.md) | The three presentations matched their frames. Both slides, editable shape text, first Save and retry passed. |
| Outlook recovery | [2.1 Outlook windows and drafts](tickets/epic-resume-outlook-work/tickets/story-resume-outlook-windows-and-unfinished-replies.md) | Quit verified the real reply in Drafts. Independent mailbox reads after quit and reopen retained its complete MIME and attachment. Build 20 confirmed the same compose and preserved another edit on repeat Resume. The changed-host cold launch reopened both this reply and a separate unaddressed draft exactly once, with Inbox and Calendar. Both complete messages and attachments matched the pre-quit mailbox copies byte for byte. |
| Whole session | [3.1 Quit and Resume from the menu](tickets/epic-resume-the-whole-session/tickets/story-quit-and-resume-a-mixed-office-session-from-the-menu.md) | Build 22 restored all four hosts, seven editor documents and four Outlook windows. The changed-host run covered empty Word, closed PowerPoint and a newer Excel edit. A transient Excel surface remained unidentified during prompt sampling. |
| Whole session | [3.2 Resume after login](tickets/epic-resume-the-whole-session/tickets/story-resume-the-saved-session-after-mac-login.md) | Real restart passed with Open at Login enabled. One resident process held the session until explicit Resume, then all four hosts and the verified content returned. The user waived the disabled-login sign-in. |

## References

[Final product requirements](prd-office-resume/prd-office-resume.md)
