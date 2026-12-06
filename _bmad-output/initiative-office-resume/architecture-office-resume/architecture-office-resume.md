---
name: Office Resume
type: architecture-spine
purpose: build-substrate
altitude: initiative
paradigm: Ports and adapters with a single-writer session coordinator
scope: Planned quit, explicit resume and best-effort recovery in the current macOS login
status: final
created: '2026-12-04'
updated: '2026-12-05'
binds: [CAP-1, CAP-2, CAP-3, INV-1, INV-2, INV-3, INV-4, INV-5, INV-6]
sources: [../initiative-office-resume.md, ../technical-design.md, ../prd-office-resume/prd-office-resume.md]
---

# Office Resume architecture

[View the system context, containers and components in the C4 diagrams](office-resume-c4.html).

**One coordinator publishes the session before closing captured work.** Each editor saves changed named documents in place, independently. Untitled work uses native or fallback editable captures. Outlook may quit once each compose item is verified in its account’s Drafts folder. Any failed compose reopen remains retryable.

The requirements below describe the product contract. Native host checks and the [implementation record](../technical-design.md) document current evidence.

## Design paradigm

Use ports and adapters. The two menu actions and the login monitor enter through the same coordinator. Only the coordinator can publish a planned session or authorize a close. Each adapter knows what its host considers an editable item, a distinct view, and a safe native close. Office updates run independently.

```mermaid
flowchart LR
    U["Quit Office / Resume Office"] --> C["Session coordinator"]
    L["NSWorkspace launch / exit / wake"] --> M["Swift observer registry"]
    X["AX window lifecycle signals"] --> M
    M --> I["Reconcile host items and views"]
    I -->|"Inventory changes and coverage gaps"| C
    C --> S["Private session store"]
    C --> A["Host adapter contract"]
    A --> W["Word"]
    A --> E["Excel"]
    A --> P["PowerPoint"]
    A --> O["Outlook"]
```

### Runtime boundary and event delivery

The target uses one resident per-user Swift process for observation and the native menu bar item. The app calls recovery in process and loads automation helpers on demand. Its monitor keeps a small inventory of host identities and window geometry. Capture and restore run on demand through supported external APIs. Stage large artifacts one item at a time where the host permits. The runtime loads no Office add-in or VBA module. The retired Word template and bridge remain in the repository as historical evidence.

Run in the current login with user-granted Automation and Accessibility permissions. Keep all Office Resume working files under `~/.OfficeResume/`: `Word/` holds compatible checkpoints and restore journals, `Monitor/` holds saved-window history, and `Temp/` holds disposable exports and test fixtures. Original documents retain their user-chosen locations. Installation and operation must leave user and system Library folders, Office Startup and Office containers untouched. Use ordinary user privileges. The optional Open at Login action uses `SMAppService.mainApp` to register this same app bundle. The menu reads macOS registration status and changes it only when the user chooses the action. No project-owned LaunchAgent or helper bundle is required. [Apple Service Management](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp)

Only the Swift monitor needs a resident event loop. NSWorkspace and AXObserver callbacks enqueue refreshes for the affected editor. During a planned command each active editor phase uses one short-lived osascript process for inventory and acknowledged document operations. The editors and Outlook run native background operations concurrently. Swift publishes the checkpoint before closing hosts and records completions in one writer. Outlook draft interaction and editor window menus run serially after background operations finish. A process-exit notification completes each host quit. Swift receives the notifications independently of AppleScript.

| Event source | Observer and reaction | Limit |
|---|---|---|
| Login, Office launch or termination, Mac wake | Subscribe through NSWorkspace in the monitor. Enumerate already-running hosts at startup. Attach an AXObserver per Office process, including Outlook. On exit detach it and preserve the last good checkpoint. After wake or relaunch reconcile the new state. | Scope callbacks to a process launch. Discard queued callbacks from an earlier launch. |
| Window created, element destroyed, focus or geometry changed | Subscribe to supported notifications on the app and its windows. Queue a refresh for the affected host and coalesce bursts. Refresh subscriptions as windows change. A move updates placement. | A destroyed window may be one of several views of one document. A dialog may create a window. An inline Outlook reply can change without creating one. |
| Document opened or closed, draft or view added or removed | Diff confirmed host inventories, using document, workbook, presentation or draft identity and separate view identities. Emit a logical open on first confirmed appearance and a close on confirmed removal while the host is alive. Schedule a best-effort checkpoint when useful. | On incomplete reads or ambiguous identity keep the last usable data and mark coverage incomplete. An AX title or an empty list during host shutdown cannot establish a document close. |
| Missed notification, denied permission or host timeout | Reconcile at startup, after a delivery gap, about once a minute while idle, and synchronously at Quit Office. Retry when the host responds and reattach after a permission change. | Delay alone cannot establish completeness. Record incomplete untitled capture per item. A failed named save or unprotected Outlook draft requires keeping the affected work open. |

Notifications are asynchronous. A change during preparation invalidates the affected evidence. Recheck affected work before closing the captured host instance. Receiving a destruction callback is already too late to export the closed document. During intentional quit, continue applying the replay suppression in AD-6. [Apple workspace notifications](https://developer.apple.com/documentation/appkit/nsworkspace/didlaunchapplicationnotification) · [Apple Accessibility observation](https://developer.apple.com/documentation/applicationservices/1462089-axobserveraddnotification)

**Native observation.** An external Swift process registered for window creation on Word and Excel and for destruction on each identified fixture window. Both callbacks matched each fixture when one saved DOCX and one saved XLSX were opened and closed on macOS 27.2.1 with Office 16.119. This test covers these two window lifecycles. Logical item events, inline replies, multiple views and delivery under rapid edits need separate fixtures. The runtime observes the three document editors and coalesces event bursts per affected host. A 60-second timer covers missed notifications. Outlook observation and logical document events remain open. [Current monitor](../../../Sources/OfficeResume/Monitor.swift)

**Memory and parity.** The retired macro held up to 128 MiB of serialized document XML and requested a second serialization during comparison. This measured logical payload is distinct from peak process memory. Measure idle and peak physical footprint for Swift and Office separately. Verify that external capture preserves rich content, unsaved state, the original file association and late edits. [Historical capture source](../../../AddIn/Reference/OfficeResumeCapture.bas)

### AD-1 — Serialize planned operations

The coordinator owns the menu actions, session publication and quit intent. Inventory the supported running hosts and their windows, including a running app with no windows. Bind close requests to the captured instances. Preserve independent successful saves when another host cannot finish.

### AD-2 — Save each host’s latest work

Save named files in place using the host’s ordinary save. Capture as much editable untitled content as the host exposes. Recheck the live work before close and leave affected work open when a named save fails, an untitled source has no usable capture, or a compose item cannot be verified in Drafts. Never discard an identified later edit. Reconcile each host separately.

### AD-3 — Publish before closing captured work

Record the captured session and intentional-quit state durably before asking eligible host instances to exit. Preserve the previous pending session if publication fails. When quit partially succeeds, retain recovery information for the hosts already closed and keep still-running hosts available. A subsequent Quit must preserve earlier pending items. Confirm each process exit independently. Resume reconciles the manifest with live windows and preserves later edits.

### AD-4 — Restore items and their views separately [ADOPTED semantics] [ASSUMPTION receipts]

- **Binds** file identity, placement, conflict handling and retry.
- **Prevents** duplicate windows and the replacement of work edited after capture or after an earlier resume.
- **Rule** Each manifest distinguishes a logical item from each of its captured views. Keep original locators, capture-time fingerprints, immutable content references and display geometry. Never treat a title, ordinal or old process window number as a durable identity. An ambiguous view stays unresolved. Restore the captured apps and windows, including an app with no documents, and place views on the verified display configuration.
- Reopen the named original saved during Quit. Preserve newer edits made to that file, including edits in an already open window. If the original is missing, retain any available recovery material. Restore an untitled item as a pathless native document. Preserve its original template. Remove its disposable transfer file after confirming the new window and keep the immutable checkpoint available for retry. The first ⌘S must open the native Save dialog. Reconcile open edited items before applying anything. Give each captured view its own manifest ID, bound to its logical item and placement. Durably write each action’s intent before invoking the host. Journal item creation/attachment and view creation/placement separately, keyed by generation, item, view where applicable, and action. After each side effect, verify the result and persist the identity before advancing. On retry, preserve later edits and reuse the verified open item. If identity or the outcome of an interrupted action is uncertain, report it and leave the work intact.

### AD-5 — Verify saved drafts before quitting Outlook

Account for open Outlook views and compose items, including replies. Record the correct account and a retrievable identity for each unsent item whose latest edits are saved in Drafts. Where the compose window has no direct mailbox identity, correlate it to one unambiguous saved draft. Ambiguity, an unverifiable edit or an unavailable mailbox leaves Outlook open. Text salvage alone cannot verify a saved draft.

Once every compose item is verified, Outlook can quit even if its version cannot open the compose window programmatically. Restore the captured views and reopen or reuse the original draft where possible. Preserve its account, conversation, recipients, formatted body, attachments and newer mailbox edits. Keep each unresolved compose window in the pending session so another Resume can retry. Never send a message or create a duplicate draft.

### AD-6 — Persist intentional quit across login [ADOPTED intent] [ASSUMPTION replay protocol]

- **Binds** explicit commands, the monitor and ordinary host relaunch.
- **Prevents** login, a crash or a background observation from undoing a deliberate quit.
- **Rule** A pending planned generation suppresses automatic replay of its session across process and OS restarts. Explicit Resume selects the last complete planned generation and reconciles each item. Keep incomplete progress retryable across restart. Clear pending intent only after every mandatory result is verified and the completion state is durable. A repeated Resume can still address the same generation. Outside a pending planned session, an ordinary app relaunch may replay only that app’s last usable background checkpoint. A new boot can replay previously running apps with usable background checkpoints. Report stale or missing items. At execution, recheck the current intent, boot and host launch under the operation lock. Discard queued events superseded by a planned quit or explicit resume. Never replay the pre-quit background snapshot over a freshly resumed host. Background observations never advance the planned-session pointer.

### AD-7 — Keep recovery data inside the current user’s trust boundary [ADOPTED profile location] [ASSUMPTION validation protocol]

- **Binds** adapters, storage, permissions and diagnostics.
- **Prevents** exposing private document or mail contents, or deleting the only usable recovery copy.
- **Rule** Run in the existing login with user-granted host permissions. Store recovery data and runtime working files in owner-private storage under `~/.OfficeResume/`. The coordinator owns durable state and validates generation, item, artifact path, format and integrity before use. Adapters operate on scoped staging inputs. Immutable captures and editable working copies have separate lifetimes. A permission failure reports the affected host. Operational measurements contain outcome counts only. User-facing local recovery details may identify the failed item. Preserve pending generations and unfinished restore evidence through any future retention policy.

## Shared operation contract

| Operation | Required evidence or result |
|---|---|
| Prepare | Record running hosts, views, saved named files, editable untitled captures and verified mailbox items. Record each affected host when a required item remains unprotected. |
| Abort | Preserve successful named saves and the last durable session. Leave unprotected work open. |
| Close | Require durable session publication, the captured host instance and its current eligibility. Confirm the actual exit. |
| Resume | Reopen or reuse the recorded item. Keep unresolved views, including compose windows for verified drafts, retryable across interruption. |

## Implementation boundaries and acceptance

| Capability | What exists | What must pass before enabling planned recovery |
|---|---|---|
| Document editors · AD-1–4 | Word can resume a compatible checkpoint. The retired macro captured supported named and untitled fixtures. Excel inventories workbook states. All three editors can reopen saved-file windows. | Demonstrate external Word capture and safe close, then recover clean, edited and untitled fixtures. Verify Word formatting and native save behavior, Excel formula recalculation and PowerPoint shape editing. |
| Outlook · AD-1–3, AD-5 | A disposable compose window yielded its subject and body as plain text. Its mailbox item identity was unavailable. | Reopen a real unsent reply with its account, conversation, recipients, rich body and attachment bytes intact. Repeat resume and change the mailbox copy between capture and restore. |
| Whole session · AD-1–7 | The original per-user prototype supplied the monitor, Word lock and Word session store. Native mixed-app acceptance tracks the current coordinator separately. | Inject a last-host failure and an edit during another host’s capture. Observe zero premature closes. Interrupt on each side of publication and after a first close. Verify no data loss or duplicate work. Repeat on native relaunch and after a physical Mac restart. |

Within the profile, a compatible pending Word checkpoint continues to suppress automatic Word reopening. Preserve its pointer and packages and route explicit Resume through its compatible Word reader. Allow a migration only after verifying the new manifest preserves every item and the pending intent atomically. Unknown versions leave the recovery data intact and block automatic replay for the affected scope.

Run the mixed-app fixtures in the current user’s login. Grade app relaunch and physical Mac restart independently. For each path require all mandatory fixtures to pass, all restored content editable, and two actions with zero intervening prompts. Count missing, duplicate and unresolved items, action count and prompts separately. One Quit and one Resume with zero intervening questions is the acceptance target. An unobserved interval is inconclusive for prompt-free operation. The [native test record](../../../README.md#native-verification) gives the evidence available today.

## Deferred decisions

- **Word acceptance fixtures.** Use one edited named DOCX and one formatted untitled document in native Word. Stage all disposable files under `~/.OfficeResume/Temp/`. Quit must write named edits to the original. A restored untitled window should retain its template and native first-save dialog. Inject an edit after capture begins. Include it in the checkpoint or leave Word open with the previous complete checkpoint intact. In the external untitled fixture, copying the body alone omitted a primary header. Transferring both separately preserved bold text, the header, the attached template and the native first-save dialog. Other parts and protection through close remain open. Enable planned quit only after native evidence covers the claimed content and the late-edit case.
- **Host evidence.** Exercise last-minute edits, mailbox sync and partial closes on native fixtures. Keep each unprotected source open. The earlier [Word–Excel guard experiment](office-resume-c4.html#guard-result) records the limits of Office document protection.

- **Compatibility and delivery.** Publish supported file locations, host versions, account types and display configurations from native tests. Packaging and the exact interprocess transport can evolve within the same per-user command and permission boundaries.
- **Retention.** Set expiry and deletion controls before routine use with personal documents and mail. Until then, retain the selected complete generation and recovery progress. No remote recovery service is required by this design.

The historical Word capture used whole-document XML and an AppleScriptTask bridge. Its results document the fidelity expected from the replacement. [Historical coordinator](../../../AddIn/Reference/WordCaptureCoordinator.swift)
