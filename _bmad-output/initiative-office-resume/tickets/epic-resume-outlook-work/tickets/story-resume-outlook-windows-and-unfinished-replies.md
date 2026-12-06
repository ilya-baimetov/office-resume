---
id: 1
type: "story"
title: "Resume Outlook windows and unfinished replies"
covers: ["E02-REQ-01", "E02-REQ-02", "E02-REQ-03"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-outlook-work/epic-resume-outlook-work.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
after: []
hitl: true
risk: "high"
parent: "epic-resume-outlook-work"
refined: true
---

# Resume Outlook windows and unfinished replies

Restore the same unsent compose items and captured Outlook views in the correct account.

## Requirements

- **E02-REQ-01** — On Quit Office, Office Resume shall record open views and quit Outlook when every compose item is verified in its account’s Drafts folder.
- **E02-REQ-02** — When the user resumes, Outlook shall reopen the original editable draft in the same account and conversation.
- **E02-REQ-03** — Office Resume shall keep Outlook open when any compose item lacks a verified Drafts match.

## Verification

| Case | Action | Expected result |
|---|---|---|
| Saved draft and view | Prepare a disposable unaddressed draft containing formatted text and a file attachment. Record its account, identity and the open main views. Use both menu actions. | Reopen the same editable unsent item and original views. Compare recipient fields, formatting, attachment bytes and the last edit. Count prompts. |
| Saved draft, compose unavailable | Verify a saved draft and make native compose reopening unavailable. Quit, resume, then restore mailbox access and retry. | Outlook exits. The verified draft stays unsent and pending. The next Resume reuses the same mailbox item and keeps newer edits. |
| Reply identity | Create an unsent reply to a disposable mailbox conversation. Include a similarly titled unrelated draft. Repeat Resume after another edit. | The original account and thread match. The edit persists on the same reply. Neither a duplicate draft nor a sent message appears. |
| Unavailable or ambiguous | Make the mailbox unavailable or remove access to the compose identity during capture. | Keep the affected work open and usable. If the mailbox changes before resume, preserve its newer item. |

Run native checks in the existing macOS login with disposable fixtures. Record host versions, observed prompts (OKR-2), missing or duplicate items and editable content (OKR-1).

## Native evidence, 5 December 2026

The existing macOS login ran Outlook 16.119 (16.119.26120126) with a Gmail account. The integration test exercised the same prepare, pre-quit validation and recovery functions used by the menu. It confirmed process exit and a cold launch. [Native test](../../../../../Tests/OfficeResumeTests/OutlookSessionTests.swift) · [Adapter](../../../../../Sources/OfficeResume/OutlookSession.swift)

| Fixture | Observed result | Qualification |
|---|---|---|
| Unsent reply to a synthetic local EML | Outlook restored Mail, Calendar and one editable reply. The sending account, reserved-address recipient, subject, final body edit and quoted original matched. A second Resume retained one compose window. Independent Gmail checks found the same original draft ID exactly once and zero sent matches. | The parent message was a local EML. Linkage to a pre-existing server conversation still needs a mailbox-backed fixture. |
| Inline reply on the same draft | The main mail window exposed the reply inline. Outlook’s “Continue message in a separate window” action promoted its editor before capture. A cold-start Drafts selection also exposed the editable inline form. Resume promoted the matching item and verified its compose fields. | Exercised the English UI and original account’s Drafts. An unrecognized inline editor stays open. |
| Verified draft, compose temporarily unavailable | An early cold-start attempt completed the save and quit, then failed to reopen as the editor loaded. The checkpoint survived. Retry opened the same draft. Bounded startup and editor readiness checks were added and the native test passed with repeated Resume. | The standalone test did not instrument every transient prompt. |
| Earlier mailbox-only attachment fixture | After Outlook restart, an independent Gmail MIME read found the original draft, bold HTML and the original 32-byte text attachment. Its SHA-256 was `9cc70a440cb0a0ec893582be42e39b9ba7e922634a9162b864e6b86b90a23f9f`. | The editable native compose window exercised above contained the reply. The separate rich draft’s native attachment display still needs qualification. |
| Two open drafts, including an unaddressed rich forward | Outlook displayed a bold HTML marker and a named attachment in the native forward. The adapter verified both drafts, quit Outlook and reopened the other editable reply exactly once. After relaunch the Gmail Drafts view in Outlook listed one message. A Current Folder search returned zero matches for the rich forward. Independent provider reads found its same unsent item ID, identical complete MIME and all 36 attachment bytes, SHA-256 `3e1e1b4557d58a41100656366cdb6e5a61ebcb4ee8779d9000be9d5fb0613ce4`. Neither fixture appeared in Sent. | This exercised the user's verified-in-Drafts fallback. The bounded retry left the checkpoint byte-for-byte intact and kept the available reply open exactly once. The rich forward remained available through the provider. Native reopening for this item remains unverified. |

The test accepts a disposable Outlook subject and body marker. Offline cases exercise exact subject matching, including commas and near matches. [Earlier fixture provenance](../../../research-vba-free-office-recovery/digests/untitled-and-outlook.md) · [Native test](../../../../../Tests/OfficeResumeTests/OutlookSessionTests.swift)

## Signed menu acceptance

Outlook 16.119 on this Mac restored two editable compose windows, Inbox and Calendar from the same planned quit. Signed Office Resume build 20 captured both drafts in the Gmail account, quit Outlook, and reopened each draft exactly once in a new Outlook process. Each compose had its own persisted native window number. [Recovery plan and test history](story-resume-outlook-windows-and-unfinished-replies-plan.md) · [Signed menu harness](../../../../../Tests/native_changed_session.py)

| Fixture | Native result | Independent Gmail result |
|---|---|---|
| Reply to an actual Inbox conversation | Reopened the original reply with its recipient, bold final edit and attachment. A prior partial restore remained pending until the editable body became accessible. After a further edit, repeated Resume reused its window and kept the newer body. | One unsent reply remained on the original parent thread. The RFC Message-ID, In-Reply-To, References, To, empty Cc/Bcc and both attachment content and size matched. Outlook assigned a new provider revision and draft resource when editing. |
| Similarly titled unaddressed standalone draft | Reopened the separate rich draft in the same account with empty recipient fields and its attachment. | One standalone message remained on its own thread with empty To/Cc/Bcc and no reply headers. After quit and after resume, both fixtures’ complete MIME was byte-identical to their respective pre-quit baselines. Each attachment matched the original 47 bytes. Neither fixture appeared in Sent. |
| Unavailable capture | The earlier stalled Outlook instance stayed open with its editable reply while the three editors completed quit. | Gmail still had its prior draft revision and attachment. The user-authorized reset and fixture repair occurred before the successful menu run. |

The changed-host run observed zero Outlook prompts, sheet notifications and input delivered to Outlook during its two menu actions. The witness sampled both Outlook processes with no missing WindowServer samples or unidentified visible windows. Seventeen AX samples were incomplete. Evidence is scoped to this configured Gmail account, Office version and same-login relaunch. [Prompt witness](../../../../../scripts/observe-word-prompts.swift)

## References

[Parent epic](../epic-resume-outlook-work.md) · [Product requirements](../../../prd-office-resume/prd-office-resume.md#planned-restart-actions)
