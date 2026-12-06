# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Verify the installed menu when PowerPoint is closed and Word is open with no windows."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import mkdtemp
from uuid import UUID
from urllib.parse import unquote, urlsplit

from menu_prompt_witness import observe_menu_prompts

mixed = runpy.run_path(str(Path(__file__).with_name("native_mixed_session.py")))
h, inventory, bundle = (mixed[k] for k in ("h", "inventory", "bundle"))
running, office = h["running"], h["office"]


def ax_windows(app):
    return int(h["script"]('on run argv\ntell application "System Events" to return count windows of '
                           'process (item 1 of argv)\nend run', f"Microsoft {app}"))


def menu(label):
    subprocess.run(["osascript", "-l", "JavaScript", Path(__file__).with_name("menu_action.js"), label],
                   check=True, timeout=30)


def verify_mail(subjects):
    subprocess.run(["swift", Path(__file__).with_name("verify_outlook_compose.swift"), *subjects],
                   check=True, timeout=15)
    return ax_windows("Outlook")


def preserve_workbooks(rows, synced_workbook, folder):
    for i, (name, path, saved) in enumerate(rows):
        if not path or not saved:
            raise RuntimeError("Excel has unrelated unsaved work")
        original = Path(path)
        if not original.is_absolute():
            if not synced_workbook or urlsplit(path).scheme != "https":
                raise RuntimeError("Supply the synced local copy of the open workbook")
            original = synced_workbook.resolve(strict=True)
            if unquote(urlsplit(path).path).split("/")[-1] != original.name or original.name != name:
                raise RuntimeError("The synced workbook does not match the open workbook")
            pid = subprocess.check_output(["pgrep", "-x", "Microsoft Excel"], text=True).strip()
            opened = subprocess.check_output(["lsof", "-p", pid, "-Fn"], text=True).splitlines()
            if "n" + str(original) not in opened:
                raise RuntimeError("The Excel process does not hold the supplied workbook")
        backup = folder / f"baseline-{i}.xlsx"
        shutil.copyfile(original, backup)
        if backup.read_bytes() != original.read_bytes():
            raise RuntimeError("The backup differs from the open workbook")


def run(args):
    os.umask(0o077)
    temp = mixed["temporary_root"]()
    root = temp.parent / "Sessions"
    pointer = root / "current.json"
    previous = pointer.read_bytes() if pointer.exists() else None
    if previous is not None:
        prior = json.loads(previous)
        if (prior.get("version") != 1 or not prior.get("hosts") or prior.get("outstandingOutlook")
                or any(not host.get("resumedLaunch") for host in prior["hosts"].values())):
            raise RuntimeError("An existing session is pending")
    if list(root.glob("*-preparing.json")):
        raise RuntimeError("An interrupted session is pending")
    initial = {app for app in (*h["KINDS"], "Outlook") if running(app)}
    if not {"Word", "Excel"}.issubset(initial) or inventory("Word") or ax_windows("Word"):
        raise RuntimeError("The Word fixture requires the running host with zero documents and zero AX windows")
    if "PowerPoint" in initial and inventory("PowerPoint"):
        raise RuntimeError("PowerPoint has open presentations")
    mail = verify_mail(args.subject) if "Outlook" in initial else 0

    folder = Path(mkdtemp(dir=temp, prefix="changed-session-"))
    print(f"Changed-session fixture: {folder}", flush=True)
    rows = inventory("Excel")
    preserve_workbooks(rows, args.synced_workbook, folder)
    baseline = [path for _, path, _ in rows]
    if previous is not None:
        (folder / "previous-pointer.json").write_bytes(previous)
    file = folder / (folder.name + ".xlsx")
    h["make_fixture"]("Excel", file)
    subprocess.run(["open", "-g", "-b", bundle("Excel"), file], check=True)
    def fixture(command):
        return office("Excel", 'set f to workbook (item 1 of argv)\nif (full name of f as text) is not '
                     '(item 2 of argv) then error "Wrong workbook"\n' + command, file.name, file)
    mixed["wait_until"](lambda: any(path == str(file) for _, path, _ in inventory("Excel")), "Fixture did not open")
    fixture('set value of range "A1" of worksheet 1 of f to 23')
    if "PowerPoint" in initial and not h["quit_if_empty"]("PowerPoint", "presentation"):
        raise RuntimeError("PowerPoint gained an open presentation")
    try:
        expected = initial - {"PowerPoint"}
        host_ids = {bundle(a) for a in expected}

        def exact_hosts():
            return {app for app in (*h["KINDS"], "Outlook") if running(app)}

        def verify_excel(expected_value):
            current = inventory("Excel")
            mixed["verify_baseline"]("Excel", baseline, current)
            if [path for _, path, _ in current if path not in baseline] != [str(file)]:
                raise RuntimeError("Excel has a missing or duplicate fixture")
            result = fixture('return {value of range "A1" of worksheet 1 of f, value of range "B1" of worksheet 1 of f}')
            if [float(v) for v in result.split(", ")] != [expected_value, expected_value * 2]:
                raise RuntimeError("A fixture edit or computed value changed")

        verify_excel(23)
        if exact_hosts() != expected or ax_windows("Word"):
            raise RuntimeError("The configured host set or empty Word window state changed")
        if (pointer.read_bytes() if pointer.exists() else None) != previous:
            raise RuntimeError("The planned session changed before quit")
        with observe_menu_prompts(temp, hosts=tuple(bundle(a).split(".")[-1] for a in sorted(expected))):
            menu("Quit Office")
            mixed["wait_until"](lambda: not exact_hosts(), "Office did not exit after the menu action")
            saved = json.loads(pointer.read_bytes())
            if set(saved["hosts"]) != host_ids:
                raise RuntimeError("The ledger does not match the pre-quit host set")
            entry = saved["hosts"][bundle("Word")]
            word_inventory = json.loads((root / entry["generation"] / bundle("Word") / "editor.json").read_bytes())
            if entry["windows"] or word_inventory["items"]:
                raise RuntimeError("The empty Word host was captured with windows or documents")
            h["verify_disk"]("Excel", file, 23)
            menu("Resume Office")
            def restored():
                entries = json.loads(pointer.read_bytes())["hosts"]
                return set(entries) == host_ids and all(e.get("resumedLaunch") for e in entries.values())
            mixed["wait_until"](restored, "Resume did not publish every captured host receipt")
        if exact_hosts() != expected or inventory("Word") or ax_windows("Word"):
            raise RuntimeError("Word failed to return empty or a host returned unexpectedly")
        verify_excel(23)
        fixture('set value of range "A1" of worksheet 1 of f to 43')
        menu("Resume Office")
        # The status menu disables Resume until its asynchronous operation has completed.
        def menu_idle():
            with (root / "command.lock").open("rb") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
            result = subprocess.run(["osascript", "-l", "JavaScript", Path(__file__).with_name("menu_action.js")],
                                    text=True, capture_output=True, timeout=15)
            if result.returncode and "Invalid index" in result.stderr:
                return False  # The status menu can disappear while the app changes focus.
            result.check_returncode()
            rows = json.loads(result.stdout)
            if any(label == "Show Issue Details…" for label, _ in rows):
                raise RuntimeError("The installed menu reported a restore issue")
            return any(label == "Resume Office" and enabled for label, enabled in rows)
        mixed["wait_until"](menu_idle, "Retry did not finish")
        verify_excel(43)
        if exact_hosts() != expected or inventory("Word") or ax_windows("Word"):
            raise RuntimeError("Retry changed the captured host set or the empty Word window count")
        if "Outlook" in initial and verify_mail(args.subject) != mail:
            raise RuntimeError("Outlook's visible window count changed")
        print(f"{len(expected)} captured hosts; PowerPoint stayed closed, Word returned with zero windows. "
              "Excel retained the live edit on retry and recalculated 86. Zero missing or duplicate workbooks.", flush=True)
        fixture('if value of range "A1" of worksheet 1 of f is not 43 then error "Newer edit"\nclose f saving no')
        if sorted(path for _, path, _ in inventory("Excel")) != sorted(baseline):
            raise RuntimeError("Baseline workbook set changed at cleanup")
        with (root / "command.lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            final = json.loads(pointer.read_bytes())
            generations = {entry["generation"] for entry in final["hosts"].values()}
            if (set(final["hosts"]) != host_ids or len(generations) != 1 or generations != {
                    entry["generation"] for entry in saved["hosts"].values()} or final.get("outstandingOutlook")
                    or any(not e.get("resumedLaunch") for e in final["hosts"].values()) or list(root.glob("*-preparing.json"))):
                raise RuntimeError("The session changed. Its checkpoint is retained")
            gen = generations.pop()
            assert str(UUID(gen)).casefold() == gen.casefold()
            if previous is None:
                pointer.unlink()
            else:
                (folder / "previous-pointer.json").replace(pointer)
            shutil.rmtree(root / gen)
        shutil.rmtree(folder)
    finally:
        if "PowerPoint" in initial and not running("PowerPoint"):
            subprocess.run(["open", "-g", "-b", bundle("PowerPoint")], check=True)
            mixed["wait_until"](lambda: running("PowerPoint"), "Could not restore the initial PowerPoint process")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--synced-workbook", type=Path, help="Existing OneDrive workbook's synced local copy")
    parser.add_argument("--subject", action="append", default=[],
                        help="Exact subject of a disposable Outlook compose window; repeat for each open draft")
    run(parser.parse_args())
