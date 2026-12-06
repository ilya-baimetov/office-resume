# Native named-file saves on Mac

On December 5, 2026, Word, Excel and PowerPoint 16.119 each persisted two successive edits to the same local file on macOS 27.2.1. Each host performed the first save while the document was open and saved the later edit during close. The test read the actual Office file at its original path after both saves, confirmed the host exited, relaunched it, and read the final value from the reopened document. All fixtures lived under `~/.OfficeResume/Temp/`. [Repeatable native test](../../../../scripts/verify-named-saves.py)

| Host and fixture | Evidence in the original after close | Evidence after app relaunch |
|---|---|---|
| Word, single-section DOCX | Final paragraph contained the later edit in bold. The original primary header remained. | Word reopened the final paragraph. |
| Excel, XLSX | A1 changed from 17 to 23. B1 retained the formula `=A1*2`, and its stored calculation changed from 34 to 46. | Excel reopened A1 with the value 23. |
| PowerPoint, two-slide PPTX | The original text box contained the later edit. The second slide retained its text. | PowerPoint reopened the original shape with the final text. |

## What happens when an untitled capture is incomplete?

With the named Word file open and its first edit saved, the test copied only the main formatted range of a separate untitled document. The bold body transferred, the primary header was missing, and the source still had unsaved changes and no path. The test deliberately stopped that transfer. The named file retained its saved edit. A subsequent real ⌘S wrote the next edit to its original path. In a separate run, copying the untitled header explicitly restored the fixture’s header, template and bold text into a new pathless document. Its first ⌘S opened Word’s Save dialog. [Word fixture](../../../../scripts/verify-word-session.py)

A separate negative control interrupted the old Save As sequence after Word had attached the live window to a private file. The next ⌘S wrote the new text only to that private file. The original’s SHA-256 stayed unchanged. Use ordinary in-place saves for named files. Record untitled outcomes separately.

## Scope and repeatability

Run `uv run scripts/verify-named-saves.py` with the three editors closed for the process-relaunch case. The harness names each fixture individually. If an editor is already running, it verifies document reopen and leaves the app running. The successful run used native AppleScript commands and no VBA. PowerPoint displayed a Copilot introduction after one earlier relaunch. It prevented a cleanup quit with no presentations open. Dismissing it allowed the repeat run to finish. This is relevant to unattended quit even when document saves succeed.

The production Quit Office command remains disabled. This run covered local files, one document view per fixture, and real application restarts in the same login. A physical Mac restart, cloud conflicts and Outlook draft recovery still need separate end-to-end evidence. The Swift suite passed all 12 tests with Word running and no document windows. The Python suite passed all 23 tests.
