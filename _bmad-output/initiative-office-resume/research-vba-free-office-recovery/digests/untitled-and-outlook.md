# Untitled documents, Outlook drafts and the public commands

Native tests on macOS 27.2.1 with Office 16.119, December 5, 2026. Disposable local inputs and capture files were staged under `~/.OfficeResume/Temp/`. The tests ran in the current login. A real host exit and relaunch is distinct from a physical Mac restart.

## Integrated editor adapters, December 5

The Swift integration fixture opened a clean named file, an edited named file and an edited untitled file per editor. It forced the untitled export to fail, checked the named saves and the fallback, retried preparation, entered final edits and closed the documents. After host exit the fixture replaced a named original on disk. It resumed, edited a live document and resumed again. The fixture then sent ⌘S to the independently identified untitled result and canceled the native Save dialog. [Fixture driver](../../../../Tests/native_editor_session.py) · [Swift integration test](../../../../Tests/OfficeResumeTests/EditorSessionTests.swift)

| Editor | Documents after retry | Content observed | First save |
|---|---|---|---|
| Word | 3 of 3, zero duplicates | Original dirty DOCX and private capture retained bold text and the header. The editable untitled document retained Normal.dotm. | Offered a destination. Cancel preserved the empty path. |
| Excel | 3 of 3, zero duplicates | Edited input and formula survived. The formula recalculated to 46 in the restored workbook. | Offered a destination. Cancel preserved the empty path. |
| PowerPoint | 3 of 3, zero duplicates | Restored both slides and the changed editable text object. | Offered a destination. Cancel preserved the empty path. |

For all three editors, both named documents remained protected after the forced failure. The untitled source stayed open. The editable fallback packages contained the body text, cell input and formula text, or slide text that Office exposed. Retrying captured the full native file. Edits made between preparation and close survived in the original and the native untitled capture. Resume opened the external update and preserved the later unsaved edit when repeated.

These runs used local DOCX, XLSX and PPTX fixtures and the actual editor adapter entry points. Each host exited and relaunched. These runs exercised one view per document. Multiple views of the same file, status-menu dispatch and an actual macOS login have separate acceptance checks. The fixture did not measure every transient modal window during startup. [Editor implementation](../../../../Sources/OfficeResume/EditorSession.swift)

## Earlier adapter and public-command probes

| Test | Observed result |
|---|---|
| Word untitled | A formatted main-range copy retained the bold body and missed the primary header. Explicit header transfer retained both. Word created an editable pathless document with the original attached template. Its first ⌘S opened Save. |
| Excel untitled | Saved a genuinely pathless, edited workbook to a private XLSX, quit Excel, and opened a template made from that capture. The workbook reopened pathless with the edited cell, formula and calculated result. After deleting the transfer template, a further edit and ⌘S opened Save. Cancel kept it pathless. |
| PowerPoint untitled | Saved an edited, pathless two-slide presentation to a private PPTX and quit PowerPoint. A template made from the capture opened a pathless presentation. The edit remained in the original shape and the second slide survived. After deleting the template, a further edit and ⌘S opened Save. Cancel kept it pathless. |
| New Outlook draft | Created an unaddressed message with a bold body and a small text attachment. After a real Outlook restart, an independent read of the Gmail Drafts mailbox matched the test message, body text, attachment name, size and extracted text. The native restore adapter restored both main views and skipped the compose window. Its local fallback recovered the subject and plain text. |
| Outlook reply | Opened a synthetic incoming EML in Outlook, invoked Reply, typed a distinctive edit and saved the unsent draft. After a second Outlook restart the mailbox still contained the edited reply. The native restore adapter recovered text and skipped the compose window. This fixture used a file as its parent. It does not verify linkage to a pre-existing mailbox conversation. |
| Public Quit Office and Resume Office | Ran the release executable with all four hosts running, a newly edited DOCX, XLSX and PPTX and the reply draft. Quit exited 1 at its unconditional guard. Resume exited 1 because there was no completed Word session. All three editors still held their edits and Outlook stayed open. The public commands failed this acceptance test. |

## Reproduction and implementation notes

Run `uv run scripts/verify-untitled-editors.py` with Excel and PowerPoint closed. The harness first grants the app access to a specific disposable output by opening it normally. The PowerPoint save accepts a POSIX file descriptor constructed outside the app’s AppleScript terminology context. A fresh ungranted destination produced a folder-access prompt in an earlier experiment. The Excel fixture temporarily suppresses alerts around overwriting the precreated fixture and restores the setting. Verify actual package contents before closing. To reopen, the harness changes the package’s main content type to XLTX or POTX and opens that disposable template. This covers ordinary XLSX and PPTX fixtures. Macro-enabled formats, signed packages, external links and embedded media require their own coverage. [Native editor test](../../../../scripts/verify-untitled-editors.py)

Run `uv run scripts/verify-word-session.py untitled-copy` for the Word fixture. In Outlook, the native accessibility result became available after the compose view finished loading. The public restore command wrote the extracted text locally. A visible editable compose window is the acceptance criterion. Gmail was used only as an independent observer in this experiment and is not a runtime dependency. [Word fixture](../../../../scripts/verify-word-session.py) · [Outlook adapter](../../../../Sources/OfficeResume/Resources/outlook.js) · [Command dispatch](../../../../Sources/OfficeResume/main.swift)
