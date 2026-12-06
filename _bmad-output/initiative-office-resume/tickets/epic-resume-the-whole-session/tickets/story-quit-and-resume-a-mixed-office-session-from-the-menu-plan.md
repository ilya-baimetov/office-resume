---
title: "Quit and resume a mixed Office session from the menu"
ticket: 1
status: done
lenses_ran: [quick]
covers: ["E03-REQ-01", "E03-REQ-02", "E03-REQ-03", "E03-REQ-05"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-the-whole-session/epic-resume-the-whole-session.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
---

## Implementation and acceptance

The menu calls the four-host coordinator. It records staged hosts, publishes the captured session before quit, and uses per-host progress on Resume. Named file window layout is checked on replay. [Implementation](../../../../../Sources/OfficeResume/PlannedOfficeSession.swift)

Record an end-to-end run through the shipping menu with all four hosts, final named edits, untitled fixtures and an Outlook reply. Count prompts and duplicate windows, then repeat Resume after further edits. [Current story](story-quit-and-resume-a-mixed-office-session-from-the-menu.md)


The mixed native coordinator run passed on 5 December 2026 with all four hosts. Three named originals contained their final edits on disk, three recovered untitled documents were editable and pathless, and the Outlook reply and both main windows reopened. A live inspection of the installed 0.3.2 menu found Quit Office, Resume Office and Pause Monitoring enabled. The four-host fixture still needs to exercise both menu commands and check prompts and retry. [Mixed fixture](../../../../../Tests/native_mixed_session.py)

### Failure verification, 5 December 2026

Six [session coordinator tests](../../../../../Tests/OfficeResumeTests/PlannedSessionTests.swift) passed. The write-failure test forced a real checkpoint publication error and counted zero calls to stop a host. The independent-failure test observed the durable ledger from inside the stop callback, injected a Word quit refusal and a conflicting Excel staging marker, and verified that PowerPoint still received its quit request. The conflicting marker survived and both failed hosts were eligible on retry. The stop callbacks in these two tests are controlled test doubles.

### Automation permission onboarding

The user observed the first set of macOS Automation consent dialogs during Quit Office. Move the first requests into the interactive installer. Ask from the installed Office Resume process with Apple's supported AEDeterminePermissionToAutomateTarget API. Check existing grants without prompting and preserve grants during updates. Explain macOS consent per receiving app. Offer an explicit choice before launching any closed Office hosts, respect a pending intentional quit, and do not reset existing grants or alter Accessibility, login preferences or the user's documents. Include tests for already allowed, denied, closed and missing hosts. Use the current per-user signed app and no runtime command-line interface.

Installed 0.3.11 (14) through the signed disk image on this Mac. The review checkbox was selected in Setup. After installation, the installed menu app reported Allowed for Word, Excel, PowerPoint and Outlook. Its code directory hash matched the bundled payload. No additional consent or administrator prompt was required. Four unit tests exercise grant handling. The disposable installer fixture verified that Launch Services passed review mode only for the requested install. A fresh denial or grant was not forced on the user’s account.

### Review triage log

| Finding | Verdict and disposition |
| --- | --- |
| Regular commands could prompt if onboarding was skipped. | High. Both menu commands require a silent check before automating each host. |
| The default action did not explain the sequence of macOS dialogs. | Medium. Name the access request and explain one dialog per selected host. |
| A staging marker without a usable inventory could prevent permission repair. | Medium. Apply the intentional-quit protection to recoverable checkpoints. |
| A permission-only launch could replay old windows after restarting the menu app. | Medium. Record that host instance when observing the permission-only launch. |
| First consent on a fresh personal account remains unverified. | Verified testing limitation. The installed app read four existing grants and the new-install path has isolated tests. |
| The physical restart witness accepted a subset of the hosts. | High. Require all four hosts before and after the restart. A Word-only specimen now fails the witness. |

The signed follow-up build 0.3.12 (15) checks each running target without requesting consent before Quit Office or Resume Office can script it. A missing grant leaves that host's work available and directs the user to Setup. Explicit Resume can start an originally captured host to check its authorization. The install preserved the signing identity and the installed code hash matched the disk image. The full Swift suite ran 42 tests with zero failures and four opt-in native fixtures skipped.

The following four-host run used a provider-backed reply with an attachment and a similarly titled control draft. Outlook was tracking its View menu during capture and stopped replying to Apple events. The command preserved the live draft, saved and closed the three editors, and published their checkpoints. Selecting Resume reopened the three editors and the original saved workbook. This is a partial-failure observation, not a passing four-host run. Independent UI observers reported zero Office prompts before the fixture deadline.

### Repeat Quit and prompt verification

A targeted native run in Word, Excel and PowerPoint 16.119 changed the file permissions after editing a disposable named document. Each adapter refused both Save and Close. All three originals retained their previous bytes, and the edited content remained open. The harness verified the live content and discarded only its own fixture during cleanup. [Read-only editor fixture](../../../../../Tests/native_readonly_editors.py)

A failed prompt observer now fails the menu test. A regression run sampling only one Word process during a two-process test was correctly rejected. A quit-only restart preparation expects one process per host. A coordinator test also verifies that retry refreshes the open named window layout while preserving entries for documents the earlier Quit already closed. [Prompt witness](../../../../../Tests/menu_prompt_witness.py) · [Coordinator tests](../../../../../Tests/OfficeResumeTests/PlannedSessionTests.swift)

### Installed menu recovery, build 22

On macOS 27.2.1 with Office 16.119, one Quit Office closed all four hosts. The final edit was present on disk in each named editor fixture. One Resume Office reopened the three named fixtures, three editable pathless fixtures, the existing OneDrive workbook, Inbox, Calendar and both original editable drafts. All four host launches matched their recovery receipts. Both Gmail drafts retained their exact unsent MIME content, including both attachments and the reply's thread headers.

The four prompt observers saw zero prompts, sheet notifications, dialog notifications or user input. Excel exposed one unidentified WindowServer surface during an incomplete Accessibility sample. Its prompt witness was inconclusive. Independent native content verification passed on the same saved session.

When PowerPoint started closed and Word had zero documents and zero windows, all three captured hosts quit. Word originally opened its template chooser on relaunch. Build 22 dismisses the native DocStage chooser only for a newly launched editor captured without documents or windows. Replaying the retained generation restored Word with zero windows. PowerPoint stayed closed during the changed-host check, and repeated Resume preserved the newer Excel value 43 and calculated 86 with no duplicate workbook. One early repeat encountered a transient Word Automation readiness timeout. The next explicit Resume succeeded.

The same four-app fixture also passed after a physical reboot on build 22. Quit Office before restart and Resume Office after login required no intervening action inside Office. All seven editor documents and the four expected Outlook windows returned. A second Resume preserved the native content and counts. The cold Excel witness saw one unclassified surface. The four-host repeat had zero unidentified windows, prompts or input. [Restart evidence](story-resume-the-saved-session-after-mac-login-plan.md)
