"""Generate the per-user macOS LaunchAgent definition after a release build."""
import os
import plistlib
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("Usage: python3 scripts/monitor-plist.py PATH-TO-RELEASE-EXECUTABLE")
binary = Path(sys.argv[1]).resolve(strict=True)
if not binary.is_file() or not os.access(binary, os.X_OK):
    raise SystemExit("Expected the built office-resume executable")
state = Path.home() / "Library/Application Support/Office Resume/Monitor"
sys.stdout.buffer.write(plistlib.dumps({
    "Label": "local.office-resume.monitor",
    "ProgramArguments": [str(binary), "watch", str(state)],
    "RunAtLoad": True,
    "KeepAlive": {"SuccessfulExit": False},
    "LimitLoadToSessionType": "Aqua",
    "ThrottleInterval": 60,
    "ProcessType": "Background",
}))
