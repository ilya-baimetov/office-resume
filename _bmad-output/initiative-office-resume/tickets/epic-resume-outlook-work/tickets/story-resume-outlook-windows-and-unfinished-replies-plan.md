---
title: "Resume Outlook windows and unfinished replies"
ticket: 1
status: done
baseline_revision: 8ac0e5e40a8c64c19137b742942f44366d0532a4
covers: ["E02-REQ-01", "E02-REQ-02", "E02-REQ-03"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-outlook-work/epic-resume-outlook-work.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
---

## Implementation and acceptance

Planned quit verifies supported draft windows in the correct account’s Drafts folder. Outlook can quit once every compose item is verified. A compose window that cannot reopen remains available for retry. [Implementation](../../../../../Sources/OfficeResume/OutlookSession.swift)

Native fixtures confirmed a saved standalone draft with an attachment and a saved reply after Outlook restart. The earlier reply fixture used an EML as its parent. Verify an actual mailbox conversation, recipients and attachment bytes through both menu actions and retry. [Native fixture evidence](../../../research-vba-free-office-recovery/digests/untitled-and-outlook.md) [Current story](story-resume-outlook-windows-and-unfinished-replies.md)

### Active acceptance run

Implement and test the remaining native Outlook restore and retry criteria. Begin with offline adapter, fixtures, and tests. The editor acceptance run owns the interactive Mac until handoff. Coordinate before manipulating Office, rebuilding the installed app, or using the signed menu. Use disposable drafts, preserve existing windows, and keep every message unsent. Record which claims the installed app actually verifies.

### Partial restore retry

Resume records the native window number and Outlook launch time immediately after each successful compose recovery. Records are scoped to the exact checkpoint and its window index. A retry can reuse that verified compose window after body or recipient edits while a different draft is still pending. The original capture stays intact. A changed mailbox item without a matching native identity remains unresolved.

The offline Outlook suite passed its exact-subject and retry-identity tests. A different checkpoint, item index, window number or process launch cannot reuse the receipt. The two fixture-dependent tests were skipped in that run. [Adapter](../../../../../Sources/OfficeResume/OutlookSession.swift) · [Tests](../../../../../Tests/OfficeResumeTests/OutlookSessionTests.swift)

### Mailbox-backed native fixture, 5 December 2026

A disposable EML with a unique RFC Message-ID was imported into Apple Mail and copied to the connected Gmail Inbox. A Gmail read confirmed the incoming message and its attachment before Outlook opened it. Outlook 16.119 then created an inline reply to the **mailbox row**, promoted it to a compose window, and attached the 47-byte fixture file. The original Mail and Calendar views stayed open.

Gmail identified a single reply draft in the parent thread, with the parent RFC Message-ID in both In-Reply-To and References. To contained the reserved fixture address, Cc and Bcc were empty, the HTML contained bold text, and the attachment SHA-256 was `1c390e5f99a42db8705ade1311b75a3153905e0fe760504ddc78fe6def0bf3f7`. A similarly titled unaddressed draft had a separate thread. The Sent search had zero fixture matches. Native Outlook displayed the last edit before the menu run. Gmail's pre-quit MIME observation still showed the earlier body, so a post-quit provider read is required to establish persistence of that edit.

**Installed menu outcome.** Quit Office in signed 0.3.12 attempted the mixed fixture. The Outlook scripting child stalled in capture. Sampling showed the Outlook main thread in AppKit menu tracking while Accessibility still returned the editable reply, Mail and Calendar. Closing the visible Draft menu through Accessibility removed that menu from the accessibility layout, but a subsequent three-second native Apple-event read still timed out. The editor inventories were published. The Outlook generation had no published draft inventory, and Outlook and its reply stayed open. The post-attempt Gmail read still found the same draft resource, RFC identity, parent thread, recipient and attachment checksum. It still lacked the final bold marker visible in the native editor. This run did not demonstrate native quit/reopen or prompt-free recovery for a mailbox-backed reply.

**Automation deadline.** The source now drains each scripting child's output while it runs and stops the helper after 15 seconds for capture or preparation and 40 seconds for planned restore. The reported failure leaves the original Outlook process intact and allows other hosts to finish. A regression test used a sleeping child and a 200 ms deadline. The Outlook suite ran three offline cases successfully and skipped the two live-fixture cases. The new timeout was tested with the controlled process after the installed 0.3.12 run. [Adapter and deadline](../../../../../Sources/OfficeResume/OutlookSession.swift) · [Regression tests](../../../../../Tests/OfficeResumeTests/OutlookSessionTests.swift)

The helper timeout shipped in locally signed Office Resume 0.3.13 (16). The app and its DMG payload passed signature verification. The complete Swift suite ran 43 tests with five environment-dependent skips and zero failures. The native full recovery with the mailbox-backed reply remains pending.

### Capture and retry checks

New captures record the native compose font runs and attachment names Outlook exposes. Reconciliation checks both alongside the body and recipient fields. A saved native window receipt permits later edits on retry. A compose without that receipt must also match the original account’s Drafts list. The adapter rechecks the selected row immediately before opening it and requires a native window number before declaring the reopened compose successful. The scriptable path rejects an item outside Drafts or a read-only message window.

A read-only test on the Gmail-backed reply found the final text, native font fingerprint and attachment name. The suite also tested a formatting-only change, a missing attachment, older checkpoints and a scriptable read-only window. After the visible menu was dismissed and Outlook hidden and shown, a five-second window query still timed out. A focused Command-S left the server draft on its earlier revision. The native editor remained open. Independent reads confirmed the original parent thread, recipient and all 47 attachment bytes. The fixture directory contains the provider MIME, native attributed text and a verified local reconstruction for recovery.

### Mailbox reply through the signed menu

The user authorized resetting the stalled Outlook process after the fixture backup was verified. Outlook reopened Inbox and Calendar. The original mailbox reply was reopened from Drafts and edited in place. Its 13 native attributed-text runs matched the backup. Gmail confirmed the bold final edit, the same RFC Message-ID and parent thread, the reserved To address, empty Cc and Bcc, and the original attachment bytes. Outlook's save changed the provider's draft resource ID. The post-sync resource and its complete MIME became the baseline for the menu run.

Signed Quit Office captured those three Outlook windows and all four Office processes exited. After exit the same Gmail draft resource still contained byte-identical MIME, including the attachment. A separate near-title draft remained on its own thread. The fixture search returned zero sent messages.

On the first cold Resume the reply opened, but its background WebKit accessibility tree had no editable body. The app kept it pending. Raising the compose exposed the original body and all 13 native style runs. The source now focuses the identified new compose before reading its editor. A test against a private copy of the published checkpoint recovered it twice with one native window receipt. Signed build 20 completed the pending restore. Its provider MIME still matched the post-quit result byte for byte.

A second bold edit was made in the restored reply. Repeating signed Resume preserved the recorded native window, the body, recipients and all 17 observed style runs. Gmail returned one matching draft with that edit in bold, the same RFC Message-ID and parent thread, and identical attachment bytes. The provider assigned a new draft resource on save. All four prompt observers recorded zero prompt appearances during the repeat. Their two-launch criterion did not apply to this single-launch retry.

The separate near-title control was also opened from the same account’s Drafts folder. It remained unaddressed and now contained a bold marker and a copy of the fixture attachment. Pre-quit provider reads verified its own thread, absence of reply headers, empty To/Cc/Bcc, marker formatting and all 47 attachment bytes. Neither fixture appeared in Sent.

**Two-draft cold relaunch passed.** In the changed-host menu run, signed build 20 captured and verified both drafts before quitting Outlook. Resume reopened the two distinct compose windows, Inbox and Calendar, and journaled separate native window numbers in generation `442D1F5F-BF69-4089-BA9E-35859B475352`. Checks after process exit and after resume matched each pre-quit Gmail draft resource, revision and complete MIME SHA-256. Both HTML bodies retained their bold markers and the attachments matched the original bytes. The reply retained its parent RFC references and To recipient. The standalone remained unaddressed on its separate thread. Sent had zero fixture matches.

The Outlook witness observed both process launches with zero prompts, no input delivered to Outlook, no missing WindowServer samples and no unidentified visible windows during its 17 incomplete AX samples. The private fixture directory `~/.OfficeResume/Temp/outlook-menu-OR-dfeba85a22/` contains the two pre-quit MIME baselines and the `after-changed-quit` and `after-changed-resume` observations. [Native menu fixture](../../../../../Tests/native_changed_session.py) · [Acceptance summary](story-resume-outlook-windows-and-unfinished-replies.md#signed-menu-acceptance)
