# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Exercise the native in-place save and close operations on local, disposable Office files."""
import argparse
from hashlib import sha256
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
import time
from uuid import uuid4

from docx import Document
from openpyxl import Workbook, load_workbook
from pptx import Presentation
from pptx.util import Inches

from profile_scratch import temporary_root


def script(source, *args):
    result = subprocess.run(["osascript", "-", *map(str, args)], input=source, text=True,
                            capture_output=True, timeout=35)
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def office(app, body, *args):
    return script(f'on run argv\ntell application id "com.microsoft.{app}"\n'
                  f'with timeout of 15 seconds\n{body}\nend timeout\nend tell\nend run', *args)


def running(app):
    return script(f'application id "com.microsoft.{app}" is running') == "true"


def quit_if_empty(app, kind):
    if office(app, f"return count of {kind}s") != "0":
        return False
    office(app, "quit")
    for _ in range(30):
        if not running(app):
            return True
        time.sleep(0.2)
    raise RuntimeError(f"{app} did not exit")


def make_fixture(app, path):
    if app == "Word":
        doc = Document()
        doc.add_paragraph("1")
        doc.sections[0].header.paragraphs[0].text = "Keep this header"
        doc.save(path)
    elif app == "Excel":
        book = Workbook()
        book.active["A1"] = 1
        book.active["B1"] = "=A1*2"
        book.save(path)
    else:
        deck = Presentation()
        for label in ("1", "Keep this slide"):
            slide = deck.slides.add_slide(deck.slide_layouts[6])
            slide.shapes.add_textbox(Inches(1), Inches(1), Inches(4), Inches(1)).text = label
        deck.save(path)


def verify_disk(app, path, expected):
    if app == "Word":
        doc = Document(path)
        assert doc.paragraphs[0].text == str(expected) and doc.paragraphs[0].runs[0].bold
        assert doc.sections[0].header.paragraphs[0].text == "Keep this header"
    elif app == "Excel":
        sheet = load_workbook(path).active
        assert sheet["A1"].value == expected and sheet["B1"].value == "=A1*2"
        assert load_workbook(path, data_only=True).active["B1"].value == expected * 2
    else:
        deck = Presentation(path)
        assert [slide.shapes[0].text for slide in deck.slides] == [str(expected), "Keep this slide"]


KINDS = {"Word": ("document", ".docx"), "Excel": ("workbook", ".xlsx"),
         "PowerPoint": ("presentation", ".pptx")}
FIELDS = {"Word": "content of text object of fixture",
          "Excel": 'value of range "A1" of worksheet 1 of fixture',
          "PowerPoint": "content of text range of text frame of shape 1 of slide 1 of fixture"}


def test(app, folder):
    kind, suffix = KINDS[app]
    path = folder / (uuid4().hex + suffix)
    was_running = running(app)
    make_fixture(app, path)
    target = f"{kind} (item 1 of argv)"
    field = FIELDS[app]

    def act(body, *args):
        return office(app, f"set fixture to {target}\n" + body, path.name, *args)

    def open_fixture():
        subprocess.run(["open", "-g", "-b", f"com.microsoft.{app}", str(path)], check=True)
        office(app, f'repeat 100 times\nif exists {target} then return\ndelay 0.1\n'
               'end repeat\nerror "Fixture did not open"', path.name)

    def edit(number):
        value = "(item 2 of argv)" + (" as integer" if app == "Excel" else "")
        body = f"set {field} to {value}"
        if app == "Word":
            body += "\nset bold of font object of text object of fixture to true"
        act(body, number)

    try:
        open_fixture()
        version = office(app, "return version")
        edit(17)
        act("save fixture")
        verify_disk(app, path, 17)
        print(f"{app} {version}: first edit verified in original.", flush=True)
        previous = 17
        if app == "Word":
            checks = runpy.run_path(str(Path(__file__).with_name("verify-word-session.py")))
            # Interrupt the untitled transfer after its formatted body has been copied.
            checks["check_untitled_copy"](folder, stop_after_body=True)
            verify_disk(app, path, 17)
            edit(19)
            before = sha256(path.read_bytes()).digest()
            checks["send_save"](path)
            checks["wait_for_save"](path, before)
            verify_disk(app, path, 19)
            print("Word: Command-S still wrote to the original after the incomplete untitled capture.", flush=True)
            previous = 19
        edit(23)
        verify_disk(app, path, previous)
        act("close fixture saving yes")
        if office(app, f"return exists {target}", path.name) != "false":
            raise RuntimeError(f"{app} left the fixture open")
        verify_disk(app, path, 23)
        restarted = not was_running and quit_if_empty(app, kind)
        open_fixture()
        actual = act(f"return {field}").strip()
        assert actual in ("23", "23.0"), (app, actual)
        action = "app quit and relaunch" if restarted else "document close and reopen"
        print(f"PASS {app}: later edit verified in original and after {action}.", flush=True)
    finally:
        if running(app):
            office(app, f"if exists {target} then close {target} saving no", path.name)
            if not was_running:
                quit_if_empty(app, kind)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apps", nargs="*", help="Word, Excel, PowerPoint (default: all)")
    apps = parser.parse_args().apps or list(KINDS)
    failures = []
    for app in apps:
        if app not in KINDS:
            parser.error(f"Unknown host {app}")
        try:
            with TemporaryDirectory(dir=temporary_root(), prefix="named-save-") as run_folder:
                test(app, Path(run_folder))
        except Exception as error:
            failures.append(app)
            print(f"FAIL {app}: {error!r}", flush=True)
    raise SystemExit(bool(failures))
