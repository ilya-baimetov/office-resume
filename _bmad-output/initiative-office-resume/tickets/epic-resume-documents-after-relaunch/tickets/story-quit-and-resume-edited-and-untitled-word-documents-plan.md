---
title: Quit and resume edited and untitled Word documents
type: feature
ticket: 1
created: 2026-12-04
status: in-progress
baseline_revision: '5285e05dda93c2727ae0f1b39b20b56e84c7fef4'
route: full
route_source: auto
risk: high
review: quick
review_source: pinned
lenses_ran: [quick]
review_loop_iteration: 0
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-documents-after-relaunch/epic-resume-documents-after-relaunch.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md"]
---

# Word planned quit and resume

<frozen-after-approval>

## Intent

**Traces:** E01-REQ-01, E01-REQ-02, E01-REQ-03, E01-REQ-04, E01-REQ-05, E01-REQ-06, OKR-1, OKR-2.

One Quit Office command captures two Word windows, including the edit immediately before quit. One Resume Office command reopens the windows in Word with distinct editable content and original formatting. One-time installation and permission grants precede the two-command test.

## Boundaries and constraints

**Always:** INV-1 preserves newer originals. INV-3 requires safe retry. INV-4 identifies unresolved documents. INV-5 commits the complete session before any quit. INV-6 suppresses the monitor's automatic restore until explicit resume.

The public command must detect other running Office apps and leave the session open until their adapters are available. Scope this story to Word, local DOCX and never-saved documents, one window per document, and an unchanged display configuration. Keep the prior complete checkpoint and the user's live work available on failure.

For a named document whose on-disk original is unchanged, restore its edits as unsaved changes attached to the original. Resume must leave the bytes on disk untouched. Command-S must save to the original. When the original has changed, preserve it and open an identifiable editable recovery copy. Verify the on-disk bytes before and after a native Word save.

## Inputs and expected outcomes

| ID | Scenario | Observable result |
|---|---|---|
| E01-REQ-01, INV-5 | Distinct bold edits immediately before Quit Office | Both packages contain their final edits before Word receives a quit request. |
| E01-REQ-02, OKR-2 | Every document captured and still current | Word exits. Zero save, filename or confirmation prompts. |
| E01-REQ-03, INV-6 | Resume after intentional quit | Word stays closed until Resume Office and then reopens the two editable windows in their recorded positions. |
| E01-REQ-04, INV-4 | Second export fails, becomes stale, or cannot be associated with its window | Identify the affected document, keep Word open, and retain the last complete session. |
| INV-1, INV-3 | A newer original exists, or resume is repeated after further editing | Preserve the newer original and the open edits. Do not duplicate the recovered windows. |
| E01-REQ-05, E01-REQ-06, OKR-1, OKR-2 | Native fixture run | Record Word and macOS versions, final markers, formatting, editability, placement, missing and duplicate windows, action and prompt counts. |

</frozen-after-approval>

## Code map

- `Sources/OfficeResume/main.swift` owns the command dispatcher, Accessibility window inventory, geometry and saved-file restore.
- `Sources/OfficeResume/Monitor.swift` can reopen a saved file on launch. It must recognize a pending intentional quit across processes.
- `AddIn/checkpoint.js` exports a whole editable package through Office.js. The current timer runs only after a user enables it in a particular pane.
- `AddIn/serve.py` checks loopback pairing, ZIP integrity and package format. Its latest/previous files belong to a single pane lifetime. A planned quit needs a complete generation spanning every document.

## Tasks and acceptance

- [x] Prove and implement one Word-wide integration for on-demand capture of every document. Word's global template reads each document's whole Flat OPC package twice before publication.
- [x] Validate and stage packages privately, record their original paths and window positions, and publish a complete generation. Monitor, quit and resume coordinate through the command lock.
- [x] Expose the three public operations for setup, planned quit and resume. Reconcile windows on retry, preserve newer originals and recover never-saved content into an editable working copy.
- [ ] Complete the physical Word-only quit and relaunch with the public-command fixture harness. The mixed session exercises refusal, native whole-document capture and native resume separately.

## Design notes

Native Word 16.119 rejected both document-duplication probes with Apple event error -10006 on macOS 27.2.1. The disposable documents were closed individually. Word and the other Office apps remained running. Save As changes the live document's file association and is unsuitable for staging a multi-document capture. The existing compressed export is a candidate until the two-document live test proves command-driven access. The repository worktree baseline above snapshots the existing prototype separately from the user's untracked files.

## Verification

Run `swift build -c release`, `swift test`, and `/usr/bin/python3 -B -m unittest discover -s Tests -p "*test.py"`. Use `uv run scripts/verify-word-session.py save-path` for the original-save probe. On a dedicated Word-only test login, use `uv run scripts/verify-word-session.py round-trip .build/release/office-resume` for the public-command round trip. Compare real Word windows with the [story's verification table](story-quit-and-resume-edited-and-untitled-word-documents.md#verification). A passing simulated export does not establish native acceptance.

## Implementation notes

- The user confirmed original-path save semantics. In Word 16.119 on macOS 27.2.1, the native save probe restored a formatted body edit in memory and verified the original DOCX checksum before sending ⌘S. The saved original contained the bold marker.
- The command-driven capture probe exported two distinct whole-document Flat OPC packages, including a dirty named file and an untitled file. Independent startup, durable storage and rehydration are separate checks.

A real Word-authored global template supplied the capture hook and the read-only verification used after an interrupted restore. Native resume used a committed disposable session built from the production probe packages. Word remained running while the tester closed only the disposable documents. Native evidence covers dirty and clean originals, recovered untitled content, frames, retry after additional edits, interruption and a newer original. An early experimental template caused Word to exit during testing. Word was relaunched and restored to its initial empty workspace. The final native template loaded successfully; the temporary registration, bridge, session data and test documents were removed.

## Outstanding native acceptance

On this Mac the public Quit Office command correctly refused while Excel, PowerPoint and Outlook were running. The release build succeeded in the project checkout. All 11 Swift and 21 Python tests passed, and the standalone native ⌘S probe passed. The ticket remains in progress pending the observed Word-only quit/relaunch in a disposable login. Record versions, window count, action count and observed prompt count before closing the ticket.

## Plan change log

## Review triage log

The first code review identified recovery after interrupted attachment, recapture after an unsuccessful quit, initial Automation consent, detection of mixed-content XML edits, stable window association on retry, empty-window grace after a resumed Word process, manifest validation before quit and prompt counting during native acceptance. The public round-trip harness now observes Word modal windows and intervening input. Monitor regression checks exercise a complete watch pass on a disposable history. Source changes add Automation setup, pre-commit frame validation, semantic checks for mixed XML text, durable per-window receipts, and a replay journal. A pending capture can be superseded in the same Word process only when every previously captured item is accounted for. A still-clean original after an interrupted attachment can be retried once its path, live window and stored fingerprint are verified. Dirty divergent content is preserved.
