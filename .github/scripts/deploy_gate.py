"""Classify changes from the last Office Resume Worker deployment."""

from fnmatch import fnmatchcase
from pathlib import Path
import subprocess
import sys

RULES = Path(__file__).resolve().parents[1]


def patterns(name):
    return [line for line in (RULES / name).read_text().splitlines() if line and not line.startswith("#")]


def classify(paths):
    safe = patterns("office-auto-deploy-paths.txt")
    manual = patterns("office-manual-deploy-paths.txt")
    mode = "none"
    for path in paths:
        if any(fnmatchcase(path, pattern) for pattern in manual):
            return "manual"
        if path.endswith(".md") or path.startswith(("Website/test/", "Website/test-support/")):
            continue
        if any(fnmatchcase(path, pattern) for pattern in safe):
            mode = "auto"
        elif path.startswith("Website/"):
            # New runtime files wait for review until classified explicitly.
            return "manual"
    return mode


def main(base, head):
    if not base:
        return "manual"
    changed = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", base, head], text=True)
    return classify(filter(None, changed.split("\0")))


if __name__ == "__main__":
    print(main(*sys.argv[1:]))
