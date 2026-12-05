# Office Resume for Mac

Office Resume aims to bring back the user's Office workspace after an app relaunch or Mac restart. The required scope includes saved files, outstanding edits and untitled files in Word, Excel and PowerPoint, plus Outlook windows and editable unfinished drafts.

## Prototype status

| Recovery case | Current behavior | Verification |
| --- | --- | --- |
| Saved local Word, Excel and PowerPoint files | Captures the local document URL, position, size and minimized state. Reopens the original in its editor and places the matching window. Skips ambiguous duplicate views. | Closed and reopened disposable documents in all three native apps. Frames matched the original snapshot. A second restore kept one window per file. Excel returned the fixture text and formula. |
| Office relaunch or macOS login | A per-user monitor checkpoints identified file windows. A new editor process triggers restore. After a new boot, it attempts to reopen editors last observed running with identified files. | A simulated prior-boot checkpoint reopened all three fixture windows. Physical reboot and login-agent permissions still need verification. |
| Unsaved edits and untitled documents | An experimental task pane exports the active document into editable local recovery copies while the pane is open and checkpoints are enabled. The pane displays the copy location. Open a duplicate of the latest copy to resume editing. | The HTTPS service accepted real DOCX, XLSX and PPTX fixtures. Simulated Office callbacks verified slice assembly. Capturing live untitled documents from within each Office host remains unverified. |
| Outlook | A separate adapter captures scriptable windows. For a recognized draft, it records the Outlook item and account IDs, subject, body, recipients and attachment names. Restore attempts to reopen the existing draft in its account's Drafts folder. | The installed Outlook exposed two main-window records and five unresolved records during the read-only inventory. Editable draft recovery, inline compose, attachments and recreation of missing Outlook windows remain unverified. |

The document monitor and the add-in are independent in this prototype. Automatically matching an untitled recovery copy to its prior window and reopening it after a restart is still open work. An Outlook checkpoint containing attachment names depends on Outlook retaining the original attachments. When the mailbox item disappears, the prototype retains any captured draft fields in the private checkpoint.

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
