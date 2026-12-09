#!/usr/bin/env python3
"""Save a compressed Office Resume D1 export in a private local directory."""

import argparse
from datetime import datetime, timezone
import gzip
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
DATABASES = {
    "production": "office-resume-entitlements-v2",
    "staging": "office-resume-entitlements-staging",
}


def download(stream, output):
    url = stream.readline().strip()
    address = urlsplit(url)
    if address.scheme != "https" or not address.hostname or address.username or address.password:
        raise ValueError("Expected a Cloudflare HTTPS export URL")
    try:
        with urlopen(url, timeout=120) as remote, output.open("wb") as dump:
            shutil.copyfileobj(remote, dump)
    except OSError:
        raise RuntimeError("Cloudflare export download failed") from None


def save(environment, directory, from_url):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not directory.is_dir() or directory.stat().st_mode & 0o077:
        raise RuntimeError("Backup directory must allow access only to the current user")
    day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    target = directory / f"{DATABASES[environment]}-{day}.sql.gz"
    if target.exists():
        with gzip.open(target, "rb") as existing:
            while existing.read(1024 * 1024):
                pass
        return target
    with tempfile.TemporaryDirectory(prefix=".office-resume-d1-", dir=directory) as working:
        dump = Path(working) / "export.sql"
        if from_url:
            download(sys.stdin, dump)
        else:
            subprocess.run([
                str(ROOT / "Website/node_modules/.bin/wrangler"), "d1", "export", DATABASES[environment],
                "--config", str(ROOT / "Website/wrangler.jsonc"), "--remote", "--output", str(dump),
            ], cwd=ROOT, check=True, stdout=subprocess.DEVNULL)
        if not dump.stat().st_size:
            raise RuntimeError("D1 returned an empty export")
        packed = Path(working) / "export.sql.gz"
        with dump.open("rb") as source, gzip.open(packed, "wb") as compressed:
            shutil.copyfileobj(source, compressed)
        os.chmod(packed, 0o600)
        try:
            os.link(packed, target)
        except FileExistsError:
            pass  # Another run completed the same date while this one exported.
    return target


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("environment", choices=DATABASES)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--download-url-stdin", action="store_true",
                        help="read a presigned Cloudflare export URL from standard input")
    args = parser.parse_args()
    os.umask(0o077)
    print(save(args.environment, args.directory, args.download_url_stdin))


if __name__ == "__main__":
    main()
