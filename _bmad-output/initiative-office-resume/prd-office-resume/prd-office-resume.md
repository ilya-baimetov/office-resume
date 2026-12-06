---
title: Office Resume for Mac
template: prd
version: 1.6.1
status: final
created: 2026-12-04
updated: 2026-12-05
sources:
  - ../../brainstorm-office-session-recovery/ideas.md
  - ../../../README.md
---

# Office Resume for Mac

## Table of Contents

[Problem](#problem-and-users) · [Quit and resume](#planned-restart-actions) · [Success measures](#okrs) · [Scope](#scope-and-non-goals) · [Safety rules](#invariants) · [Shared terms](#shared-nouns-and-seams) · [Journeys](#journeys) · [Capabilities](#capabilities-matrix) · [Delivery order](#epic-map) · [Open decisions](#deferred-decisions-and-risks)

## Problem and users

A planned app relaunch or Mac restart can interrupt work across Word, Excel, PowerPoint, and Outlook. After restart, finding recent files does little for an untitled workbook or an unfinished email reply. The user wants to resume editing the work that was open just before the app quit or the Mac restarted. The first user is the owner of this Mac. [User priorities](../../brainstorm-office-session-recovery/ideas.md)

The prototype reopened saved local documents in all three editors. It restored their window frames in a disposable-file test. A simulated boot exercised the monitor. Live untitled recovery and restoration after a physical Mac restart remain unproven. Outlook saved a disposable draft with an attachment, but the adapter could not identify it from the open compose window. [Prototype and evidence](../../../README.md)

## Planned restart actions

The user opens Office Resume in Finder and controls it from a persistent macOS menu bar item. Quit Office and Resume Office are menu actions. The Open at Login menu setting optionally launches the same app when the user signs in.

| Action | Required behavior | Completion check |
|---|---|---|
| **Quit Office** | Save changes in named documents to their original files. Record the running apps and windows, capture Outlook work, and save as much editable content as the host can recover from each untitled document. Quit every captured app without save dialogs, filename requests, or confirmation. | All captured apps have exited. The saved session survives a Mac restart. |
| **Resume Office** | Reopen the apps that were running and restore their windows and contents from the latest session saved by **Quit Office**. Reuse matching windows if the user has already reopened an app. | Each window has an outcome. Named files reopen with the saved edits. Reopen the recovered untitled content directly. Apps that were closed stay closed. |

**Outlook drafts.** Quit Outlook when every open compose item, including replies, is verified as saved in the correct account’s Drafts folder. Verification must identify the unsent item and its latest saved content. A compose window that cannot reopen automatically does not prevent this quit. Resume Office reopens the same editable item when possible and keeps the remaining compose windows pending for retry. Preserve newer mailbox edits. Leave Outlook open if any draft cannot be verified.

The saved state includes edits made since the last file save and work that has never had a filename. A periodic checkpoint that predates the last edit cannot satisfy a planned quit. After an intentional **Quit Office**, the session stays closed until the user selects **Resume Office**. An independent Office update or Mac restart may occur between the two actions.

**When capture or quit fails.** Attempt each named save independently. Keep successful saves if another item fails. Report a failed named save or unprotected Outlook draft and leave the affected work open. Use a whole-document capture for untitled work when available. If it fails, keep the recoverable content and restore it directly, without a separate user-facing report. If an app refuses to quit after capture, keep the new checkpoint and report which app is still running.

## OKRs

**Objective.** Resume work after a planned restart with all required work editable. The following bands define acceptance. Measure app relaunch and Mac restart separately.

| ID and measure | Passable | Good | Excellent | Evidence |
|---|---|---|---|---|
| **OKR-1 — Complete planned recovery** | Named files and required Outlook fixtures pass once per restart path. Record untitled outcomes separately | Repeat both paths with all four apps open together | Repeat across the declared supported host versions and account types | Compare a pre-restart inventory with the reopened items and their final edits. Count missing and duplicate items separately. |
| **OKR-2 — Effort to resume** | One Quit Office action and one Resume Office action, with zero intervening questions | Repeat with all four apps open and unsaved work in each | Repeat across supported configurations | Count actions and prompts during the two commands. Any save or discard prompt fails the planned quit test. |

The two commands are the planned workflow. Automatic recovery on ordinary app relaunch or login must respect an intentional **Quit Office**. A skipped mandatory fixture fails the run. A safety-rule violation fails the run even when every window opens. Keep only content-free outcome counts for any field measurement.

## Scope and non-goals

| App | Required recovery after a planned restart | Observable acceptance example |
|---|---|---|
| Word | Open document windows, including a saved document with later edits and an untitled document | Reopen the original named file with the last saved passage and formatting. Continue typing and save to the same file. Bring back as much of the untitled document as possible, including formatting and content outside the main body. |
| Excel | Open workbook windows, including changed and untitled workbooks | Reopen the edited formula and its referenced cells. Change an input and observe recalculation. |
| PowerPoint | Open presentation windows, including changed and untitled presentations | Reopen the edited slide and its objects. Edit the text in the original shape. |
| Outlook | Open Outlook windows and unfinished drafts, including replies | Resume an unsent reply in the correct account and conversation. Inspect recipients, formatted body and attachment bytes. Continue editing. |

Untitled fidelity is best effort across the three editors. For every restored untitled document, the first ⌘S must open the host’s Save dialog. Preserve the original Word template and remove the temporary transfer file after successful restore. Include clean saved documents alongside changed and untitled fixtures for each editor. Preserve window placement on the same display configuration. Test both commands in the same login session and across a Mac restart. Crash recovery uses the last usable checkpoint and is best effort. Broader distribution, other Office apps, and a design system are outside this initiative.

## Invariants

- **INV-1 — Preserve newer work.** IF a newer original or draft exists, THEN Office Resume shall preserve that version.
- **INV-2 — Keep mail unsent.** The restore operation shall leave every recovered draft unsent.
- **INV-3 — Safe retry.** The restore operation shall reuse an identifiable open item when the user repeats recovery.
- **INV-4 — Honest coverage.** IF an item's identity or content is uncertain, THEN Office Resume shall report that item as unresolved.
- **INV-5 — Save before quitting.** Office Resume shall save named edits to their originals, protect required Outlook work, and retain the best available editable copy of untitled work before planned quit.
- **INV-6 — Preserve intentional quit.** After **Quit Office**, Office Resume shall suspend automatic restoration of that session until the user selects **Resume Office**.

These are engineering safeguards. A recreated copy may be useful if the original is unavailable. It counts as a complete reply recovery only when the account, conversation, content and editability survive.

## Shared nouns and seams

| Term | Meaning | Authority |
|---|---|---|
| Session | Running apps, their windows, and editable items captured together before quit | Office hosts expose the live state. Office Resume records the inventory. |
| Item | One document, workbook, presentation or mail item. Multiple windows may display it. | Editor or Outlook account |
| Window | One view associated with an item or an Outlook view | Office host and macOS window session |
| Checkpoint | A durable record sufficient to recover an item to a known editing state | Office Resume records capture results and any native references. |
| Restore result | Per-item outcome, including unresolved work | Office Resume, reconciled against the live host |

Office owns editable content and mailbox identity. macOS owns login, permissions and window placement. Quit Office captures the final edits on demand. Background checkpoints support recovery when an app exits before that capture. If the Mac restarts with Office still open, the login monitor attempts to reopen work from the last usable checkpoint.

## Journeys

| ID | Starting point | Expected finish |
|---|---|---|
| **UJ-4 — Quit and resume Office** | Select **Quit Office** while Office work is open. Optionally update Office or restart the Mac. | Select **Resume Office**. All captured apps return to the latest saved session, with named edits persisted and recovered untitled content available to edit. |
| **UJ-1 — Relaunch an Office app** | An Office app exits without a completed Quit Office capture and subsequently relaunches. | Office Resume reopens items from the last usable checkpoint and identifies unresolved work. Unaffected apps keep their windows. |
| **UJ-2 — Restart the Mac** | The user selects Quit Office and then restarts the Mac. | The session stays closed at login. Resume Office restores the saved windows, including untitled work and unsent replies. |
| **UJ-3 — Office crash** | An Office app exits before a final capture. | The user can recover available checkpoints and see which work may be missing or stale. |

## Capabilities Matrix

| ID | Capability | Owning Epics | OKRs Moved |
|---|---|---|---|
| CAP-1 | Resume an editable document with its final pre-restart changes | E01 | OKR-1, OKR-2 |
| CAP-2 | Resume Outlook windows and editable drafts in the correct account | E02 | OKR-1, OKR-2 |
| CAP-3 | Quit and resume the complete Office session, including across Mac login | E03 | OKR-1, OKR-2 |

## Epic map

### E01: Resume documents after relaunch

Start here. Recover a changed saved Word document and an untitled Word document through one controlled relaunch. Compare the final edit and formatting in Word. Repeat in Excel and PowerPoint with their native acceptance examples. This establishes editable recovery for CAP-1 before integrating all four apps.

### E02: Resume Outlook work

Test the existing unaddressed draft first. Record its account, body formatting and attachment checksum, close its compose window, reopen it, and compare in Outlook. Record which Outlook windows expose a usable identity. Then extend to an actual reply and confirm conversation association. This work on CAP-2 can proceed alongside the editor tests.

### E03: Resume the whole session

Deliver **Quit Office** and **Resume Office** across the four apps. Test both commands with and without a physical Mac restart using disposable work. Inject a failure on another item and check that previously saved named originals retain their edits. Check that the monitor leaves an intentionally closed session alone at login. Repeat restore to check for duplication. Exercise a missing file, unavailable mailbox, permission denial and a crash during checkpoint writing. Count best-effort crash outcomes separately.

## Deferred decisions and risks

| ID | Decision or risk | Who resolves it and when |
|---|---|---|
| OQ-1 | Can one Quit Office action capture final edits in every document, including untitled files, without a per-document action or save prompt? | Engineering makes a distinctive edit immediately before quitting Word and checks the recovered copy after relaunch during E01. |
| OQ-2 | Can Outlook reopen the same editable reply across restart in the configured account? Its compose window exposed no scriptable item in the first live test. | Engineering tests the existing disposable draft in E02 before choosing an Outlook integration. |
| OQ-3 | Which file locations, Office versions, Outlook views and account types can the release claim? | Engineering records the tested configurations. Product publishes coverage after E03. |
| OQ-4 | Where should private recovery copies live, and when should old copies expire? | Engineering proposes storage, access and retention during E01. Product settles retention before routine use with personal documents or email. |

Prioritize native in-place saves for named documents through Quit Office and Resume Office. Track untitled fidelity separately. Outlook draft recovery remains essential.
