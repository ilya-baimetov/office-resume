# /// script
# requires-python = ">=3.11"
# dependencies = ["openpyxl==3.1.5", "python-docx==1.2.0"]
# ///
"""Exercise document protection as a cross-app prepare guard. Never issue a quit."""
from contextlib import ExitStack
from hashlib import sha256
from pathlib import Path
import platform
import select
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
from uuid import uuid4

from profile_scratch import temporary_root

from docx import Document
from openpyxl import Workbook
from openpyxl.styles import Protection


def event(app, code, *args):
    source = f'on run argv\ntell application id "com.microsoft.{app}"\n{code}\nend tell\nend run'
    result = subprocess.run(["osascript", "-", *args], input=source, text=True,
                            capture_output=True, timeout=15)
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def word(code, *args):
    return event("Word", "set fixture to document (item 1 of argv)\n" + code, *args)


def excel(code, *args):
    return event("Excel", "set fixture to workbook (item 1 of argv)\n" + code, *args)


def open_fixture(stack, app, path):
    noun = "document" if app == "Word" else "workbook"
    exists = f"return exists {noun} (item 1 of argv)"
    if event(app, exists, path.name) != "false":
        raise RuntimeError("Fixture name collision")
    def cleanup():
        if event(app, exists, path.name) == "true":
            event(app, f"close {noun} (item 1 of argv) saving no", path.name)
    stack.callback(cleanup)
    subprocess.run(["open", "-g", "-b", "com.microsoft." + app, path], check=True)
    for _ in range(50):
        if event(app, exists, path.name) == "true":
            return
        time.sleep(0.1)
    raise RuntimeError("Fixture did not appear: " + path.name)


def read_word(name):
    return word('return content of text object of fixture', name)


def set_word(name, value):
    word('set content of text object of fixture to item 2 of argv', name, value)


def read_cell(name, cell):
    return float(excel('return value of range (item 2 of argv) of worksheet 1 of fixture', name, cell))


def set_cell(name, cell, value):
    excel('set value of range (item 2 of argv) of worksheet 1 of fixture to ((item 3 of argv) as integer)',
          name, cell, str(value))


def protections(wn, xn):
    return (word('return protection type of fixture as text', wn),
            excel('return {protect contents of worksheet 1 of fixture, protect structure of fixture, '
                  'protect windows of fixture}', xn))


def release(wn, xn):
    if word('return protection type of fixture as text', wn) != "no document protection":
        word("unprotect fixture", wn)
    if excel("return protect structure of fixture or protect windows of fixture", xn) == "true":
        excel("unprotect fixture", xn)
    if excel("return protect contents of worksheet 1 of fixture", xn) == "true":
        excel("unprotect (worksheet 1 of fixture)", xn)


def owner(wn, xn, mode):
    word('protect fixture protection type allow only reading', wn)
    print("word-ready", flush=True)
    if sys.stdin.readline().strip() != "prepare-excel":
        raise RuntimeError("Lost the test driver")
    excel('protect worksheet (worksheet 1 of fixture)\nprotect workbook fixture structure true windows true', xn)
    print("both-ready", flush=True)
    if mode == "expiry":
        if select.select([sys.stdin], [], [], 2)[0]:
            raise RuntimeError("Unexpected input during the two-second lease")
        release(wn, xn)
        print("expired-and-released", flush=True)
    else:
        sys.stdin.readline()  # Driver terminates this owner to test loss of its process.


def start_owner(wn, xn, mode):
    return subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "--owner", wn, xn, mode],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def prepare_excel(child):
    child.stdin.write("prepare-excel\n")
    child.stdin.flush()
    milestone(child, "both-ready")


def milestone(child, expected):
    if not select.select([child.stdout], [], [], 40)[0] or child.stdout.readline().strip() != expected:
        raise RuntimeError("Fixture coordinator failed to reach " + expected)


def attempt(action):
    try:
        action()
        return "acknowledged"
    except RuntimeError as exc:
        return "error: " + str(exc)


def verify(folder):
    for app in ("Word", "Excel"):
        running = subprocess.check_output(["osascript", "-e", f'application id "com.microsoft.{app}" is running'],
                                          text=True).strip()
        if running != "true":
            raise RuntimeError(f"Open {app} before running the probe")
    print(f"macOS {platform.mac_ver()[0]}, Word {event('Word', 'return version')}, "
          f"Excel {event('Excel', 'return version')}", flush=True)
    stem = "guard-" + uuid4().hex
    wp, xp = folder / (stem + ".docx"), folder / (stem + ".xlsx")
    extra_w, extra_x = folder / (stem + "-second.docx"), folder / (stem + "-second.xlsx")
    doc = Document()
    doc.add_paragraph("On disk")
    book = Workbook()
    sheet = book.active
    sheet["A1"], sheet["B1"], sheet["C1"] = 5, 10, "=A1+B1"
    sheet["B1"].protection = Protection(locked=False)
    for path in (wp, extra_w):
        doc.save(path)
    for path in (xp, extra_x):
        book.save(path)
    def hashes():
        return [sha256(p.read_bytes()).hexdigest() for p in (wp, xp, extra_w, extra_x)]
    initial_hashes = hashes()
    wn, xn = wp.name, xp.name
    with ExitStack() as stack:
        open_fixture(stack, "Word", wp)
        open_fixture(stack, "Excel", xp)
        set_word(wn, "Word prepared")
        set_cell(xn, "A1", 7)
        if read_word(wn) != "Word prepared" or read_cell(xn, "C1") != 17:
            raise RuntimeError("Baseline edits or dependent formula did not reach the fixture")
        child = start_owner(wn, xn, "terminate")
        try:
            milestone(child, "word-ready")
            baseline_word = read_word(wn)
            word_reply = attempt(lambda: set_word(wn, "Word late edit"))
            print(f"After Word prepare, before Excel prepare: Word write {word_reply}; "
                  f"live text {read_word(wn)!r}, prepared text {baseline_word!r}", flush=True)
            prepare_excel(child)
            both = protections(wn, xn)
            if both[0] != "allow only reading" or both[1].split(", ")[:2] != ["true", "true"]:
                raise RuntimeError(f"Overlapping native guards unverified: {both}")
            print(f"Word protection and Excel contents, structure, windows flags: {both}", flush=True)
            baseline_cells = (read_cell(xn, "A1"), read_cell(xn, "B1"), read_cell(xn, "C1"))
            locked_reply = attempt(lambda: set_cell(xn, "A1", 42))
            unlocked_reply = attempt(lambda: set_cell(xn, "B1", 90))
            current_cells = (read_cell(xn, "A1"), read_cell(xn, "B1"), read_cell(xn, "C1"))
            print(f"Both guards held: locked-cell write {locked_reply}; unlocked-cell write {unlocked_reply}; "
                  f"prepared cells {baseline_cells}, live cells {current_cells}", flush=True)
            # Opening a new named fixture exercises host inventory while old items are protected.
            open_fixture(stack, "Word", extra_w)
            open_fixture(stack, "Excel", extra_x)
            if protections(wn, xn) != both:
                raise RuntimeError("Protection changed during inventory test")
            print("Both hosts accepted an additional file while the original protections remained active.", flush=True)
        finally:
            child.kill()
            child.wait(timeout=10)
            child.stdin.close()
            child.stdout.close()
        after_death = protections(wn, xn)
        print(f"After fixture coordinator termination: {after_death}", flush=True)
        release(wn, xn)
        with start_owner(wn, xn, "expiry") as timed:
            try:
                milestone(timed, "word-ready")
                prepare_excel(timed)
                milestone(timed, "expired-and-released")
                if timed.wait(timeout=10) != 0:
                    raise RuntimeError("Expiry owner failed")
            finally:
                if timed.poll() is None:
                    timed.kill()
        if protections(wn, xn) != ("no document protection", "false, false, false"):
            raise RuntimeError("Expiry owner failed to release its guards")
        set_word(wn, "Word editable after release")
        set_cell(xn, "A1", 31)
        if read_word(wn) != "Word editable after release" or read_cell(xn, "A1") != 31:
            raise RuntimeError("Explicit release failed to return both fixtures to editing")
        print("A live coordinator explicitly released both hosts on lease expiry. Both fixtures accepted edits.")
    if hashes() != initial_hashes:
        raise RuntimeError("A fixture file changed on disk")
    print("Guard rejected: the prepared inventory became stale. Both hosts remained open; fixture files retained their checksums.")


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--owner" and sys.argv[4] in ("terminate", "expiry"):
        owner(*sys.argv[2:])
    elif len(sys.argv) == 1:
        with TemporaryDirectory(dir=temporary_root(), prefix="office-resume-guards-") as tmp:
            verify(Path(tmp))
    else:
        raise SystemExit("Usage: uv run scripts/verify-word-excel-guards.py")
