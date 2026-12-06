"""Read-only physical restart witness. See the login story plan for the native fixture steps."""
import argparse
import getpass
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from uuid import UUID, uuid4

PROFILE = Path.home() / ".OfficeResume"
MENU = "local.office-resume.app"
INSTALLED = Path.home() / "Applications/Office Resume.app"
OFFICE = {f"com.microsoft.{name}" for name in ("Word", "Excel", "Powerpoint", "Outlook")}


def command(*args):
    timeout = 90 if args[:2] == ("/usr/bin/sfltool", "dumpbtm") else 30
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=timeout).stdout.strip()


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def login_state(report, uid, home):
    # macOS can render per-user URLs as /Users/<numeric uid>/... in this report.
    parts = re.split(r"(?m)^\s*Records for UID (-?\d+)\s*:", report)
    scopes = [data for owner, data in zip(parts[1::2], parts[2::2]) if owner == str(uid)]
    require(len(scopes) == 1, "Cannot identify the current user's login-item records")
    states = []
    for record in re.split(r"(?m)^\s*#\d+:\s*$", scopes[0]):
        fields = dict(re.findall(r"(?m)^\s*([\w ]+?):[ \t]*(.+)$", record))
        fields = {key.strip(): value.strip() for key, value in fields.items()}
        if fields.get("Bundle Identifier") != MENU:
            continue
        valid_paths = {str(home / "Applications/Office Resume.app"), f"/Users/{uid}/Applications/Office Resume.app"}
        require(fields.get("URL") in valid_paths, "The login record points to a different Office Resume bundle")
        flags = re.search(r"\[([^\]]*)\]", fields.get("Disposition", ""))
        require(flags, "Unrecognized login-item disposition")
        tokens = {s.strip() for s in flags[1].split(",")}
        if "enabled" not in tokens:
            states.append("off")
        else:
            states.append("on" if "allowed" in tokens else "needs-approval")
    require(len(states) <= 1, "Multiple Office Resume login records")
    return states[0] if states else "off"


def processes():
    # NSWorkspace inventory does not launch an Office host or send it Apple events.
    source = """
    ObjC.import('AppKit');
    const apps = $.NSWorkspace.sharedWorkspace.runningApplications;
    const result = {};
    for (let i = 0; i < apps.count; i++) {
        const p = apps.objectAtIndex(i);
        const id = ObjC.unwrap(p.bundleIdentifier);
        if (!IDS.includes(id)) continue;
        (result[id] ||= []).push({pid: p.processIdentifier, path: ObjC.unwrap(p.bundleURL.path),
                                  launch: p.launchDate.timeIntervalSinceReferenceDate});
    }
    JSON.stringify(result);
    """.replace("IDS", json.dumps(sorted(OFFICE | {MENU})))
    return json.loads(command("/usr/bin/osascript", "-l", "JavaScript", "-e", source))


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def session():
    root = PROFILE / "Sessions"
    pointer = root / "current.json"
    if not pointer.exists():
        return None
    data = pointer.read_bytes()
    manifest = json.loads(data)
    hosts = manifest["hosts"]
    require(manifest["version"] == 1 and hosts and set(hosts) <= OFFICE, "Unrecognized session")
    result = {}
    for app, host in hosts.items():
        generation = str(UUID(host["generation"])).upper()
        directory = root / generation / app
        inventory = directory / ("outlook.json" if app == "com.microsoft.Outlook" else "editor.json")
        result[app] = dict(generation=generation, windows=len(host["windows"]),
                           inventory=digest(inventory), resumed=host.get("resumedLaunch"))
    return dict(sha256=hashlib.sha256(data).hexdigest(), hosts=result,
                staged=bool(list(root.glob("*-preparing.json"))),
                outstandingOutlook=len(manifest.get("outstandingOutlook") or []))


def registered_login(use_menu):
    if not use_menu:
        return login_state(command("/usr/bin/sfltool", "dumpbtm"), os.getuid(), Path.home())
    installed_count(processes(), 1)
    rows = json.loads(command("/usr/bin/osascript", "-l", "JavaScript",
                              str(Path(__file__).with_name("menu_action.js"))))
    labels = [label for label, _ in rows if label and label.startswith("Open at Login · ")]
    require(len(labels) == 1 and labels[0] in ("Open at Login · On", "Open at Login · Off"),
            "The installed menu did not report a settled login preference")
    return "on" if labels[0].endswith("On") else "off"


def snapshot(use_menu=False):
    with (INSTALLED / "Contents/Info.plist").open("rb") as f:
        info = plistlib.load(f)
    require(info["CFBundleIdentifier"] == MENU, "Wrong installed bundle")
    command("/usr/bin/codesign", "--verify", "--strict", str(INSTALLED))
    versions = {}
    for name in ("Word", "Excel", "PowerPoint", "Outlook"):
        path = Path(f"/Applications/Microsoft {name}.app/Contents/Info.plist")
        if path.is_file():
            versions[name] = plistlib.loads(path.read_bytes())["CFBundleShortVersionString"]
    return dict(time=datetime.now(timezone.utc).isoformat(), uid=os.getuid(), user=getpass.getuser(),
                boot=str(UUID(command("/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"))),
                macOS=command("/usr/bin/sw_vers", "-productVersion"), officeVersions=versions,
                appVersion=info["CFBundleShortVersionString"], build=info["CFBundleVersion"],
                executable=digest(INSTALLED / "Contents/MacOS" / info["CFBundleExecutable"]),
                login=registered_login(use_menu), loginSource="installed menu" if use_menu else "sfltool",
                running=processes(), session=session())


def closed(snapshot):
    require(not OFFICE.intersection(snapshot["running"]), "One or more Office hosts are open")
    saved = snapshot["session"]
    require(saved and not saved["staged"] and not saved["outstandingOutlook"], "A published, settled session is required")
    require(set(saved["hosts"]) == OFFICE, "Physical restart acceptance requires all four Office hosts")
    require(all(h["resumed"] is None for h in saved["hosts"].values()), "The session is not fully pending")


def installed_count(running, count):
    apps = running.get(MENU, [])
    require(len(apps) == count and all(Path(p["path"]) == INSTALLED for p in apps),
            f"Expected {count} resident installed Office Resume process(es)")


def same_install(before, after):
    require(before["boot"] != after["boot"], "The boot session has not changed")
    for field in ("uid", "user", "appVersion", "build", "executable", "login", "officeVersions", "macOS"):
        require(before[field] == after[field], f"The {field} changed across the restart")


def same_login_processes(start, running):
    require(not OFFICE.intersection(running), "Office opened during login observation")
    require(start["running"].get(MENU, []) == running.get(MENU, []),
            "Resident Office Resume process changed during login observation")


def held(before, after):
    same_install(before, after)
    closed(after)
    require(before["session"] == after["session"], "Published session or host inventory changed before Resume")
    installed_count(after["running"], 1 if before["login"] == "on" else 0)


def restored(before, after):
    same_install(before, after)
    installed_count(after["running"], 1)
    saved = after["session"]
    require(saved and not saved["staged"] and not saved["outstandingOutlook"], "Session has unfinished work")
    expected = before["session"]["hosts"]
    require(set(saved["hosts"]) == set(expected) == OFFICE == OFFICE.intersection(after["running"]), "Restored host set differs")
    for app, host in saved["hosts"].items():
        live = after["running"][app]
        require(host["generation"] == expected[app]["generation"], "A different session was resumed")
        require(len(live) == 1 and host["resumed"] is not None and abs(host["resumed"] - live[0]["launch"]) < .01,
                f"Missing Resume receipt for the running {app} instance")


def record(folder, name, data):
    path = folder / (name + ".json")
    with path.open("x") as f:
        json.dump(data, f, sort_keys=True, indent=2)
    print(path, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest="phase", required=True)
    subs.add_parser("preflight", help="Read current state without creating a run")
    subs.add_parser("arm", help="Record the pending session after the real Quit Office action").add_argument(
        "--login", choices=("on", "off"), required=True)
    for phase in ("after-login", "after-resume"):
        sub = subs.add_parser(phase)
        sub.add_argument("run", type=Path)
        if phase == "after-resume":
            sub.add_argument("--login-via-menu", action="store_true",
                             help="Read registration from the installed status menu when sfltool is busy")
    args = parser.parse_args()
    os.umask(0o077)
    current = snapshot(use_menu=True) if getattr(args, "login_via_menu", False) else snapshot()
    if args.phase == "preflight":
        print(json.dumps(current, indent=2))
        return
    base = PROFILE / "Temp"
    if args.phase == "arm":
        closed(current)
        installed_count(current["running"], 1)
        require(current["login"] == args.login, "Login registration differs from the requested test")
        folder = base / ("restart-acceptance-" + uuid4().hex)
        folder.mkdir(parents=True)
        record(folder, "before", current)
        return
    folder = args.run.resolve(strict=True)
    require(folder.parent == base and folder.name.startswith("restart-acceptance-"), "Unexpected evidence location")
    before = json.loads((folder / "before.json").read_bytes())
    if args.phase == "after-login":
        require(before["boot"] != current["boot"], "The boot session has not changed")
        # A later quiet interval must not replace a failed or interrupted first observation.
        record(folder, "login-observation-start", current)
        held(before, current)
        end = time.monotonic() + 65
        samples = 0
        while time.monotonic() < end:
            running = processes()
            same_login_processes(current, running)
            samples += 1
            time.sleep(1)
        record(folder, "login-process-interval", dict(processSamples=samples, seconds=65))
        end_state = snapshot()
        same_login_processes(current, end_state["running"])
        held(before, end_state)
        record(folder, "after-login", dict(start=current, end=end_state, processSamples=samples))
    else:
        login = json.loads((folder / "after-login.json").read_bytes())
        require(login["end"]["boot"] == current["boot"], "Resume was not observed on the verified login")
        restored(before, current)
        if before["login"] == "on":
            require(current["running"][MENU] == login["end"]["running"][MENU],
                    "The installed app that witnessed login was replaced before Resume")
        record(folder, "after-resume", current)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
