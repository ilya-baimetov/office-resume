# Office Resume for Mac

Office Resume aims to bring back the user's Office workspace after an app relaunch or Mac restart. The required scope includes saved files, outstanding edits and untitled files in Word, Excel and PowerPoint, plus Outlook windows and editable unfinished drafts.

[Four-app architecture](_bmad-output/initiative-office-resume/architecture-office-resume/architecture-office-resume.md) · [Current implementation and native test evidence](_bmad-output/initiative-office-resume/technical-design.md)

## Install, update or remove

Open the **Office Resume.dmg** disk image, then double-click **Office Resume Setup**. Setup installs in `~/Applications/Office Resume.app` for the current account. On an existing installation, **Update Office Resume** replaces the app and preserves its sessions. Open the same disk image and choose **Remove Office Resume…** for full removal, including after moving the app to the Trash. Confirming removal deletes all recovery copies in `~/.OfficeResume`, unregisters Open at Login and asks macOS to reset privacy decisions for `local.office-resume.app`.

Setup closes after it successfully launches Office Resume. Leave **Review permissions after installation** selected to review Accessibility and Office Automation in the installed app. macOS grants Automation access separately for each target. Choose **Request Access** to review the selected permissions. Closed apps are unchecked and open only if you select them. A pending saved session keeps closed hosts closed. For a denied target, use **Open Automation Settings** and enable it under Office Resume. Run Setup again to revisit these choices.

The local development image uses a persistent signing certificate. On the first update from the ad-hoc alpha, macOS can show an enabled Accessibility entry for the previous build. Use the installed app’s **Accessibility** button to approve the new copy. Later packages must satisfy the installed version’s signing requirement.

## Open Office Resume

Open **Office Resume.app** in Finder and click its window icon in the macOS menu bar. The app lives in `~/Applications/`. The first two rows are **Open at Login** and **Accessibility**. Accessibility shows a green **OK** when permission is granted or a red **Fix** when it needs attention. Office Resume observes Office windows automatically when Accessibility is enabled. Click **Open at Login** to toggle it or **Accessibility** to open the corresponding macOS privacy pane. If an older build already appears enabled, remove its entry and add the installed app from `~/Applications/Office Resume.app`. Reopen the menu to check access. **Quit** exits Office Resume, stops observation and keeps the saved session. Reopen the app to start observing again.

When Office Resume is running, quit and reopen an Office app the usual way. Word, Excel and PowerPoint reopen previously open saved files, including authenticated OneDrive files. Outlook restores supported windows and looks for open drafts in the original account’s Drafts folder. Standalone New Outlook message windows require an identity that the app can verify. Use **Quit Office** and **Resume Office** to explicitly capture a session before an update or to give untitled work a chance to be recovered.

| Menu action | What it does |
| --- | --- |
| **Quit Office** | Saves edited named documents to their original files, captures editable untitled content where possible, and checks Outlook drafts in their account’s Drafts folder. Each eligible host quits after its checkpoint is published. |
| **Resume Office** | Reopens the captured apps and documents. Outlook attempts to reopen the saved drafts for editing. A draft verified in Drafts can remain there if its compose window cannot yet be reopened. |
| **Open at Login** | Registers the menu bar app using macOS Login Items when selected. A planned session waits for **Resume Office** after login. |

A single Swift process owns the menu and the observers. It starts automation helpers for individual operations. The runtime uses Accessibility and Office automation. The app keeps session inventories and recovery packages in `~/.OfficeResume/Sessions/`, window history in `~/.OfficeResume/Monitor/`, and disposable files in `~/.OfficeResume/Temp/`. The original named files remain in their existing locations.

The alpha includes adapters for Word, Excel, PowerPoint and Outlook. A host whose named edits or mailbox drafts cannot be protected stays open. Other eligible hosts can finish quitting. The [technical design](_bmad-output/initiative-office-resume/technical-design.md) tracks native test coverage and remaining acceptance work.

## Developer builds and diagnostics

Choose **Report a Problem…** in the menu bar to preview recent diagnostic events with UTC timestamps. The app keeps the log under `~/.OfficeResume/Diagnostics` and removes events older than 24 hours while running and on launch. Choose **Send Report** to share the previewed events with support and receive an incident ID, or **Copy Report** to copy the text locally.

For public distribution, `scripts/build-package.sh` builds a universal DMG for Apple silicon and Intel Macs. It requires a **Developer ID Application** certificate with its private key in Keychain and a `notarytool` Keychain profile specified by `OFFICE_RESUME_NOTARY_PROFILE`. Set `OFFICE_RESUME_SIGNING_IDENTITY` to select a specific identity when several are available. The script signs the app and installer with hardened runtime, notarizes and staples the app before embedding it, then signs, notarizes, staples and checks the DMG with Gatekeeper. The public artifact is `.build/distribution/release/Office Resume.dmg`. [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

Public builds use Sparkle for updates in `~/Applications`. **Check for Updates…** shows the result and offers **Download Update** when a newer build is available. Dismissing the dialog leaves the same action in the menu. A scheduled check that finds an update adds **Download Update** and a dot to the menu bar icon. Choosing **Download Update** installs the update and restarts Office Resume. The menu bar briefly shows **Updated** once the new build is running. Sparkle verifies the signed feed and archive before replacing the app. To publish an update, pass the existing private Ed25519 key file as `OFFICE_RESUME_UPDATE_KEY_FILE` when building the DMG. Publish the DMG and the generated `updates/` files together as described in the website runbook. Keep the update key private and backed up. [Sparkle publishing guide](https://sparkle-project.org/documentation/publishing/)

`python3 scripts/build-local-package.py` produces `.build/distribution/Office Resume Local.dmg` for local development. The signing identity and its password stay in the private, git-ignored `.local-signing/` directory in this checkout. Preserve that directory for local development updates. A temporary signing keychain exists only during each build. `Tests/SetupLifecycle/run.sh` exercises the native installer with a disposable app identifier.

`scripts/build-app.sh` produces `.build/Office Resume.app` for Finder. The script selects a single available Apple Development or Developer ID Application identity, or uses `OFFICE_RESUME_SIGNING_IDENTITY`. Keep that signer across updates so the new app satisfies the previous build’s designated requirement. Migrating from an ad-hoc build requires one fresh approval. For a disposable build without a certificate, `scripts/build-app.sh --test-build` produces `Office Resume Test.app` with a separate bundle identifier. [Apple’s code-signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

The shipping executable starts AppKit and has no command dispatcher. For the separate native test driver, build with the diagnostic compilation flag in its own build directory. The commands below are for development and acceptance testing.

```sh
swift build -c release --scratch-path .build/diagnostics -Xswiftc -DOFFICE_RESUME_TEST_DRIVER
.build/diagnostics/release/office-resume probe
.build/diagnostics/release/office-resume capture ~/.OfficeResume/office-session.json
.build/diagnostics/release/office-resume restore ~/.OfficeResume/office-session.json
```

With Excel Automation access, `probe` also counts saved workbooks, named workbooks with unsaved changes and never-saved workbooks. A new, untouched workbook counts as never saved. The diagnostic inventory reads workbook metadata. The planned session adapter also saves and restores workbook content.

Run `uv run scripts/verify-excel-inventory.py .build/diagnostics/release/office-resume` with Excel open and no workbooks to exercise the inventory. On Excel 16.119 the fixture distinguished a clean named workbook, a dirty named workbook and an untitled workbook. Both formulas recalculated in Excel, and the named file retained its on-disk checksum.

Each capture requires a new filename. File URLs identify supported locally accessible documents. Window titles alone cannot distinguish duplicate names, changed accounts or unrelated drafts. Restore reports partial coverage when a window has no usable identity. A window snapshot stores metadata and relies on separate checkpoints for unsaved content.

To monitor saved-file windows in the foreground, run the following command. Stopping the monitor retains its checkpoints. The Swift monitor scans once at startup and refreshes the affected editor on launch, exit and supported Accessibility window notifications. It coalesces bursts, reconciles after wake and scans all three editors about once a minute to catch missed events. When the last window disappears, one delayed check confirms whether the editor stayed open for twenty seconds. A file intentionally closed immediately before quit can still be present in that interval's checkpoint.

```sh
.build/diagnostics/release/office-resume watch
```

The runtime stores monitor state in `~/.OfficeResume/Monitor/`. Use **Open at Login** in the menu to register the app with macOS.

## Earlier Word prototype and compatible checkpoints

**Resume Office** can read a legacy Word checkpoint in `~/.OfficeResume/Word/` when there is no newer planned session. The table and experiments below describe that earlier implementation. Its VBA source and macro template are archived in `AddIn/Reference/`. The shipping app runs without them.

| Captured item | Resume behavior |
| --- | --- |
| Named, local DOCX with unchanged disk bytes | Reopens the original. Supported body edits reappear unsaved, including bold formatting. A native save writes to that original. A semantically unchanged capture reopens clean. |
| Original changed or disappeared after capture | Opens an editable copy named `Recovered …` in that generation’s restore directory. The newer original retains its bytes. |
| Never-saved Word document | Creates a pathless Word document from a disposable DOCX using external AppleScript. Word must report the same attached template as the source. After identifying the restored window, Resume removes the transfer file. The first ⌘S opens Word’s Save dialog. |
| Already restored or ambiguous window | Recognized open windows retain subsequent edits. Ambiguous association is reported with the document name. |

The reference capture adapter required one window per document on a stable display configuration. Word exports and rechecks each complete document, with a combined 128 MiB budget for the in-memory Flat OPC strings. Clean local documents and never-saved documents can contain rich content. A dirty named document requires a demonstrably lossless transfer of its changed text and supported character formatting onto the unchanged original. Unsupported changed objects, sections or package parts stop quit. Read-only, protected, cloud-managed, AutoSave-enabled or multiply viewed originals are outside this adapter’s coverage. Unsaved global templates, incomplete exports, ambiguous identities and other running Office apps also stop the command.

The state directory is `~/.OfficeResume/Word`. A single atomic pointer records the complete generation and pending quit. The monitor shares the command lock and observes that intent across process launches. Immutable packages live under `generations`, editable copies under `restores`, and diagnostic captures under `probes`. If Word stays running after a committed quit attempt, the same process can retry Quit Office and publish a fresh generation after another complete capture. Older generations remain available until the user removes them. Copy an immutable package to another location before editing it manually.

**Restore uses external AppleScript.** For a supported edited original, a short-lived osascript process transfers formatted ranges. Word exports an independent copy of the live destination for comparison with the checkpoint. Only a completed export can become a durable verification record. The reader also accepts Flat OPC records from interrupted restores made with earlier versions.

**Earlier capture experiments.** On Mac Word 16.119, native Save gave a never-saved fixture a path. A request for an AutoRecovery snapshot left another fixture pathless, but its default recovery directory was inaccessible to the CLI. An AppleScript transaction also admitted a second client’s edit before the first client completed. These tests leave full-fidelity external capture and last-edit protection through close unresolved.

### Native verification

The [untitled, Outlook and public-command tests](_bmad-output/initiative-office-resume/research-vba-free-office-recovery/digests/untitled-and-outlook.md) cover editable pathless recovery, real Outlook restarts and the result of invoking Quit Office with all four apps open.

Native in-place saves and app relaunch passed for local DOCX, XLSX and PPTX fixtures. An incomplete untitled Word capture left the named file’s save destination intact. See the [test results and reproduction command](_bmad-output/initiative-office-resume/research-vba-free-office-recovery/digests/named-saves.md).

The former Word integration on Word 16.119 and macOS 27.2.1 produced these results. The full planned relaunch used the public commands and two disposable Word documents. Separate conflict and interrupted-restore checks used packages from the native capture probe.

| Check | Observed result |
| --- | --- |
| Whole-session export | One CLI request captured distinct final North and South text in bold from a changed named DOCX and a never-saved document. Each package passed validation and a second live read agreed. |
| Editable resume | Both reopened windows contained their own marker. Their Word frames matched the captured frames. Both accepted further typing, and three retries kept one window per document. |
| File identity | The named original stayed byte-identical through resume. Native Command-S saved the new bold text to the original path. After its bytes changed, another resume opened a separate recovered DOCX. A clean named fixture reopened clean. |
| Incomplete capture | With a supported named document first and an RTF second, the native probe named the RTF and stopped. Both pre-existing dirty documents retained their edits and the previous complete packages were readable. |
| Full planned relaunch | Quit Office exited Word. It stayed closed for six seconds until Resume Office. Both editable windows returned with matching frames and bold text. A second Resume preserved further edits and the window count. ⌘S wrote to the named original. The observer saw zero Word prompts, but detected desktop input and could not classify seven visible windows during sampling gaps. Fully unattended operation remains unverified. |

The release monitor observed a newly opened Word window in 0.53 seconds in a disposable native run. An idle reconciliation for PowerPoint occurred after 60.6 seconds. These are individual observations. Event delivery still depends on the host and its Accessibility support.

Run `uv run scripts/verify-word-session.py untitled-copy` with Word’s document windows closed to repeat the VBA-free capture experiment. Copying the main formatted range retained bold text and omitted a primary header. Copying that header separately produced a DOCX that restored as a distinct dirty, pathless document with the original template, bold body and header. Its first ⌘S opened a Save dialog. This fixture covers one section with one header. Fidelity for other document parts and protection against edits between capture and close remain open. A separate native quit experiment sent a noninteractive Apple event requesting Word’s normal save decision with one dirty disposable document. Word still displayed a Save/Cancel sheet. Cancelling returned error −128 and preserved the live edit. That experiment established why the current adapter saves individual documents before requesting normal host exit.

## Test editable recovery copies

Use Python 3.11 or later and a TLS certificate trusted by Office on this Mac for `localhost`. Run the service with its certificate and private key. It listens on IPv4 loopback and stores documents under `~/.OfficeResume/Documents/`. The generated manifest contains a local pairing token. Keep that manifest private.

```sh
python3 AddIn/serve.py --cert /path/to/localhost.crt --key /path/to/localhost.key
```

The historical Office.js task-pane test required sideloading an Office manifest. The profile-only installation omits that step. The service generates its private manifest inside the profile.

Each open pane session gets its own folder. Successful exports run about a minute apart and retain the latest and previous distinct packages. Closing the pane stops capture. The prototype accepts packages up to 128 MiB and keeps completed session folders until the user removes them. The Office JavaScript runtime loads from Microsoft's hosting service. Document uploads go to the paired local service. Microsoft documents whole-document export for all three Mac editors and identifies limitations such as Excel VBA signatures. [Document API](https://learn.microsoft.com/en-us/javascript/api/office/office.document?view=office-js) · [File type details](https://learn.microsoft.com/en-us/javascript/api/office/office.filetype)

## Test Outlook

```sh
.build/diagnostics/release/office-resume capture-outlook ~/.OfficeResume/outlook-session.json
.build/diagnostics/release/office-resume restore-outlook ~/.OfficeResume/outlook-session.json
```

The development-only capture diagnostic can store mail content in owner-readable local JSON. When Outlook exposes an editable compose window without a mailbox item ID, capture attempts to read its subject and plain-text body through Accessibility. Restore exports this partial copy beside the checkpoint in a .recovered directory and reports the mailbox window as unresolved. Existing recovery text files are preserved. Restore opens identifiable existing items and reports skipped windows. Two plausible matches, an unavailable item or an unsupported Outlook view require user reconciliation. The adapter has no send operation. A release needs a verified round trip for an open draft with recipients, formatted body and attachment bytes, after an Outlook restart and after Mac login.

## Verify native Word save behavior

With Word open and no documents open, run `uv run scripts/verify-word-session.py save-path`. The probe opens two disposable DOCX files, applies one formatted body edit to the original in memory, then sends ⌘S to Word. It checks that the original bytes change only on save and that the saved file contains the expected bold text. It closes the fixtures and leaves Word running. This tests Word's native save behavior independently of session capture and relaunch.
