# Office Resume performance analysis

## Installed build 28 results

Outlook now runs its scriptable capture, pre-quit validation and scriptable view restoration alongside the editors. A process trace showed the Outlook capture and restore helpers active at the same time as the Word, Excel and PowerPoint helpers. Draft interaction and any Word or PowerPoint window-menu commands run in sequence after the background work. Older pending Outlook generations keep their order in the same application.

| Same four-app fixture | Build 26 | Build 28 |
| --- | ---: | ---: |
| Quit Office | 15.10 s | 12.38 s |
| Cold Resume | 27.77 s | 29.54 s |
| Repeat Resume | 6.72 s | 6.21 s |

These are single-run timings for each build. Quit was quicker in the measured run. Cold Resume was slower despite confirmed overlap. The final installed test recorded zero prompts across all four apps. Both the cold and repeated restores contained the expected editor files, Mail, Calendar and two compose windows. The provider showed two matching drafts, zero sent items and unchanged MIME for both drafts. [Coordinator](../../Sources/OfficeResume/PlannedOfficeSession.swift) · [Outlook adapter](../../Sources/OfficeResume/OutlookSession.swift) · [Native harness](../../Tests/native_mixed_session.py)

## Installed build 26 results

Office Resume 0.3.23 was tested on the same Mac and login as build 22. Both runs used the installed menu, four Office apps, seven editor documents, Mail, Calendar and two draft windows. Each editor had one dirty named file and one dirty untitled file. Excel also had a pre-existing cloud workbook. Cold Resume started with all four Office processes closed. Both measurements include the menu interaction and the time taken by the test to observe completion. [Native timing harness](../../Tests/native_mixed_session.py)

| Menu action | Build 22 | Build 26 | Elapsed time saved |
| --- | ---: | ---: | ---: |
| Quit Office through host exit | 37.52 s | 15.10 s | 22.42 s (60%) |
| Cold Resume through all host receipts | 49.12 s | 27.77 s | 21.35 s (43%) |
| Repeat Resume with all windows open | Unmeasured | 6.72 s | — |

These are individual measured runs. Build 26's prompt observers covered both process instances of every host, recorded zero prompts and detected no intervening keyboard or mouse input. All three named test files contained their final edits on disk, and all three untitled documents reopened with editable content. A repeated Resume preserved the expected window inventory. Gmail returned two drafts and zero sent matches. The raw MIME of both drafts matched their saved fixtures byte for byte. One draft received a new provider message ID. The visible draft and its contents remained intact. [Window witness](../../Tests/menu_prompt_witness.py) · [Compose verifier](../../Tests/verify_outlook_compose.swift)

### Post-recovery idle memory

| Installed app measurement | Build 22 | Build 26 |
| --- | ---: | ---: |
| Physical footprint, both endpoints | 20.2 MiB | 20.4 MiB |
| Lifetime peak footprint | 21.2 MiB | 21.2 MiB |
| Resident set size | 58.7–58.8 MiB | 87.3 MiB |
| Process CPU time over 70 seconds | ~0.03 s | ~0.01 s |
| Children present at eight idle samples | 0 | 0 |

The readings use `vmmap -summary` and `ps` for the installed menu app, with Office open after recovery. RSS includes shared resident pages and rose in this run. The physical footprint charged to the app changed by 0.2 MiB. Monitoring now filters untitled and private windows before reading their geometry and keeps its window subscriptions. I would keep the single resident process and prioritize Outlook restore latency. This short observation does not establish a long-term memory ceiling. [Window monitoring](../../Sources/OfficeResume/Monitor.swift) · [Worker lifetime](../../Sources/OfficeResume/EditorScriptSession.swift)

### Where the time went

- Word, Excel and PowerPoint save, close and reopen concurrently across hosts. Each host owns its own journal and one transient AppleScript worker per phase. Acknowledgements allow Swift to publish per-document progress. Native process-exit notifications complete quit requests. Swift writes the common checkpoint before any host closes and records host receipts as completions arrive. [Coordinator](../../Sources/OfficeResume/PlannedOfficeSession.swift) · [Worker](../../Sources/OfficeResume/EditorScriptSession.swift)
- Missing local originals in a single editor can share a background open request. Each original is reconciled by exact identity, with an individual retry for partial opens. The adapter reuses inventory and window metadata, skips redundant placement and avoids rewriting an unchanged restore receipt. [Editor adapter](../../Sources/OfficeResume/EditorSession.swift) · [Window layout](../../Sources/OfficeResume/NamedWindowLayout.swift)
- Outlook and restores that need the foreground Window menu have exclusive use of focus. Draft navigation reuses the account folder and outline within each phase. Draft contents and selection are still checked live. In the final cold run the three editor receipts appeared within four seconds of one another. The final Outlook receipt followed the last editor receipt by about 15 seconds. Outlook draft and view restoration is the largest remaining opportunity in this session. [Outlook adapter](../../Sources/OfficeResume/OutlookSession.swift)
- Recovery validates the chosen untitled archive once at selection. Template conversion updates all changed ZIP members in one pass. A synthetic PowerPoint archive with 64 MiB of stored media took 0.258 s for separate delete/add operations and 0.072 s for the combined update, medians of four runs each. The comparison verified every unchanged member byte for byte. These numbers measure the archive update alone. [Conversion and marker checks](../../Tests/OfficeResumeTests/EditorSessionTests.swift)

### Named-file scaling

The native Word benchmark dirtied every file, verified the saved text on disk and checked the full set of paths after reopening and after repeat Resume. Word stayed running during this adapter benchmark. Each count was measured once. Native launch, desktop load and Word's window state can change timings across runs. [Benchmark](../../Tests/OfficeResumeTests/EditorPerformanceTests.swift)

| Dirty local Word files | Prepare and save | Close documents | Reopen documents | Repeat Resume |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1.30 s | 1.19 s | 0.90 s | 0.46 s |
| 10 | 6.29 s | 11.68 s | 5.05 s | 3.01 s |
| 50 | 11.73 s | 18.11 s | 23.82 s | 1.15 s |

### Recovery checks

The three editors showed the native Save dialog on the first ⌘S in recovered untitled work. Read-only originals with unsaved edits stayed open in all three editors. Word and PowerPoint also passed native tests for a capture interrupted by a pre-existing private file, edits made just before close, files changed while Office was closed, and a second Resume after a live edit. The concurrency regression test requires both editor commands to start before either finishes and verifies that Outlook runs after both complete. The default Swift suite ran 54 tests with seven environment-gated cases skipped. The Python suite passed 29 tests. The final mixed run restarted the applications on the same boot. [Native editor acceptance](../../Tests/native_editor_session.py) · [Read-only checks](../../Tests/native_readonly_editors.py) · [Coordinator tests](../../Tests/OfficeResumeTests/PlannedSessionTests.swift)

## Original build 22 analysis

December 6, 2026 · Installed build 22 (0.3.19) · Apple M1 Max · macOS 27.2.1

**Prioritize fewer Office automation calls.** On this Mac, four read-only Excel inventory requests took 2.258 seconds in separate processes and 0.855 seconds in one short-lived process. That is a 62% reduction for those four reads. The installed menu app had a 20.2 MiB physical footprint at both measurements. I would keep the single resident process and the current event-driven monitoring interval.

### Idle memory

| Measure | Observation | Interpretation |
| --- | --- | --- |
| Physical footprint | 20.2 MiB at both endpoints. The process lifetime peak was 21.2 MiB. | Use footprint as the baseline for memory the OS charges to the app. These readings describe one process lifetime and workload. |
| Resident set size | 58.7–58.8 MiB across eight samples, ten seconds apart | RSS includes resident shared pages. Treating the entire RSS as recoverable app memory would overstate the opportunity. |
| Idle activity | Process CPU time advanced by about 0.03 seconds over 70 seconds. No child was present at any sample. | Consistent with a mostly sleeping menu app. Sampling can miss short-lived children. |

Measurements used `vmmap -summary` and `ps` on the installed app PID. The Office hosts stayed open. The process had already served recovery commands, so this includes its post-recovery footprint. A longer run with repeated large recoveries would be needed to assess growth.

The monitor coalesces events, buffers one pending signal, and drops window subscriptions when windows disappear. Its resident state scales primarily with live editor windows. AppleScript runs in command-scoped children. There is little evidence here for a second daemon, a persistent scripting runtime, or less frequent monitoring. [Event subscriptions](../../Sources/OfficeResume/MonitorEvents.swift) · [Editor automation](../../Sources/OfficeResume/EditorSession.swift)

The first idle change I would try is filtering out windows without an eligible file URL **before** reading position, size and minimized state. Today the monitor reads all four attributes and then drops untitled and private windows. Keep the window subscriptions so a first Save is still detected. This cuts transient Accessibility allocations and IPC. A material reduction in steady footprint remains unmeasured. The monitor also rereads session and history JSON on reconciliation. The files are small in the tested session, and caching them would add resident state and invalidation complexity. [Monitoring loop](../../Sources/OfficeResume/Monitor.swift) · [Window attributes](../../Sources/OfficeResume/main.swift)

### Save and restore speed

The previous four-app physical-restart fixture included seven editor documents and two drafts across four Outlook windows. From the creation and final-write times of the four prompt-observer reports, the **Quit observation spanned 35.7 seconds and cold Resume spanned 51.2 seconds**. These are approximate outer intervals that include menu driving, observation and test checks. The recorded process launch times show Excel started 9.7 seconds after Word, PowerPoint 11.6 seconds after Excel, and Outlook 7.7 seconds after PowerPoint. Those gaps include earlier hosts' recovery work. They do not isolate native save or launch time. [Acceptance fixture](../../Tests/native_mixed_session.py) · [Restart record](tickets/epic-resume-the-whole-session/tickets/story-resume-the-saved-session-after-mac-login-plan.md)

| Priority | Opportunity | Change and proof boundary |
| --- | --- | --- |
| 1 | Batch editor inventory and named-save work | A successful first Quit of one editor with **N open named documents** takes **3N + 2** editor-script launches on the ordinary path. There is an initial inventory, one save action per document, one inventory and close action per document, and a final inventory. Each action also walks the host collection to verify identity. Ten named files mean 32 launches, even if every file is clean. Batch named-save checks in one short-lived host invocation, return per-file outcomes, and reuse the inventory within the phase. Keep exact identity, live dirty-state checks at close, and durable progress for partial failures. Batch read-only readiness checks on Resume where they share a host. [Swift adapter](../../Sources/OfficeResume/EditorSession.swift) · [AppleScript identity and save checks](../../Sources/OfficeResume/Resources/editor.applescript) |
| 2 | Reuse Outlook's Drafts-window and folder lookup within each verification phase | For each modern compose draft, preparation and final pre-quit validation each locate the account's Drafts row and compare the mailbox body. Each visit also scans windows to preserve the user's selected folder. Resume walks the hierarchy again to reopen drafts. Reuse the verified account/window/outline for a phase, restore the user's selection on success or failure, and reacquire on invalidation. Keep fresh item, body, attachment and selection checks before quit and reopen. A read-only Outlook window inventory alone took 1.00 second median here. The additional AX traversal cost has yet to be isolated. [Outlook navigation and validation](../../Sources/OfficeResume/OutlookSession.swift) |
| 3 | Validate an unchanged untitled package once per restore step | The healthy primary-package path calls `isCaptured(capture)` to choose the file, then immediately calls `isCaptured(package)` on the same file. Each runs a full `unzip -tqq`. Branch on the first successful validation and validate the fallback separately. Keep validation at later lifecycle boundaries where Office may have rewritten the file. A single scan of a synthetic 64 MiB ZIP took 0.376 seconds median. The redundant scan scales with package contents. [Package selection and validation](../../Sources/OfficeResume/EditorSession.swift) |
| 4 | Reduce archive rewrites for large untitled Excel and PowerPoint files | Template conversion deletes and reinserts the content-types entry in separate ZIP operations. PowerPoint repeats this for the marker in the slide master. Build the changed entries into a single updated transfer archive, preserving all other members and the pathless first-Save behavior. Benchmark on media-heavy decks before adopting this more invasive change. [Template conversion](../../Sources/OfficeResume/EditorSession.swift) |

**Lower priority.** Precompiling scripts gave a smaller benefit than reducing invocations. Writing a 4 KiB test receipt with file sync, full sync, rename and directory sync took roughly 5 ms median on this disk. Keep the publish-before-close barrier and per-item recovery receipts. Full host-level parallelism also deserves care because Outlook and some editor layout operations actively change focus. After batching, measure the remaining host gaps before trying to overlap background launches or independent file preparation. [Durable writes](../../Sources/OfficeResume/WordResume.swift) · [Coordinator](../../Sources/OfficeResume/PlannedOfficeSession.swift) · [Window layout](../../Sources/OfficeResume/NamedWindowLayout.swift)

### Local probes and verification

| Read-only editor inventory | Open documents | Source script median | Precompiled script median |
| --- | ---: | ---: | ---: |
| Word | 0 | 419 ms | 376 ms |
| Excel | 1 | 528 ms | 497 ms |
| PowerPoint | 0 | 438 ms | 406 ms |

The comparison used the per-host production AppleScript text, including the capture and fallback branches. Only the list operation ran. Each variant started a new `osascript`. Eight timed pairs followed a warm-up, alternating order and checking identical results. The separate Excel batching experiment ran the same list four times, compared every returned inventory, and used five timed pairs after warm-up. The Outlook probe used the shipped JXA capture operation on four windows, with eight timed reads after warm-up. The archive and receipt probes used disposable files under the app's private Temp directory. None of the probes issued an Office save, close or restore.

For the first implementation, time one, ten and fifty named files and the existing mixed Office fixture. Record per-host helper counts, capture, publish, close, native reopen and verification durations. Compare cold and repeat Resume independently. Recheck final edits, verified unsent drafts, the untitled first-Save dialog and interrupted retries. Measure physical footprint before and after repeated operations to see whether batching changes idle memory. The component measurements above establish opportunities. End-to-end savings require timing the changed application.
