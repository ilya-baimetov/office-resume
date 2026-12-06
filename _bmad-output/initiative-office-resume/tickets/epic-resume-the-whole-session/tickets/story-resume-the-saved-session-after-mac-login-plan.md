---
title: "Resume the saved session after Mac login"
ticket: 2
status: done
baseline_revision: 8ac0e5e40a8c64c19137b742942f44366d0532a4
covers: ["E03-REQ-01", "E03-REQ-03", "E03-REQ-04", "E03-REQ-05"]
okrs: ["OKR-1", "OKR-2"]
invariants: ["INV-1", "INV-2", "INV-3", "INV-4", "INV-5", "INV-6"]
context: ["_bmad-output/initiative-office-resume/tickets/epic-resume-the-whole-session/epic-resume-the-whole-session.md", "_bmad-output/initiative-office-resume/prd-office-resume/prd-office-resume.md", "_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md"]
---

## Implementation and acceptance

The event-driven monitor reads published quit intent, reconciles editor windows roughly once a minute, and suppresses automatic reopening of a pending session. Optional Open at Login registers the main app. [Implementation](../../../../../Sources/OfficeResume/Monitor.swift)

A signed test bundle read login status without changing settings. Monitor tests cover simulated prior boots and pending intent. Verify a physical restart in the current user’s login, intentional suppression, explicit resume and native login launch after opt-in. [Current story](story-resume-the-saved-session-after-mac-login.md)

### Active acceptance run

Prepare a persistent before/after acceptance check for the installed app using the macOS boot session identifier, actual login item state, quit intent, and session evidence. Exercise noninteractive paths and fix reproducible login/monitor defects. Coordinate exclusive desktop use first. A real reboot requires separate permission from the user. Keep the preflight non-disruptive and preserve user files and login preferences.

### Physical restart procedure

Use the [read-only restart witness](../../../../../Tests/native_login_session.py) with the [mixed native fixture](../../../../../Tests/native_mixed_session.py). The witness reads per-user macOS login registration, installed bundle identity, process launches, the boot UUID, and hashes of the published session and host inventories. Its evidence stays in a unique private folder in `~/.OfficeResume/Temp/`.

1. Run `python3 Tests/native_login_session.py preflight`. Record the original login setting and obtain exclusive desktop access. For the enabled test, use a verified disposable Outlook reply and ensure the editor windows can be dedicated to the fixture. Observe the two menu operations for prompts and record any gaps.
2. Run `uv run Tests/native_mixed_session.py --subject "<disposable subject>" --pause-after-quit`. Keep the printed mixed fixture path. After the four hosts have exited, run `python3 Tests/native_login_session.py arm --login on`. Keep the parent folder of its printed `before.json`.
3. With the user's restart permission, restart and sign in to the same account. Disable macOS's separate “Reopen windows when logging back in” option for these observations. Before manually opening Office or Office Resume, run `python3 Tests/native_login_session.py after-login "<evidence folder>"`. This samples for 65 seconds, covering the idle reconciliation interval, and requires exactly one installed resident app and zero Office hosts.
4. Choose **Resume Office**. After it finishes, run `python3 Tests/native_login_session.py after-resume "<evidence folder>"`. Verify the saved draft is editable and unsent and compare native content, layout and window counts. Repeat Resume, check for duplicates, then run `uv run Tests/native_mixed_session.py --subject "<disposable subject>" --verify-existing "<mixed fixture folder>"`. The fixture preserves a previously completed session pointer through successful cleanup.
5. Repeat the login observation after opting out, using `arm --login off` on a new pending session. `after-login` must observe zero resident Office Resume processes. Launch the app manually to resume the fixture, verify the native results, and return the login preference to its original setting.

### Current evidence

The read-only preflight on December 5, 2026 observed signed Office Resume 0.3.9 (12), macOS 27.2.1, four Office 16.119 hosts, and the installed app's login registration enabled. The existing published session at preflight contained a completed Outlook receipt. A new pending fixture and a changed boot UUID are required for physical acceptance. Process presence at login alone cannot establish launch origin or count prompts outside the observation interval.

The monitor now holds the coordinator lock on a fresh profile during automatic replay. A simulated prior boot exercises this race: an attempted first planned Quit cannot acquire the lock inside an automatic Word restore. The fixture does not open any user document.

On December 5, 2026, a second read-only preflight found signed Office Resume 0.3.13 (16), one installed resident process, all four Office 16.119 hosts running, and Open at Login enabled on macOS 27.2.1. The published session contained one completed Outlook receipt. The witness correctly rejected arming on that live state.

A simulated prior boot reproduced automatic Word replay after Word had resumed but Outlook was still pending. The monitor now suppresses replay of captured editors throughout a partial Resume, including when an outstanding Outlook item awaits retry. A pending compatible Word checkpoint also suppresses replay alongside a completed modern receipt. All 12 monitor tests passed.

The restart witness records the start of the first login observation and requires the same installed app launch throughout the interval when registration is on. A failed or interrupted observation remains incomplete and requires a new run. Four simulated witness tests passed. Both physical login settings, native content, duplicate windows and menu prompts across restart still require the runs above.

### Physical run awaiting the same user's sign-in

The user authorized this restart after verification. On the evening of 5 December 2026, the installed signed build 22 recorded all four apps closed and all four receipts pending. All three named fixtures contained their final edits on disk. Outlook's two complete unsent MIME messages and both 47-byte attachments matched their pre-quit baselines. The quit-only prompt witnesses saw zero prompts, input and unclassified surfaces across all four apps. Open at Login was on.

| Evidence under `~/.OfficeResume/Temp/` | Folder |
| --- | --- |
| Boot ID, user, app signature and session hashes before restart | `restart-acceptance-06f9129ce49d4014a964c0a5d2d412f1` |
| Editor fixtures, original workbook inventory and generation IDs | `mixed-acceptance-b04de1c1c6d14840b78126aea54c1b99` |
| Four quit prompt reports | `menu-prompts-damdllvf` |
| Two Outlook draft baselines and preboot MIME | `outlook-menu-OR-dfeba85a22` |

After the same user signs in, run the after-login witness against the recorded restart folder before opening Office. Next observe one installed Resume Office menu action with a single-process prompt witness per Office app, verify after-resume, and compare native content and the two provider drafts to the preboot baselines. Run the mixed fixture's verify-existing phase with its original two disposable subjects. The December 6 acceptance decision below supersedes the proposed disabled-login run.

### Physical restart with Open at Login enabled, build 22

The same macOS account signed in after a changed kernel boot UUID. The installed executable and all four checkpoint hashes matched the before-restart evidence. One Office Resume process was running from the installed bundle. The 65-second observation found no Office host launch. The last login-record query timed out twice. The installed menu subsequently confirmed Open at Login was On through Service Management, and the same process and checkpoint still held. The first observation's sample count was unavailable after the timeout.

One Resume Office action reopened one process per captured app in the same recovery generation. All four receipts matched their live process launches. Native reads verified the final edits in three named and three pathless documents, the existing OneDrive workbook, and both separate editable Outlook drafts. Independent Gmail reads matched the preboot messages byte for byte (4,246 and 2,268 bytes), with the same threads, both attachments and zero sent matches. Repeat Resume preserved the inventory. Only the six disposable editor fixtures and their test capture were removed.

All four prompt witnesses reported zero prompts, sheets, dialogs and user input. The first post-login Excel launch had one unidentified 1,654 × 1,064 surface. The separate repeat had zero unidentified windows across all hosts. On December 6, 2026, the user waived the second physical sign-in with Open at Login disabled and accepted story 3.2 as complete. [Restart witness](../../../../../Tests/native_login_session.py) · [Content assertions](../../../../../Tests/native_mixed_session.py)

In a separate ordinary-recovery check, the installed monitor captured a saved disposable Word document outside the app's private recovery directory. After a normal Word quit, relaunching Word reopened the same file once, with unchanged bytes. The same document returned on a new Word process after a forced exit. Launch Services rejected the first launch request immediately after process loss and accepted the retry. The check used an otherwise empty Word instance.
