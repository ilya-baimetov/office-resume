# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Check native whole-file recovery from pathless Excel and PowerPoint fixtures."""
from pathlib import Path
import runpy
import subprocess
import time
from tempfile import TemporaryDirectory
from uuid import uuid4
from zipfile import BadZipFile, ZipFile

from openpyxl import load_workbook
from pptx import Presentation

from profile_scratch import temporary_root

host = runpy.run_path(str(Path(__file__).with_name("verify-named-saves.py")))
office = host["office"]


def as_template(src, dest, app):
    old, new = {
        "Excel": ("spreadsheetml.sheet.main+xml", "spreadsheetml.template.main+xml"),
        "PowerPoint": ("presentationml.presentation.main+xml", "presentationml.template.main+xml"),
    }[app]
    with ZipFile(src) as source, ZipFile(dest, "w") as template:
        for entry in source.infolist():
            data = source.read(entry)
            if entry.filename == "[Content_Types].xml":
                assert data.count(old.encode()) == 1
                data = data.replace(old.encode(), new.encode())
            template.writestr(entry, data)


def test(app, folder):
    kind, ext = host["KINDS"][app]
    template_ext = {"Excel": ".xltx", "PowerPoint": ".potx"}[app]
    was_running = host["running"](app)
    if was_running and office(app, f"return count {kind}s") != "0":
        raise RuntimeError(f"{app} already has documents open")
    token = uuid4().hex
    seed = folder / (token + ext)
    captured = folder / (token + "-capture" + ext)
    transfer = folder / (token + template_ext)
    host["make_fixture"](app, seed)
    host["make_fixture"](app, captured)
    if app == "Excel":
        book = load_workbook(seed)
        book.active["A3"] = token
        book.save(seed)
        identity = 'value of range "A3" of worksheet 1 of f'
    else:
        deck = Presentation(seed)
        deck.slides[1].shapes[0].name = token
        deck.save(seed)
        identity = "name of shape 1 of slide 2 of f"

    def open_path(path):
        subprocess.run(["open", "-b", f"com.microsoft.{app}", str(path)], check=True)
        office(app, f'repeat 100 times\nif (count {kind}s) = 1 then return\ndelay 0.1\nend repeat\nerror "Expected one fixture"')

    def target(body):
        return office(app, f"set f to active {kind}\n" + body)

    def owned():
        name = target("return name of f")
        if token not in name and target(f"return {identity}") != token:
            raise RuntimeError(f"Unrecognized fixture window in {app}")
        return name

    field = host["FIELDS"][app].replace("fixture", "f")
    try:
        # LaunchServices grants the host access to this exact destination.
        open_path(captured)
        owned()
        target("close f saving no")
        as_template(seed, transfer, app)
        open_path(transfer)
        print(app, "template-created document name:", target("return name of f"), flush=True)
        assert target("return path of f") == "", "opening the template did not produce a pathless document"
        assert target(f"return {identity}") == token
        value = "23" if app == "Excel" else '"23"'
        target(f"set {field} to {value}")
        assert target("return saved of f") == "false", "Fixture edit did not make the document dirty"
        if app == "PowerPoint":
            host["script"]('''on run argv
                set dest to POSIX file (item 1 of argv)
                tell application id "com.microsoft.PowerPoint"
                    with timeout of 10 seconds
                        save active presentation in dest as save as Open XML presentation
                    end timeout
                end tell
            end run''', captured)
        else:
            # The file was precreated and opened to grant sandbox access. Limit overwrite
            # suppression to this deliberately isolated workbook and restore the setting.
            office(app, '''set oldAlerts to display alerts
                try
                    set display alerts to false
                    save workbook as active workbook filename (item 1 of argv) file format Excel XML file format
                on error msg number n
                    set display alerts to oldAlerts
                    error msg number n
                end try
                set display alerts to oldAlerts''', captured)
        for _ in range(40):
            if captured.is_file():
                try:
                    host["verify_disk"](app, captured, 23)
                    break
                except (AssertionError, OSError, BadZipFile):
                    pass
            time.sleep(0.2)
        host["verify_disk"](app, captured, 23)
        print(f"{app}: complete native file retained edited content and the fixture's other objects.", flush=True)
        owned()
        target("close f saving yes")
        if not was_running:
            assert host["quit_if_empty"](app, kind)
        transfer.unlink()
        as_template(captured, transfer, app)
        open_path(transfer)
        assert target("return path of f") == ""
        assert target(f"return {field}") in ("23", "23.0")
        if app == "Excel":
            assert target('return formula of range "B1" of worksheet 1 of f') == "=A1*2"
            assert target('return value of range "B1" of worksheet 1 of f') == "46.0"
        else:
            assert target("return content of text range of text frame of shape 1 of slide 2 of f") == "Keep this slide"
        assert target(f"return {identity}") == token
        transfer.unlink()
        target(f"set {field} to " + ("24" if app == "Excel" else '"24"'))
        office(app, f'''activate
            if path of active {kind} is not "" then error "Unexpected save target"
            tell application "System Events" to tell process "Microsoft {app}"
                if not frontmost then error "Fixture lost focus"
                key code 1 using command down
                repeat 40 times
                    if (count windows) > 0 then
                        set panel to front window
                        if exists sheet 1 of panel then set panel to sheet 1 of panel
                        if role of panel is "AXSheet" or subrole of panel is "AXDialog" then
                            set cancelButton to missing value
                            set sawSave to false
                            set panelItems to entire contents of panel
                            repeat with el in panelItems
                                if role of el is "AXButton" then
                                    if name of el is "Save" then set sawSave to true
                                    if name of el is "Cancel" then set cancelButton to contents of el
                                end if
                            end repeat
                            if sawSave and cancelButton is not missing value then
                                click cancelButton
                                return
                            end if
                        end if
                    end if
                    delay 0.15
                end repeat
                error "Native Save panel was not observed"
            end tell''')
        assert target("return path of f") == ""
        print(f"PASS {app}: editable pathless content and native first-save dialog.", flush=True)
    finally:
        if host["running"](app):
            if office(app, f"return count {kind}s") == "1":
                owned()
                target("close f saving no")
            if not was_running:
                host["quit_if_empty"](app, kind)


if __name__ == "__main__":
    import sys
    errors = []
    for app in sys.argv[1:] or ["Excel", "PowerPoint"]:
        try:
            with TemporaryDirectory(dir=temporary_root(), prefix="untitled-native-") as directory:
                test(app, Path(directory))
        except Exception as error:
            import traceback
            traceback.print_exc()
            print(f"FAIL {app}: {error!r}", flush=True)
            errors.append(app)
    raise SystemExit(bool(errors))
