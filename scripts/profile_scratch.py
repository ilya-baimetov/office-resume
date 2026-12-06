"""Storage for disposable Office Resume fixtures in the current user's profile."""

from pathlib import Path


def temporary_root():
    profile = Path.home() / ".OfficeResume"
    profile.mkdir(mode=0o700, exist_ok=True)
    root = profile / "Temp"
    root.mkdir(mode=0o700, exist_ok=True)
    return root
