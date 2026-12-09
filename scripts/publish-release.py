#!/usr/bin/env python3
"""Verify a signed Office Resume release and optionally publish it to Cloudflare."""

import argparse
import base64
from email.utils import parsedate_to_datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time
import xml.etree.ElementTree as ET
import zipfile


ROOT = Path(__file__).resolve().parent.parent
SITE = ROOT / "Website/site"
CONFIG = ROOT / "Website/wrangler.jsonc"
ORIGIN = "https://officeresume.com"
FEED = "/updates/appcast.xml"
DMG = "/downloads/Office-Resume.dmg"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
WRANGLER = ["npx", "--yes", "wrangler@4.171.1"]
FEED_SIGNATURE = re.compile(rb"<!-- sparkle-signatures:\s+edSignature: (\S+)\s+length: (\d+)\s+-->\s*$")


def run(*args, capture=False, env=None):
    return subprocess.run(args, cwd=ROOT, check=True, env=env, stdout=subprocess.PIPE if capture else None).stdout


def check_release_tests():
    # Live Office fixtures are opt-in. Release checks must leave the user's apps alone.
    headless_env = {key: value for key, value in os.environ.items() if not key.startswith("OFFICE_RESUME_")}
    run("swift", "test", "--disable-keychain", "--disable-netrc", env=headless_env)
    run("npm", "test", "--prefix", "Website")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def get(path, target):
    # Range serves the same bytes without creating a test download in production.
    run("curl", "--fail", "--silent", "--show-error", "--max-time", "60",
        "--header", "Range: bytes=0-", "--output", target, ORIGIN + path)


def verify_signature(work, key, signature, asset):
    key_path, sig_path = work / "key.der", work / "signature"
    # Ed25519 SubjectPublicKeyInfo prefix, followed by the pinned 32-byte public key.
    key_path.write_bytes(bytes.fromhex("302a300506032b6570032100") + key)
    sig_path.write_bytes(base64.b64decode(signature, validate=True))
    run("openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-rawin",
        "-inkey", key_path, "-sigfile", sig_path, "-in", asset, capture=True)


def verify_version_binding(version, expected):
    details = json.loads(run(*WRANGLER, "versions", "view", version, "--config", CONFIG, "--json", capture=True))
    binding = next(item for item in details["resources"]["bindings"] if item["name"] == "ENTITLEMENTS_DB")
    require(binding["type"] == "d1" and binding["id"] == expected["database_id"],
            "Worker version points to a different entitlement database")


def verify_binding():
    config = json.loads(CONFIG.read_text())
    require(config["name"] == "office-resume", "Unexpected production Worker")
    expected = next(item for item in config["d1_databases"] if item["binding"] == "ENTITLEMENTS_DB")
    current = json.loads(run(*WRANGLER, "deployments", "status", "--config", CONFIG, "--json", capture=True))
    for version in current["versions"]:
        verify_version_binding(version["version_id"], expected)
    offers = json.loads(run("curl", "--fail", "--silent", "--show-error", "--max-time", "20",
                            ORIGIN + "/api/billing/offers", capture=True))["offers"]
    require(set(offers) == {"monthly", "yearly", "lifetime"}, "Production D1-backed offers are unavailable")
    print(f"Verified live D1 binding and billing in {expected['database_name']}", flush=True)
    return expected


def verify_manifest(feed, work, key):
    data = feed.read_bytes()
    signed = FEED_SIGNATURE.search(data)
    require(signed and int(signed[2]) == signed.start(), "Malformed or unsigned appcast")
    body = work / "appcast.body"
    body.write_bytes(data[:signed.start()])
    verify_signature(work, key, signed[1], body)
    items = ET.fromstring(body.read_bytes()).findall("./channel/item")
    builds = [int(item.findtext(f"{SPARKLE}version")) for item in items]
    require(builds and builds == sorted(set(builds), reverse=True), "Missing or misordered appcast builds")
    return items


def verify_dmg(dmg, metadata, work):
    run("codesign", "--verify", "--strict", dmg)
    run("xcrun", "stapler", "validate", dmg)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
    mount = work / "disk"
    mount.mkdir()
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, dmg, capture=True)
    try:
        setup = mount / "Office Resume Setup.app"
        payload = setup / "Contents/Helpers/Office Resume.app"
        for bundle in (setup, payload):
            info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
            require(info["CFBundleVersion"] == metadata["CFBundleVersion"], f"Wrong build in {bundle.name}")
        run("codesign", "--verify", "--strict", payload)
        run("xcrun", "stapler", "validate", payload)
    finally:
        run("hdiutil", "detach", mount, capture=True)


def verify_assets(release, work):
    metadata = plistlib.loads((ROOT / "App/Info.plist").read_bytes())
    key = base64.b64decode(plistlib.loads((ROOT / "App/Updates.plist").read_bytes())["SUPublicEDKey"], validate=True)
    manifest = release / "updates/appcast.xml"
    dmg = release / "Office Resume.dmg"
    items = verify_manifest(manifest, work, key)
    published = work / "published.xml"
    get(FEED, published)
    previous = verify_manifest(published, work, key)
    new = items[0]
    build = metadata["CFBundleVersion"]
    require(new.findtext(f"{SPARKLE}version") == build, "Appcast does not advertise the source build")
    def item_keys(rows):
        return {int(item.findtext(f"{SPARKLE}version")): (
            item.findtext("pubDate"), item.find("enclosure").attrib) for item in rows}

    current_items = item_keys(items)
    require(all(current_items.get(number) == value for number, value in item_keys(previous).items()),
            "Candidate appcast removed or changed a published archive")
    require(parsedate_to_datetime(new.findtext("pubDate")).replace(tzinfo=None) == metadata["OfficeResumeReleaseDate"],
            "Appcast and source release dates differ")
    assets = {FEED: manifest, DMG: dmg}
    for index, item in enumerate(items):
        version = item.findtext(f"{SPARKLE}shortVersionString")
        number = item.findtext(f"{SPARKLE}version")
        require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Invalid appcast version")
        filename = f"OfficeResume-{version}-{number}.zip"
        path = "/updates/" + filename
        enclosure = item.find("enclosure").attrib
        require(enclosure["url"] == ORIGIN + path, "Updater ZIP must be hosted on officeresume.com")
        archive = release / "updates" / filename if index == 0 else SITE / path.lstrip("/")
        if index > 0 and not archive.exists():
            archive = work / filename
            get(path, archive)
        require(archive.stat().st_size == int(enclosure["length"]), f"Wrong length for {filename}")
        verify_signature(work, key, enclosure[f"{SPARKLE}edSignature"], archive)
        if index == 0:
            with zipfile.ZipFile(archive) as update:
                info = plistlib.loads(update.read("Office Resume.app/Contents/Info.plist"))
            require(all(info.get(field) == metadata[field] for field in (
                "CFBundleVersion", "CFBundleShortVersionString", "OfficeResumeReleaseDate")),
                "Updater ZIP does not contain the source build")
        assets[path] = archive
    verify_dmg(dmg, metadata, work)
    print(f"Verified the signed appcast, updater ZIPs, and notarized DMG for build {build}", flush=True)
    return assets


def verify_live(assets, work, attempts=1):
    live = work / "live"
    for attempt in range(attempts):
        try:
            for path, asset in assets.items():
                get(path, live)
                require(digest(live) == digest(asset), f"Public asset differs from the release: {path}")
            print("Verified the public appcast, DMG, and updater ZIPs byte for byte.", flush=True)
            return
        except (ValueError, subprocess.CalledProcessError):
            if attempt + 1 == attempts:
                raise
            time.sleep(3)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".build/distribution/release")
    parser.add_argument("--build", action="store_true", help="build, sign and notarize before publishing")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--deploy", action="store_true")
    modes.add_argument("--verify-live", action="store_true")
    modes.add_argument("--check-tests", action="store_true", help="run the headless release regression tests only")
    args = parser.parse_args()
    if args.build and (args.verify_live or args.check_tests or args.artifacts.resolve() != ROOT / ".build/distribution/release"):
        parser.error("--build uses the default output directory and cannot run a check-only mode")
    if args.check_tests or (args.deploy and not args.build):
        check_release_tests()
    if args.check_tests:
        return
    expected = verify_binding()
    if args.build:
        run(ROOT / "scripts/build-package.sh")
    with TemporaryDirectory(prefix="office-resume-publish.") as folder:
        work = Path(folder)
        assets = verify_assets(args.artifacts.resolve(), work)
        if args.deploy:
            for path, asset in assets.items():
                destination = SITE / path.lstrip("/")
                destination.parent.mkdir(parents=True, exist_ok=True)
                if destination != asset:
                    shutil.copyfile(asset, destination)
            output = run(*WRANGLER, "versions", "upload", "--config", CONFIG, "--keep-vars", "--strict", capture=True)
            print(output.decode(), flush=True)
            version = re.search(rb"Worker Version ID:\s+([0-9a-f-]{36})", output)
            require(version, "Wrangler did not identify an uploaded version; no deployment was made")
            version_id = version[1].decode()
            verify_version_binding(version_id, expected)
            run(*WRANGLER, "versions", "deploy", version_id + "@100", "--config", CONFIG, "--yes")
            verify_live(assets, work, attempts=5)
            verify_binding()
        elif args.verify_live:
            verify_live(assets, work)


if __name__ == "__main__":
    main()
