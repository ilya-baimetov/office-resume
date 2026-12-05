# Office Resume for Mac

Office Resume aims to bring back the user's Office workspace after an app relaunch or Mac restart. The required scope includes saved files, outstanding edits and untitled files in Word, Excel and PowerPoint, plus Outlook windows and editable unfinished drafts.

## Prototype status

| Recovery case | Current behavior | Verification |
| --- | --- | --- |
| Planned Word quit and resume | A Word-wide template captures complete editable packages synchronously. The CLI checks coverage, commits the session and records quit intent before Word may exit. See the supported document types and test results below. | Native capture and resume were exercised separately with disposable Word fixtures. The two-command quit/relaunch test requires an isolated Word-only login. |
| Saved local Word, Excel and PowerPoint files | Captures the local document URL, position, size and minimized state. Reopens the original in its editor and places the matching window. Skips ambiguous duplicate views. | Closed and reopened disposable documents in all three native apps. Frames matched the original snapshot. A second restore kept one window per file. Excel returned the fixture text and formula. |
| Office relaunch or macOS login | A per-user monitor checkpoints identified file windows. A new editor process triggers restore. After a new boot, it attempts to reopen editors last observed running with identified files. | A simulated prior-boot checkpoint reopened all three fixture windows. Physical reboot and login-agent permissions still need verification. |
| Unsaved edits and untitled documents | An experimental task pane exports the active document into editable local recovery copies while the pane is open and checkpoints are enabled. The pane displays the copy location. Open a duplicate of the latest copy to resume editing. | The HTTPS service accepted real DOCX, XLSX and PPTX fixtures. Simulated Office callbacks verified slice assembly. Capturing live untitled documents from within each Office host remains unverified. |
| Outlook | A separate adapter captures scriptable windows. For a recognized draft, it records the Outlook item and account IDs, subject, body, recipients and attachment names. Restore attempts to reopen the existing draft in its account's Drafts folder. | The installed Outlook exposed two main-window records and five unresolved records during the read-only inventory. Editable draft recovery, inline compose, attachments and recreation of missing Outlook windows remain unverified. |

The periodic Office.js pane and its per-pane copies remain independent of planned Word sessions. The monitor reads the planned session’s quit intent before reopening Word. An Outlook checkpoint containing attachment names depends on Outlook retaining the original attachments. When the mailbox item disappears, the prototype retains any captured draft fields in the private checkpoint.

## Run on macOS

Build with the Swift toolchain. The native helper uses Accessibility for windows and Automation for the separate Outlook commands.

```sh
swift build -c release
.build/release/office-resume probe
.build/release/office-resume capture ~/office-session.json
.build/release/office-resume restore ~/office-session.json
```

Each capture requires a new filename. File URLs identify supported locally accessible documents. Window titles alone cannot distinguish duplicate names, changed accounts or unrelated drafts. Restore reports partial coverage when a window has no usable identity. A window snapshot stores metadata and relies on separate checkpoints for unsaved content.

To monitor saved-file windows in the foreground, run the following command. Stopping the monitor retains its checkpoints. The monitor samples every five seconds and allows a twenty-second grace period for an editor whose windows disappear during shutdown. A file intentionally closed immediately before quit can still be present in that interval's checkpoint.

```sh
.build/release/office-resume watch "$HOME/Library/Application Support/Office Resume/Monitor"
```

For login testing, generate a LaunchAgent definition with the executable's absolute path. Keep the release build at that location. macOS may require a separate Accessibility grant for the launched executable. To remove the login agent, boot it out and remove its plist.

```sh
mkdir -p "$HOME/Library/LaunchAgents"
agent="$HOME/Library/LaunchAgents/local.office-resume.monitor.plist"
python3 scripts/monitor-plist.py .build/release/office-resume > "$agent"
launchctl bootstrap "gui/$(id -u)" "$agent"
# To stop and unregister:
# launchctl bootout "gui/$(id -u)" "$agent"
# rm "$agent"
```

## Planned Word sessions

Build the release executable. Run the installer once for the macOS user who will run both commands. Word loads the global template from its Startup folder on its next normal launch. With Word already open, load the template through **Tools → Templates and Add-ins → Add**, then check its entry. For a custom Startup path or a temporary test, use `--bridge-only` and select the template in Word. Run `setup-word` to request Word Automation and Accessibility access. It opens Word if necessary. Approve the requests in macOS, then rerun the command to check access.

```sh
swift build -c release
scripts/install-word-session.sh
.build/release/office-resume setup-word
.build/release/office-resume probe-word-capture
```

The capture probe writes an inspectable, private generation and leaves every application open. It captures all Word documents, including unsaved text. The template sources are `AddIn/OfficeResumeCapture.bas` and `AddIn/OfficeResumeRestore.bas`. To rebuild the template, import these two modules into a new blank Word document in the VBA editor and save it as a Word Macro-Enabled Template named `OfficeResumeWord.dotm`. The installer compiles the AppleScriptTask bridge and copies the Python helpers into Word’s per-user Application Scripts directory. The existing HTTPS service and task pane are optional for the separate periodic-checkpoint workflow. [Word’s whole-document XML property](https://learn.microsoft.com/en-us/office/vba/api/word.document.wordopenxml) · [Microsoft’s AppleScriptTask documentation](https://learn.microsoft.com/en-us/office/vba/office-mac/applescripttask)

With only Word running, each command is one user action.

```sh
.build/release/office-resume quit-office
.build/release/office-resume resume-office
```

| Captured item | Resume behavior |
| --- | --- |
| Named, local DOCX with unchanged disk bytes | Reopens the original. Supported body edits reappear unsaved, including bold formatting. A native save writes to that original. A semantically unchanged capture reopens clean. |
| Original changed or disappeared after capture | Opens an editable copy named `Recovered …` in that generation’s restore directory. The newer original retains its bytes. |
| Never-saved Word document | Opens its complete captured DOCX as an identifiable editable working copy. Command-S saves the working copy. |
| Already restored or ambiguous window | Recognized open windows retain subsequent edits. Ambiguous association is reported with the document name. |

Capture requires one window per document on a stable display configuration. Word exports and rechecks each complete document, with a combined 128 MiB budget for the in-memory Flat OPC strings. Clean local documents and never-saved documents can contain rich content. A dirty named document requires a demonstrably lossless transfer of its changed text and supported character formatting onto the unchanged original. Unsupported changed objects, sections or package parts stop quit. Read-only, protected, cloud-managed, AutoSave-enabled or multiply viewed originals are outside this adapter’s coverage. Unsaved global templates, incomplete exports, ambiguous identities and other running Office apps also stop the command.

The state directory is `~/Library/Application Support/Office Resume/Word`. A single atomic pointer records the complete generation and pending quit. The monitor shares the command lock and observes that intent across process launches. Immutable packages live under `generations`, editable copies under `restores`, and diagnostic captures under `probes`. If Word stays running after a committed quit attempt, the same process can retry Quit Office and publish a fresh generation after another complete capture. Older generations remain available until the user removes them. Copy an immutable package to another location before editing it manually.

### Native verification

Word 16.119 on macOS 27.2.1 produced these results. During resume testing the helper used complete packages from the real capture probe and a disposable committed session. The tester closed the fixture documents individually while Word stayed open.

| Check | Observed result |
| --- | --- |
| Whole-session export | One CLI request captured distinct final North and South text in bold from a changed named DOCX and a never-saved document. Each package passed validation and a second live read agreed. |
| Editable resume | Both reopened windows contained their own marker. Their Word frames matched the captured frames. Both accepted further typing, and three retries kept one window per document. |
| File identity | The named original stayed byte-identical through resume. Native Command-S saved the new bold text to the original path. After its bytes changed, another resume opened a separate recovered DOCX. A clean named fixture reopened clean. |
| Incomplete capture | With a supported named document first and an RTF second, the native probe named the RTF and stopped. Both pre-existing dirty documents retained their edits and the previous complete packages were readable. |
| Full planned relaunch | Excel, PowerPoint and Outlook were running in this login. The public quit command refused the mixed session. A Word-only native quit, closed interval and reopen with measured prompt and action counts remain unverified. |

For the public-command acceptance test, use a disposable Mac account with the project’s Word integration configured and no existing planned session. Close its other Office apps, then run `uv run scripts/verify-word-session.py round-trip .build/release/office-resume`. The test creates two fixtures, runs Quit Office and Resume Office, checks the window inventory, positioning, editability, retry and observed prompts, then saves the named original with ⌘S. It retains the synthetic checkpoint and prints the fixture directory for inspection.

## Test editable recovery copies

Use Python 3.11 or later and a TLS certificate trusted by Office on this Mac for `localhost`. Run the service with its certificate and private key. It listens on IPv4 loopback and stores documents under the current user's Application Support directory. The generated manifest contains a local pairing token. Keep that manifest private.

```sh
python3 AddIn/serve.py --cert /path/to/localhost.crt --key /path/to/localhost.key
```

Sideload the generated `OfficeResume.xml` into the chosen Office app and open **Office Resume** from its Add-ins menu. Select **Start checkpoints** in a disposable document, make an unsaved edit, wait for a successful checkpoint, and open a duplicate of the displayed file. Check formatting and editability in Word, formulas in Excel, and editable objects in PowerPoint. [Microsoft’s Mac sideloading instructions](https://learn.microsoft.com/en-us/office/dev/add-ins/testing/sideload-an-office-add-in-on-mac)

Each open pane session gets its own folder. Successful exports run about thirty seconds apart and retain the latest and previous distinct packages. Closing the pane stops capture. The prototype accepts packages up to 128 MiB and keeps completed session folders until the user removes them. The Office JavaScript runtime loads from Microsoft's hosting service. Document uploads go to the paired local service. Microsoft documents whole-document export for all three Mac editors and identifies limitations such as Excel VBA signatures. [Document API](https://learn.microsoft.com/en-us/javascript/api/office/office.document?view=office-js) · [File type details](https://learn.microsoft.com/en-us/javascript/api/office/office.filetype)

## Test Outlook

```sh
.build/release/office-resume capture-outlook ~/outlook-session.json
.build/release/office-resume restore-outlook ~/outlook-session.json
```

Outlook capture can store mail content in owner-readable local JSON. Restore opens identifiable existing items and reports skipped windows. Two plausible matches, an unavailable item or an unsupported Outlook view require user reconciliation. The adapter has no send operation. A release needs a verified round trip for an open draft with recipients, formatted body and attachment bytes, after an Outlook restart and after Mac login.

## Verify native Word save behavior

With Word open and no documents open, run `uv run scripts/verify-word-session.py save-path`. The probe opens two disposable DOCX files, applies one formatted body edit to the original in memory, then sends ⌘S to Word. It checks that the original bytes change only on save and that the saved file contains the expected bold text. It closes the fixtures and leaves Word running. This tests Word's native save behavior independently of session capture and relaunch.
