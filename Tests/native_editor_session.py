# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Native integration test. Run with uv run Tests/native_editor_session.py [Word Excel PowerPoint]."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time
from uuid import uuid4
from xml.etree.ElementTree import fromstring
from zipfile import ZipFile

repo = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(repo / "scripts"))
from profile_scratch import temporary_root

h = runpy.run_path(str(repo / "scripts/verify-named-saves.py"))
as_template = runpy.run_path(str(repo / "scripts/verify-untitled-editors.py"))["as_template"]


def run(app, folder):
    kind, ext = h["KINDS"][app]
    bundle = "com.microsoft." + ("Powerpoint" if app == "PowerPoint" else app)
    office = lambda body, *args: h["office"](app, body, *args)
    was_running = h["running"](app)
    if was_running and office(f"return count {kind}s") != "0":
        raise RuntimeError(f"{app} already has open documents")
    token = uuid4().hex
    dirty, clean = [folder / (token + suffix + ext) for suffix in ("-edited", "-clean")]
    for file in (dirty, clean):
        h["make_fixture"](app, file)

    def open_file(file):
        subprocess.run(["open", "-g", "-b", bundle, file], check=True)
        time.sleep(0.6)

    def target(name, body, *args):
        return office(f"set f to {kind} (item 1 of argv)\n" + body, name, *args)

    field = h["FIELDS"][app].replace("fixture", "f")
    def edit(name):
        literal = '22' if app == "Excel" else '"22"'
        target(name, f"set {field} to {literal}" + (
            "\nset bold of font object of text object of f to true" if app == "Word" else ""))

    def list_items():
        manifest = json.loads((folder / "state/editor.json").read_bytes())
        return manifest["items"]

    open_file(clean)
    open_file(dirty)
    if app == "Word":
        name = office("set f to create new document attached template (item 1 of argv)\nreturn name of f", clean)
    else:
        transfer = folder / (token + (".xltx" if app == "Excel" else ".potx"))
        as_template(clean, transfer, app)
        open_file(transfer)
        name = office(f"""repeat 40 times
            repeat with i from 1 to (count {kind}s)
                set f to {kind} i
                if path of f is "" then return name of f
            end repeat
            delay 0.1
        end repeat
        error "Untitled fixture did not open" """)
    assert target(name, "return path of f") == ""
    # A resident monitor or the host itself may restore another document during launch.
    # Verify ownership again before giving the adapter the entire host inventory.
    assert office(f"return count {kind}s") == "3", "Unexpected live documents"
    for path in (dirty, clean):
        actual = target(path.name, "return full name of f as text")
        assert actual == str(path) or target(path.name, "return POSIX path of ((full name of f) as alias)") == str(path)
    edit(name)
    edit(dirty.name)
    (folder / "state").mkdir()
    (folder / "fixtures-ready").write_text(name)
    scratch = os.environ.get("OFFICE_RESUME_BUILD_DIR")
    options = ["--scratch-path", scratch] if scratch else []
    subprocess.run(["swift", "test", *options, "--filter", "EditorSessionTests.testNativeSession"], cwd=repo,
                   env={**os.environ, "OFFICE_RESUME_EDITOR_FIXTURE": str(folder),
                        "OFFICE_RESUME_EDITOR_APP": bundle}, check=True)
    assert office(f"return count {kind}s") == "3"
    rows = list_items()
    assert len(rows) == 3 and all(x["protected"] and x["closed"] and x["restored"] for x in rows)
    untitled = next(x for x in rows if not x["path"])
    capture = folder / "state" / (untitled["id"] + ext)
    fallback = folder / "state" / (untitled["id"] + "-fragment" + ext)
    body_part = {"Word": "word/document.xml", "Excel": "xl/worksheets/sheet1.xml", "PowerPoint": "ppt/slides/slide1.xml"}[app]
    with ZipFile(fallback) as package:
        assert "22" in "".join(fromstring(package.read(body_part)).itertext())
    h["verify_disk"](app, dirty, 23)
    h["verify_disk"](app, capture, 23)
    assert target(clean.name, f"return {field}") in ("23", "23.0")
    assert target(dirty.name, f"return {field}") in ("42", "42.0")
    for path in (clean, dirty):
        assert target(path.name, "return path of f") != ""
        target(path.name, "close f saving yes")
    assert office(f"return count {kind}s") == "1"
    restored = office(f"return name of active {kind}")
    assert target(restored, "return path of f") == ""
    assert target(restored, f"return {field}") in ("23", "23.0")
    if app == "Excel":
        assert target(restored, 'return value of range "B1" of worksheet 1 of f') == "46.0"
    if app == "Word":
        assert target(restored, "return full name of attached template of f").endswith("Normal.dotm")
    if app == "PowerPoint":
        assert target(restored, "return content of text range of text frame of shape 1 of slide 2 of f") == "Keep this slide"
    # Only the independently verified pathless fixture remains. Exercise its physical save shortcut.
    target(restored, f"set {field} to " + ('24' if app == "Excel" else '"24"'))
    office(f'''activate
        if path of active {kind} is not "" then error "Expected untitled fixture"
        tell application "System Events" to tell process "Microsoft {app}"
            if not frontmost then error "Fixture lost focus"
            key code 1 using command down
            repeat 50 times
                set panel to front window
                if exists sheet 1 of panel then set panel to sheet 1 of panel
                if role of panel is "AXSheet" or subrole of panel is "AXDialog" then
                    set saveSeen to false
                    set cancelButton to missing value
                    set controls to entire contents of panel
                    repeat with el in controls
                        if role of el is "AXButton" and name of el is "Save" then set saveSeen to true
                        if role of el is "AXButton" and name of el is "Cancel" then set cancelButton to contents of el
                    end repeat
                    if saveSeen and cancelButton is not missing value then
                        click cancelButton
                        return
                    end if
                end if
                delay 0.15
            end repeat
            error "No native Save dialog"
        end tell''')
    assert target(restored, "return path of f") == ""
    target(restored, "close f saving no")
    assert office(f"return count {kind}s") == "0"
    if not was_running:
        assert h["quit_if_empty"](app, kind)
    print(f"PASS {app}: 3 documents, final edits, external update, live edit on retry, "
          "editable fallback, pathless first-save dialog, zero duplicates", flush=True)


if __name__ == "__main__":
    for name in sys.argv[1:] or ["Word", "Excel", "PowerPoint"]:
        # Preserve failed fixtures for inspection without deleting a host's open files.
        directory = temporary_root() / ("editor-acceptance-" + uuid4().hex)
        directory.mkdir(mode=0o700)
        run(name, directory)
        import shutil
        shutil.rmtree(directory)
