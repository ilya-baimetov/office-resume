# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Exercise both menu actions with three dirty editors and one disposable Outlook draft."""
import argparse
from contextlib import nullcontext
import fcntl
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import time
from uuid import uuid4

repo = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(repo / "scripts"))
from profile_scratch import temporary_root
from menu_prompt_witness import observe_menu_prompts

fixtures = runpy.run_path(str(repo / "Tests/native_editor_session.py"))
h = fixtures["h"]
APPS = h["KINDS"]


def wait_until(condition, message, timeout=120):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if condition():
            return
        time.sleep(0.4)
    raise RuntimeError(message)


def bundle(app):
    return "com.microsoft." + ("Powerpoint" if app == "PowerPoint" else app)


def editor_probe_script(app):
    # Only inventory and guarded named-file actions are used by these fixtures.
    # Supply valid dictionary terms even for handlers they never invoke.
    window = "document window" if app == "PowerPoint" else "window"
    replacements = {"APP": bundle(app), "OBJECT": APPS[app][0], "WINDOW_KIND": window,
                    "COLLECTION": window + "s"}
    for unused in ("ADD_WINDOW", "MARKED", "OPEN_WORKBOOK", "CAPTURE", "FRAGMENT"):
        replacements[unused] = 'error "Unsupported fixture action"'
    script = (repo / "Sources/OfficeResume/Resources/editor.applescript").read_text()
    for key, value in replacements.items():
        script = script.replace("__" + key + "__", value)
    return script


def inventory(app):
    script = editor_probe_script(app)
    result = subprocess.run(["osascript", "-", "list"], input=script, text=True,
                            check=True, capture_output=True, timeout=45)
    return json.loads(result.stdout)


def verify_baseline(app, baseline, rows):
    # A reopened cloud document may report a different generated window title.
    # The host's full original path identifies each pre-existing workbook/document.
    actual = [path for _, path, _ in rows if path in baseline]
    if sorted(actual) != sorted(baseline):
        raise RuntimeError(f"{app} did not preserve its pre-existing named documents")


def verify_reply_window(subjects):
    subprocess.run(["swift", repo / "Tests/verify_outlook_compose.swift", *subjects], check=True, timeout=30)


def run(args):
    os.umask(0o077)
    folder = temporary_root() / ("mixed-acceptance-" + uuid4().hex)
    if args.verify_existing:
        folder = args.verify_existing.resolve(strict=True)
        if folder.parent != temporary_root() or not folder.name.startswith("mixed-acceptance-"):
            raise RuntimeError("Expected a private mixed-session fixture")
    else:
        folder.mkdir()
    root = folder / "Sessions" if args.driver else folder.parents[1] / "Sessions"
    token = folder.name
    office = h["office"]
    def open_file(app, path):
        subprocess.run(["open", "-g", "-b", bundle(app), path], check=True)
    def action(quitting):
        if args.driver:
            cmd = ([args.driver, "test-quit", root, *map(bundle, [*APPS, "Outlook"])]
                   if quitting else [args.driver, "test-resume", root])
        else:
            cmd = ["osascript", "-l", "JavaScript", repo / "Tests/menu_action.js",
                   "Quit Office" if quitting else "Resume Office"]
        subprocess.run(cmd, check=True, timeout=240)
    if args.verify_existing:
        verify_and_clean(folder, root, args, set(json.loads((folder / "initial-editors.json").read_bytes())))
        return
    pointer = root / "current.json"
    previous = pointer.read_bytes() if pointer.exists() else None
    if previous is not None:
        original = json.loads(previous)
        if (original.get("version") != 1 or not original.get("hosts")
                or original.get("outstandingOutlook") or any(
                    h.get("resumedLaunch") is None for h in original["hosts"].values())):
            raise RuntimeError("Existing planned session at the selected test location")
        (folder / "previous-pointer.json").write_bytes(previous)
    if list(root.glob("*-preparing.json")):
        raise RuntimeError("Interrupted capture at the selected test location")
    # Neither this test nor its cleanup should touch unrelated editor documents.
    initially_open = {app for app in APPS if h["running"](app)}
    (folder / "initial-editors.json").write_text(json.dumps(sorted(initially_open)))
    baseline = {}
    for app in APPS:
        rows = inventory(app) if app in initially_open else []
        if any(not path or not saved for _, path, saved in rows):
            raise RuntimeError(f"{app} contains unrelated unsaved work")
        baseline[app] = [path for _, path, _ in rows]
    (folder / "baseline.json").write_text(json.dumps(baseline))
    if not h["running"]("Outlook"):
        raise RuntimeError("Open the disposable Outlook reply fixture before running")
    verify_reply_window(args.subject)
    expected = {}
    for app, (kind, ext) in APPS.items():
        file = folder / (token + ext)
        h["make_fixture"](app, file)
        open_file(app, file)
        wait_until(lambda: office(app, f"return exists {kind} (item 1 of argv)", file.name) == "true",
                   f"{app} did not open its named fixture")
        field = h["FIELDS"][app].replace("fixture", "f")
        value = "23" if app == "Excel" else '"23"'
        edit = f"set {field} to {value}"
        if app == "Word":
            edit += "\nset bold of font object of text object of f to true"
            untitled = office(app, "set f to create new document attached template (item 1 of argv)\nreturn name of f", file)
        else:
            template = file.with_suffix(".xltx" if app == "Excel" else ".potx")
            fixtures["as_template"](file, template, app)
            open_file(app, template)
            wait_until(lambda: office(app, f"return count {kind}s") == str(len(baseline[app]) + 2),
                       f"{app} pathless fixture did not open")
            untitled = office(app, f"return name of active {kind}")
        office(app, f'set f to {kind} (item 1 of argv)\nif path of f is not "" then error "Expected pathless fixture"\n' + edit, untitled)
        office(app, f"set f to {kind} (item 1 of argv)\n" + edit, file.name)
        expected[app] = {file.name, untitled}
    for app, (kind, _) in APPS.items():
        rows = inventory(app)
        verify_baseline(app, baseline[app], rows)
        names = [name for name, path, _ in rows if path not in baseline[app]]
        if set(names) != expected[app] or len(names) != len(expected[app]):
            raise RuntimeError(f"{app} has additional windows. Test fixtures retained at {folder}")
    print("Four-app fixture ready", folder, flush=True)
    if (pointer.read_bytes() if pointer.exists() else None) != previous:
        raise RuntimeError("Planned session changed during fixture preparation")
    perform_round_trip(args, root, folder, action)
    if args.pause_after_quit:
        return
    verify_and_clean(folder, root, args, initially_open)


def perform_round_trip(args, root, folder, action):
    token = folder.name
    pointer = root / "current.json"
    names = list(APPS) if args.outlook_stays_open else [*APPS, "Outlook"]
    observed = tuple(bundle(app).split(".")[-1] for app in names)
    original_outlook = subprocess.check_output(["pgrep", "-x", "Microsoft Outlook"]) if args.outlook_stays_open else None
    with (nullcontext() if args.driver else observe_menu_prompts(
            temporary_root(), hosts=observed, expected_processes=1 if args.pause_after_quit else 2)):
        started = time.monotonic()
        action(True)
        wait_until(lambda: all(not h["running"](app) for app in names), "Some Office hosts remained open")
        print(f"Quit to host exit: {time.monotonic() - started:.2f} s", flush=True)
        ledger = json.loads((root / "current.json").read_bytes())
        assert set(ledger["hosts"]) == set(map(bundle, names))
        (folder / "captured-generations.json").write_text(json.dumps(
            {app: host["generation"] for app, host in ledger["hosts"].items()}))
        for app, (_, ext) in APPS.items():
            h["verify_disk"](app, folder / (token + ext), 23)
        if args.outlook_stays_open:
            assert original_outlook == subprocess.check_output(["pgrep", "-x", "Microsoft Outlook"])
            verify_reply_window(args.subject)
        print(f"{len(names)} hosts exited and all three originals contain their final edits.", flush=True)
        if args.pause_after_quit:
            print("Session is pending. Arm the restart witness before rebooting.", flush=True)
            return
        started = time.monotonic()
        action(False)
        def settled():
            entries = json.loads(pointer.read_bytes())["hosts"]
            pending = [app for app, host in entries.items() if not host.get("resumedLaunch")]
            if not pending:
                return True
            if len(pending) < len(entries):
                # The coordinator keeps this lock through its last receipt or error.
                with (root / "command.lock").open("rb") as lock:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    except BlockingIOError:
                        return False
                    pending = [app for app, host in json.loads(pointer.read_bytes())["hosts"].items()
                               if not host.get("resumedLaunch")]
                    if pending:
                        raise RuntimeError(f"Resume finished with pending hosts: {', '.join(pending)}")
                    return True
            return False
        wait_until(settled, "Resume did not publish its host receipts")
        print(f"Resume to all receipts: {time.monotonic() - started:.2f} s", flush=True)


def verify_editor_contents(folder, baseline):
    office = h["office"]
    token = folder.name
    for app, (kind, ext) in APPS.items():
        rows = inventory(app)
        verify_baseline(app, baseline[app], rows)
        extra = [path for _, path, _ in rows if path not in baseline[app]]
        if sorted(extra) != ["", str(folder / (token + ext))]:
            raise RuntimeError(f"{app} has missing or unexpected documents after resume")
        field = h["FIELDS"][app].replace("fixture", "f")
        file = folder / (token + ext)
        named = office(app, f'set f to {kind} (item 1 of argv)\nreturn {field}', file.name)
        assert named in ("23", "23.0"), app
        h["verify_disk"](app, file, 23)
        value = office(app, f'repeat with i from 1 to count {kind}s\nset f to {kind} i\nif path of f is "" then return {field}\nend repeat')
        assert value in ("23", "23.0"), app


def verify_and_clean(folder, root, args, initially_open):
    names = list(APPS) if args.outlook_stays_open else [*APPS, "Outlook"]
    office = h["office"]
    token = folder.name
    baseline_file = folder / "baseline.json"
    baseline = json.loads(baseline_file.read_bytes()) if baseline_file.exists() else {app: [] for app in APPS}
    wait_until(lambda: all(host.get("resumedLaunch") for host in json.loads((root / "current.json").read_bytes())["hosts"].values()),
               "One or more hosts could not complete Resume")
    pointer = (root / "current.json").read_bytes()
    captured = json.loads(pointer)
    generation_file = folder / "captured-generations.json"
    if generation_file.exists() and json.loads(generation_file.read_bytes()) != {
            app: host["generation"] for app, host in captured["hosts"].items()}:
        raise RuntimeError("The saved generation differs from the native fixture")
    generations = {entry["generation"] for entry in captured["hosts"].values()}
    if (len(generations) != 1 and not generation_file.exists()) or set(captured["hosts"]) != set(map(bundle, names)):
        raise RuntimeError("The session changed. Fixtures were retained.")
    verify_reply_window(args.subject)
    verify_editor_contents(folder, baseline)
    print("Named documents and editable pathless content reopened; the expected Outlook compose inventory matched.", flush=True)
    if args.keep_restored:
        print(f"Verified session retained for repeat Resume: {folder}", flush=True)
        return
    for app, (kind, ext) in APPS.items():
        file = folder / (token + ext)
        field = h["FIELDS"][app].replace("fixture", "f")
        office(app, f'set f to {kind} (item 1 of argv)\nif not saved of f then error "Edited fixture"\nclose f saving yes', file.name)
        rows = inventory(app)
        verify_baseline(app, baseline[app], rows)
        pathless = [name for name, path, _ in rows if not path]
        if len(rows) != len(baseline[app]) + 1 or len(pathless) != 1:
            raise RuntimeError(f"{app} fixture changed before cleanup")
        check = f'set f to {kind} (item 1 of argv)\nif (path of f) is not "" then error "Expected pathless fixture"\n'
        if office(app, check + f"return {field}", pathless[0]) not in ("23", "23.0"):
            raise RuntimeError(f"{app} untitled fixture has a newer edit")
        office(app, check + 'close f saving no', pathless[0])
        if app not in initially_open:
            assert h["quit_if_empty"](app, kind)
    if (root / "current.json").read_bytes() != pointer:
        raise RuntimeError("The saved session changed. Its checkpoint was retained.")
    if not args.driver:
        from uuid import UUID
        for generation in generations:
            assert str(UUID(generation)).casefold() == generation.casefold()
        with (root / "command.lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if (root / "current.json").read_bytes() != pointer:
                raise RuntimeError("The saved session changed. Its checkpoint was retained.")
            previous = folder / "previous-pointer.json"
            retained = set()
            if previous.exists():
                retained = {host["generation"] for host in json.loads(previous.read_bytes())["hosts"].values()}
                previous.replace(root / "current.json")
            else:
                (root / "current.json").unlink()
            for app, host in captured["hosts"].items():
                if host["generation"] not in retained:
                    shutil.rmtree(root / host["generation"] / app)
            for generation in generations - retained:
                directory = root / generation
                if not any(directory.iterdir()):
                    directory.rmdir()
    shutil.rmtree(folder)
    print("Disposable editor fixtures closed and their test checkpoint removed.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--subject", required=True, action="append",
                        help="Exact disposable Outlook compose subject; repeat for each open draft")
    parser.add_argument("--verify-existing", type=Path, help="Recheck a completed disposable restore and clean its fixtures")
    parser.add_argument("--keep-restored", action="store_true",
                        help="Keep the verified editor fixtures and published session for an additional live edit and Resume")
    parser.add_argument("--driver", type=Path, help="Exercise the same coordinator with a private test ledger")
    parser.add_argument("--outlook-stays-open", action="store_true",
                        help="Test editor recovery beside an unverified Outlook draft that must stay open")
    parser.add_argument("--pause-after-quit", action="store_true",
                        help="Leave the validated mixed fixture pending for a physical restart")
    args = parser.parse_args()
    if args.pause_after_quit and (args.driver or args.verify_existing or args.outlook_stays_open):
        parser.error("--pause-after-quit requires the installed app and a new fixture")
    run(args)
