# /// script
# requires-python = ">=3.11"
# dependencies = ["python-docx==1.2.0", "openpyxl==3.1.5", "python-pptx==1.0.2"]
# ///
"""Exercise a rejected in-place save without closing unrelated editor windows."""
from hashlib import sha256
from pathlib import Path
import runpy
import subprocess
from tempfile import mkdtemp

mixed = runpy.run_path(str(Path(__file__).with_name("native_mixed_session.py")))
h, inventory = mixed["h"], mixed["inventory"]


def check(app):
    kind, ext = h["KINDS"][app]
    folder = Path(mkdtemp(dir=mixed["temporary_root"](), prefix="readonly-"))
    source = folder / (folder.name + ext)
    h["make_fixture"](app, source)
    initial = sha256(source.read_bytes()).digest()
    office = h["office"]
    subprocess.run(["open", "-g", "-b", mixed["bundle"](app), source], check=True)
    mixed["wait_until"](lambda: any(path == str(source) for _, path, _ in inventory(app)), "Fixture did not open")
    target = f'set f to {kind} (item 1 of argv)\n'
    # Match the full path again in every operation that changes the editor.
    target += ('set fileName to full name of f as text\n'
               'if fileName does not start with "/" then set fileName to POSIX path of (fileName as alias)\n'
               'if fileName is not (item 2 of argv) then error "Unexpected fixture path"\n')
    def act(body):
        return office(app, target + body, source.name, source)
    edited = False
    field = h["FIELDS"][app].replace("fixture", "f")
    try:
        edit = "23" if app == "Excel" else '"23"'
        act(f"set {field} to {edit}")
        edited = True
        if act("return saved of f") != "false":
            raise RuntimeError(f"{app} did not retain the edit")
        # A collaborator or sync client can change permissions after editing begins.
        source.chmod(0o400)
        src = (mixed["repo"] / "Sources/OfficeResume/Resources/editor.applescript").read_text()
        src = (src.replace("__APP__", mixed["bundle"](app)).replace("__OBJECT__", kind)
               .replace("__CAPTURE__", 'return ""').replace("__FRAGMENT__", 'return ""'))
        for command in ("save", "close"):
            result = subprocess.run(["osascript", "-", command, source.name, str(source)], input=src,
                                    text=True, capture_output=True, timeout=30)
            if result.returncode == 0 or "read-only and has unsaved edits" not in result.stderr:
                raise RuntimeError(f"{app} did not refuse {command} for the read-only original")
        assert sha256(source.read_bytes()).digest() == initial
        assert act(f"return {field}") in ("23", "23.0")
        print(f"PASS {app}: both commands refused the read-only original and preserved the open edit", flush=True)
    finally:
        # Close only our disposable document with the exact content we put there.
        expected = ("23", "23.0") if edited else ("1", "1.0")
        if act(f"return {field}") in expected:
            source.chmod(0o600)
            act("close f saving no")
            source.unlink()
            folder.rmdir()


if __name__ == "__main__":
    for host in h["KINDS"]:
        check(host)
