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
    word("activate object document (item 1 of argv)", target)
    word("""
        if name of active document is not (item 1 of argv) then error "Fixture lost focus"
        activate
        delay 0.3
        if name of active document is not (item 1 of argv) then error "Fixture lost focus"
        tell application "System Events" to tell process "Microsoft Word"
            if not frontmost then error "Word lost focus"
            key code 1 using command down
        end tell
    """, target)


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
        saved = word("""
            set src to document (item 1 of argv)
            set dst to document (item 2 of argv)
            set srcEnd to (end of content of text object of src) - 1
            set dstEnd to (end of content of text object of dst) - 1
            set srcRange to create range src start 0 end srcEnd
            set dstRange to create range dst start 0 end dstEnd
            set formatted text of dstRange to formatted text of srcRange
            return saved of dst
        """, recovery.name, original.name)
        if saved != "false" or sha256(original.read_bytes()).digest() != before:
            raise RuntimeError("Expected an edited Word window and the original bytes on disk")
        send_save(original.name)
        wait_for_save(original, before)
        paragraphs = Document(original).paragraphs
        if [p.text for p in paragraphs] != [marker] or not paragraphs[0].runs[0].bold:
            raise RuntimeError("The original DOCX did not receive the formatted edit on Command-S")
        print("PASS: Word kept the original bytes through restore. Command-S saved the bold edit to the original.")
    finally:
        for path in (original, recovery):
            word("if exists document (item 1 of argv) then close document (item 1 of argv) saving no", path.name)


def office_running(app_name):
    # The running query does not launch a closed app.
    query = f'application id "com.microsoft.{app_name}" is running'
    return subprocess.check_output(["osascript", "-e", query], text=True).strip() == "true"


def require_disposable_session():
    for name in ("Excel", "Powerpoint", "Outlook"):
        if office_running(name):
            raise SystemExit(f"{name} is open. Use a Word-only disposable test session.")
    if office_running("Word") and word("return count of documents") != "0":
        raise SystemExit("The native round trip requires an empty Word session.")
    root = Path.home() / "Library/Application Support/Office Resume/Word"
    if (root / "state.json").exists() or (root / "active.json").exists():
        raise SystemExit("A capture already exists. Use a dedicated test account with no prior planned session.")
    if os.environ.get("OFFICE_RESUME_WORD_ROOT"):
        raise SystemExit("Run the public commands with the production bridge and its default store.")



@contextmanager
def observe_prompts(folder, action):
    stop = folder / f"observer-stop-{action}"
    script = Path(__file__).with_name("observe-word-prompts.swift")
    with subprocess.Popen(["swift", str(script), str(stop)], stdout=subprocess.PIPE, text=True) as observer:
        try:
            if observer.stdout.readline().strip() != "ready":
                raise RuntimeError("Native prompt observer could not start")
            yield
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
        if observer.returncode:
            raise RuntimeError("The prompt-free test needs zero observed prompts and zero intervening input")


def run_action(binary, action):
    subprocess.run([str(binary), action], timeout=120, check=True)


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
        set content of text object of doc to "Baseline saved by Word"
        save doc
    """, original.name)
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
    print(f"macOS {platform.mac_ver()[0]}, Word {word('return version')}. Two planned actions: Quit Office and Resume Office.", flush=True)
    with observe_prompts(folder, "quit-office"):
        time.sleep(0.4)
        run_action(binary, "quit-office")
    if office_running("Word"):
        raise RuntimeError("Quit Office returned while Word was still running")
    if sha256(original.read_bytes()).digest() != before:
        raise RuntimeError("Quit Office changed the named original")
    with observe_prompts(folder, "resume-office"):
        run_action(binary, "resume-office")
        time.sleep(0.4)
    if not office_running("Word"):
        raise RuntimeError("Resume Office returned without reopening Word")
    if word("return (count of documents) is 2 and (count of windows) is 2") != "true":
        raise RuntimeError("Expected exactly two restored documents")
    if sha256(original.read_bytes()).digest() != before:
        raise RuntimeError("Resume Office changed the named original before Save")
    # Match the untitled fixture by its private marker rather than its display name.
    restored_untitled = word("""
        repeat with doc in documents
            if (content of text object of doc) contains (item 1 of argv) then return name of doc
        end repeat
        error "Untitled work missing"
    """, untitled_marker)
    for target, marker in ((original.name, named_marker), (restored_untitled, untitled_marker)):
        if word("return bounds of active window of document (item 1 of argv)", target) != geometry[marker]:
            raise RuntimeError("Restored window placement differs from the fixture")
        word("""
            set doc to document (item 1 of argv)
            if (count of windows of doc) is not 1 then error "Expected one window for this fixture"
            set t to item 2 of argv
            if (content of text object of doc) does not contain t then error "Wrong content"
            set r to create range doc start 0 end (length of t)
            if (bold of r) is not true then error "Bold formatting missing"
            set content of r to (t & " verified")
        """, target, marker)
    run_action(binary, "resume-office")
    if word("return (count of documents) is 2 and (count of windows) is 2") != "true":
        raise RuntimeError("Repeated resume duplicated a window")
    for target in (original.name, restored_untitled):
        if word('return (content of text object of document (item 1 of argv)) contains " verified"', target) != "true":
            raise RuntimeError("Repeated resume replaced a later edit")
    send_save(original.name)
    wait_for_save(original, before)
    if not any(named_marker + " verified" in p.text for p in Document(original).paragraphs):
        raise RuntimeError("Command-S did not save the resumed edits to the original path")
    for target in (original.name, restored_untitled):
        word("close document (item 1 of argv) saving no", target)
    print("PASS: both fixture windows resumed and accepted further edits. Repeating resume preserved those edits. Command-S wrote to the original.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    modes.add_parser("save-path", help="probe Word's native formatted-text restore and Command-S")
    session = modes.add_parser("round-trip", help="exercise public commands on a dedicated Word-only test account")
    session.add_argument("binary", type=Path)
    args = parser.parse_args()
    if args.mode == "round-trip":
        require_disposable_session()
        # Preserve the synthetic inputs and the checkpoint on failure for diagnosis.
        folder = Path(mkdtemp(prefix="office-resume-word-roundtrip-"))
        print(f"Disposable fixture directory: {folder}", flush=True)
        round_trip(args.binary.resolve(strict=True), folder)
    else:
        if office_running("Word") and word("return count of documents") != "0":
            raise SystemExit("Run the save-path probe when Word has no documents open.")
        with TemporaryDirectory(prefix="office-resume-save-") as directory:
            check_original_save(Path(directory))


if __name__ == "__main__":
    main()
