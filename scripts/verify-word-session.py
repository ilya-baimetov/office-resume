# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0"]
# ///
"""Native Word save and planned-session checks with disposable fixtures."""

import argparse
from contextlib import contextmanager
from hashlib import sha256
import os
from pathlib import Path
import platform
import subprocess
from tempfile import TemporaryDirectory, mkdtemp
import time
from uuid import uuid4

from profile_scratch import temporary_root

from docx import Document


def word(script, *arguments):
    source = f'on run argv\ntell application id "com.microsoft.Word"\n{script}\nend tell\nend run'
    result = subprocess.run(
        ["osascript", "-", *map(str, arguments)], input=source, text=True,
        capture_output=True, timeout=20, check=False,
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def open_fixture(path):
    # LaunchServices gives sandboxed Word access to this particular fixture.
    subprocess.run(["open", "-b", "com.microsoft.Word", str(path)], check=True)
    for _ in range(50):
        if word("return exists document (item 1 of argv)", path.name) == "true":
            return
        time.sleep(0.1)
    raise RuntimeError(f"Word did not open {path.name}")


def send_save(target):
    word("activate object document (item 1 of argv)", target.name)
    word("""
        if (POSIX path of ((full name of active document) as alias)) is not (item 1 of argv) then error "Fixture lost focus"
        activate
        delay 0.3
        if (POSIX path of ((full name of active document) as alias)) is not (item 1 of argv) then error "Fixture lost focus"
        tell application "System Events" to tell process "Microsoft Word"
            if not frontmost then error "Word lost focus"
            key code 1 using command down
        end tell
    """, target.resolve())


def wait_for_save(original, before):
    for _ in range(50):
        if sha256(original.read_bytes()).digest() != before:
            break
        time.sleep(0.1)


def check_original_save(folder):
    prefix = uuid4().hex
    original = folder / f"{prefix}-original.docx"
    recovery = folder / f"{prefix}-recovery.docx"
    marker = "Final bold edit"
    for path, content, bold in ((original, "Baseline", False), (recovery, marker, True)):
        doc = Document()
        doc.add_paragraph().add_run(content).bold = bold
        doc.save(path)
    before = sha256(original.read_bytes()).digest()
    try:
        open_fixture(recovery)
        open_fixture(original)
        verification = folder / f"{prefix}-verify.docx"
        Document().save(verification)
        open_fixture(verification)
        word("close document (item 1 of argv) saving no", verification.name)
        adapter = Path(__file__).resolve().parents[1] / "Sources/OfficeResume/Resources/word_resume.applescript"
        args = ["osascript", str(adapter), "apply", str(original), str(recovery), str(verification)]
        subprocess.run(args, check=True, timeout=40, capture_output=True)
        exported = Document(verification)
        if exported.paragraphs[0].text != marker or not exported.paragraphs[0].runs[0].bold:
            raise RuntimeError("The exported live verification copy lost the formatted edit")
        blocked = subprocess.run(args, text=True, timeout=40, capture_output=True)
        if blocked.returncode == 0 or "live edits" not in blocked.stderr:
            raise RuntimeError("A second apply did not refuse the dirty destination")
        saved = word("return saved of document (item 1 of argv)", original.name)
        if saved != "false" or sha256(original.read_bytes()).digest() != before:
            raise RuntimeError("Expected an edited Word window and the original bytes on disk")
        send_save(original)
        wait_for_save(original, before)
        paragraphs = Document(original).paragraphs
        if [p.text for p in paragraphs] != [marker] or not paragraphs[0].runs[0].bold:
            raise RuntimeError("The original DOCX did not receive the formatted edit on Command-S")
        print("PASS: Word kept the original bytes through restore. Command-S saved the bold edit to the original.")
    finally:
        for path in (original, recovery):
            word("if exists document (item 1 of argv) then close document (item 1 of argv) saving no", path.name)


def check_untitled_copy(folder, *, stop_after_body=False):
    """Measure which Word stories survive a formatted-range copy from a pathless document."""
    token = uuid4().hex
    output = folder / (token + ".docx")
    Document().save(output)
    open_fixture(output)
    word("close document (item 1 of argv) saving no", output.name)
    source = word("set d to make new document\nset content of text object of d to item 1 of argv\nreturn name of d",
                  "Body-" + token)
    clone = None
    restored = None
    try:
        word("""
            set d to document (item 1 of argv)
            set bold of font object of text object of d to true
            set h to get header section 1 of d index header footer primary
            set content of text object of h to (item 2 of argv)
        """, source, "Header-" + token)
        clone = word("""
            set d to document (item 1 of argv)
            set c to create new document attached template (full name of attached template of d)
            return name of c
        """, source)
        if clone == source:
            raise RuntimeError("Word reused the source")
        word("""
            set s to document (item 1 of argv)
            set c to document (item 2 of argv)
            if path of s is not "" or path of c is not "" then error "Expected two pathless windows"
            set srcRange to create range s start 0 end ((end of content of text object of s) - 1)
            set dstRange to create range c start 0 end ((end of content of text object of c) - 1)
            set formatted text of dstRange to formatted text of srcRange
            save as c file name (item 3 of argv) file format format document add to recent files false
        """, source, clone, output)
        still_dirty = word("""
            set d to document (item 1 of argv)
            return path of d is "" and (not saved of d)
        """, source)
        result = Document(output)
        body_ok = any(run.text == "Body-" + token and run.bold
                      for para in result.paragraphs for run in para.runs)
        header_ok = any(para.text == "Header-" + token for para in result.sections[0].header.paragraphs)
        if not body_ok or still_dirty != "true":
            raise RuntimeError("The copy lost the formatted body or changed the source's unsaved state")
        print("External formatted-range copy: source still pathless and dirty; bold body preserved; "
              + ("header preserved." if header_ok else "header missing."))
        if stop_after_body:
            if header_ok:
                raise RuntimeError("Fixture no longer reproduces the partial header capture")
            return
        word("""
            set s to document (item 1 of argv)
            set c to document (item 2 of argv)
            set actualPath to POSIX path of ((full name of c) as alias)
            if actualPath is not (item 3 of argv) then error "Wrong copy"
            set h1 to get header section 1 of s index header footer primary
            set h2 to get header section 1 of c index header footer primary
            set formatted text of text object of h2 to formatted text of text object of h1
            save c
        """, source, output.name, output)
        if not any(p.text == "Header-" + token for p in Document(output).sections[0].header.paragraphs):
            raise RuntimeError("The explicit header copy was missing from the DOCX")
        adapter = Path(__file__).resolve().parents[1] / "Sources/OfficeResume/Resources/word_resume.applescript"
        result = subprocess.run(["osascript", str(adapter), "new-from-capture", str(output)],
                                capture_output=True, text=True, check=True, timeout=40)
        restored = result.stdout.splitlines()[0]
        verified = word("""
            set s to document (item 1 of argv)
            set r to document (item 2 of argv)
            set h to get header section 1 of r index header footer primary
            return {path of r is "", not saved of r, path of s is "", not saved of s, ¬
                full name of attached template of r is full name of attached template of s, ¬
                content of text object of r is content of text object of s, ¬
                bold of font object of first character of text object of r, ¬
                (content of text object of h as text) starts with (item 3 of argv)}
        """, source, restored, "Header-" + token)
        if verified.split(", ") != ["true"] * 8:
            raise RuntimeError("Path, dirty state, template, text, bold and header checks: " + verified)
        word("""
            activate object document (item 1 of argv)
            activate
            if name of active document is not (item 1 of argv) or path of active document is not "" then error "Unexpected document"
            tell application "System Events" to tell process "Microsoft Word"
                if not frontmost then error "Word lost focus"
                key code 1 using command down
            end tell
        """, restored)
        # Inspect only the frontmost Word save sheet, then cancel it without writing a file.
        sheet = subprocess.run(["osascript", "-"], text=True, capture_output=True, timeout=12, input='''
            tell application "System Events" to tell process "Microsoft Word"
                repeat 25 times
                    if exists sheet 1 of front window then
                        set panel to sheet 1 of front window
                        set sawSave to false
                        set cancelButton to missing value
                        set panelItems to entire contents of panel
                        repeat with uiItem in panelItems
                            if role of uiItem is "AXButton" then
                                if name of uiItem is "Save" then set sawSave to true
                                if name of uiItem is "Cancel" then set cancelButton to contents of uiItem
                            end if
                        end repeat
                        if sawSave and cancelButton is not missing value then
                            click cancelButton
                            return "cancelled-save"
                        end if
                    end if
                    delay 0.15
                end repeat
                error "Expected Word's first-save sheet"
            end tell
        ''')
        if sheet.stdout.strip() != "cancelled-save":
            raise RuntimeError(sheet.stderr.strip() or "First-save dialog unavailable")
        if word('return path of document (item 1 of argv) is ""', restored) != "true":
            raise RuntimeError("Cancelling the Save dialog changed the original file association")
        print("Explicit header capture: DOCX verified; restored a separate pathless document with its "
              "template, bold text and primary header. The first Command-S opened the Save dialog; cancelling kept the document untitled.")
    finally:
        for name in (restored, output.name, clone, source):
            if name:
                word("""
                    if exists document (item 1 of argv) then
                        set d to document (item 1 of argv)
                        if path of d is "" then
                            if (content of text object of d as text) starts with (item 2 of argv) then close d saving no
                        else if (POSIX path of ((full name of d) as alias)) is (item 3 of argv) then
                            close d saving no
                        end if
                    end if
                """, name, "Body-" + token, output)


def office_running(app_name):
    # The running query does not launch a closed app.
    query = f'application id "com.microsoft.{app_name}" is running'
    return subprocess.check_output(["osascript", "-e", query], text=True).strip() == "true"


def require_empty_office_session():
    for name in ("Excel", "Powerpoint", "Outlook"):
        if office_running(name):
            raise SystemExit(f"{name} is open. The round trip can run once the other Office apps are closed.")
    if office_running("Word") and word("return count of documents") != "0":
        raise SystemExit("The native round trip requires an empty Word session.")
    root = Path.home() / ".OfficeResume/Word"
    if (root / "state.json").exists() or (root / "active.json").exists():
        raise SystemExit("An existing Word session or capture is present. The round trip stopped to preserve it.")
    if os.environ.get("OFFICE_RESUME_WORD_ROOT"):
        raise SystemExit("Run the public commands with the production bridge and its default store.")


@contextmanager
def observe_prompts(folder):
    stop = folder / "observer-stop"
    script = Path(__file__).with_name("observe-word-prompts.swift")
    with subprocess.Popen(["swift", str(script), str(stop)], stdout=subprocess.PIPE, text=True) as observer:
        try:
            if observer.stdout.readline().strip() != "ready":
                raise RuntimeError("Native prompt observer could not start")
            yield observer
        finally:
            stop.touch()
            try:
                out, _ = observer.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                observer.kill()
                observer.wait()
                raise RuntimeError("Prompt observer timed out")
            if out:
                print(out.strip(), flush=True)


def run_action(binary, action):
    subprocess.run([str(binary), action], timeout=120, check=True)


def fixture_windows(markers, stage):
    matches = {}
    for marker in markers:
        names = word("""
            set markerText to item 1 of argv
            set matchedNames to {}
            repeat with i from 1 to (count of windows)
                set windowDoc to document of window i
                set fixtureText to content of text object of windowDoc
                if fixtureText is markerText or fixtureText is (markerText & return) then
                    set end of matchedNames to (get name of windowDoc)
                end if
            end repeat
            set AppleScript's text item delimiters to linefeed
            return matchedNames as text
        """, marker)
        matches[marker] = names.splitlines()
    total = int(word("return count of windows"))
    documents = int(word("return count of documents"))
    missing = sum(not names for names in matches.values())
    duplicate = sum(max(len(names) - 1, 0) for names in matches.values())
    unexpected = total - sum(map(len, matches.values()))
    print(f"{stage}: {documents} documents, {total} windows, {missing} missing, "
          f"{duplicate} duplicate, {unexpected} unrecognized.", flush=True)
    if missing or duplicate or unexpected or documents != len(markers):
        raise RuntimeError(f"{stage}: fixture inventory differs from the expected session")
    return {marker: names[0] for marker, names in matches.items()}


def round_trip(binary, folder):
    name = uuid4().hex
    original = folder / f"office-resume-{name}.docx"
    named_marker = f"Named-{name}"
    untitled_marker = f"Untitled-{name}"
    doc = Document()
    doc.add_paragraph("Original saved text")
    doc.save(original)
    open_fixture(original)
    word("""
        set doc to document (item 1 of argv)
        if (POSIX path of ((full name of doc) as alias)) is not (item 2 of argv) then error "Unexpected fixture path"
        set content of text object of doc to "Baseline saved by Word"
        save doc
    """, original.name, original.resolve())
    before = sha256(original.read_bytes()).digest()
    unnamed = word("""
        set fixture to make new document
        return name of fixture
    """)
    geometry = {}
    for target, marker in ((original.name, named_marker), (unnamed, untitled_marker)):
        geometry[marker] = word("return bounds of active window of document (item 1 of argv)", target)
        word("""
            set doc to document (item 1 of argv)
            set content of text object of doc to (item 2 of argv)
            set bold of text object of doc to true
        """, target, marker)
    if word("return (count of documents) is 2 and (count of windows) is 2") != "true":
        raise RuntimeError("Unexpected Word documents; fixtures left open for inspection")
    print(f"macOS {platform.mac_ver()[0]}, Word {word('return version')}.", flush=True)
    with observe_prompts(folder) as observer:
        time.sleep(0.4)
        run_action(binary, "quit-office")
        if office_running("Word"):
            raise RuntimeError("Quit Office returned while Word was still running")
        if sha256(original.read_bytes()).digest() != before:
            raise RuntimeError("Quit Office changed the named original")
        # Cover a full five-second monitor polling interval before explicit resume.
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            time.sleep(0.2)
            if office_running("Word"):
                raise RuntimeError("Word reopened before Resume Office")
        run_action(binary, "resume-office")
        time.sleep(0.4)
    print("Completed 2 planned actions (Quit Office, Resume Office).", flush=True)
    if not office_running("Word"):
        raise RuntimeError("Resume Office returned without reopening Word")
    if sha256(original.read_bytes()).digest() != before:
        raise RuntimeError("Resume Office changed the named original before Save")
    restored = fixture_windows((named_marker, untitled_marker), "Resume")
    if restored[named_marker] != original.name:
        raise RuntimeError("Named fixture reopened under a different name")
    for marker, target in restored.items():
        frame = word("return bounds of active window of document (item 1 of argv)", target)
        print(f"{marker}: original bounds [{geometry[marker]}], resumed bounds [{frame}].", flush=True)
        if frame != geometry[marker]:
            raise RuntimeError(f"{marker}: restored window placement differs from the fixture")
        word("""
            set doc to document (item 1 of argv)
            set t to item 2 of argv
            if (content of text object of doc) does not contain t then error "Wrong content"
            set r to create range doc start 0 end (length of t)
            if (bold of r) is not true then error "Bold formatting missing"
            set content of r to (t & " verified")
        """, target, marker)
        print(f"{marker}: bold verified in Word, follow-up edit applied.", flush=True)
    run_action(binary, "resume-office")
    edited = {marker + " verified": target for marker, target in restored.items()}
    if fixture_windows(edited, "Retry") != edited:
        raise RuntimeError("Repeated resume changed a fixture's window association")
    send_save(original)
    wait_for_save(original, before)
    if not any(named_marker + " verified" in p.text for p in Document(original).paragraphs):
        raise RuntimeError("Command-S did not save the resumed edits to the original path")
    for target in restored.values():
        word("close document (item 1 of argv) saving no", target)
    print("PASS: both fixture windows resumed and accepted further edits. Repeating resume preserved those edits. Command-S wrote to the original.", flush=True)
    if observer.returncode:
        raise RuntimeError("Recovery passed. The observer could not confirm a prompt-free, unattended run.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("save-path", help="probe Word's native formatted-text restore and Command-S")
    modes.add_parser("untitled-copy", help="measure external formatted-range capture on a disposable Word document")
    session = modes.add_parser("round-trip", help="exercise public commands with disposable documents in the current login")
    session.add_argument("binary", type=Path)
    args = parser.parse_args()
    if args.mode == "round-trip":
        require_empty_office_session()
        # Preserve the synthetic inputs and the checkpoint on failure for diagnosis.
        folder = Path(mkdtemp(dir=temporary_root(), prefix="office-resume-word-roundtrip-"))
        print(f"Disposable fixture directory: {folder}", flush=True)
        round_trip(args.binary.resolve(strict=True), folder)
    else:
        if office_running("Word") and word("return count of documents") != "0":
            raise SystemExit("Run the probe when Word has no documents open.")
        with TemporaryDirectory(dir=temporary_root(), prefix="office-resume-save-") as directory:
            if args.mode == "untitled-copy":
                check_untitled_copy(Path(directory))
            else:
                check_original_save(Path(directory))


if __name__ == "__main__":
    main()
