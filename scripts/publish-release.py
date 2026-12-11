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
MIGRATIONS = CONFIG.parent / "migrations"
ORIGIN = "https://officeresume.com"
FEED = "/updates/appcast.xml"
DMG = "/downloads/Office-Resume.dmg"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
LAST_UNIVERSAL_BUILD = 65
WRANGLER = ["npx", "--yes", "wrangler@4.171.1"]
FEED_SIGNATURE = re.compile(rb"<!-- sparkle-signatures:\s+edSignature: (\S+)\s+length: (\d+)\s+-->\s*$")
D1_TABLES = {"accounts", "sessions", "challenges", "checkouts", "subscriptions", "limits",
             "downloads", "installations", "incidents"}


def run(*args, capture=False, env=None):
    return subprocess.run(args, cwd=ROOT, check=True, env=env, stdout=subprocess.PIPE if capture else None).stdout


def check_release_tests():
    # Live Office fixtures are opt-in. Release checks must leave the user's apps alone.
    headless_env = {key: value for key, value in os.environ.items() if not key.startswith("OFFICE_RESUME_")}
    run("swift", "test", "--disable-keychain", "--disable-netrc", env=headless_env)
    run("npm", "ci", "--prefix", "Website", "--no-audit", "--no-fund")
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


def database_binding(environment):
    config = json.loads(CONFIG.read_text())
    require(config["name"] == "office-resume", "Unexpected production Worker")
    production, = config["d1_databases"]
    require(production["binding"] == "ENTITLEMENTS_DB", "Unexpected production D1 binding")
    if environment == "production":
        return production
    preview = config["previews"]
    test, = preview["d1_databases"]
    require(test["binding"] == "ENTITLEMENTS_DB"
            and test["database_id"] != production["database_id"]
            and preview["vars"].get("STRIPE_TEST_MODE_ONLY") == "true",
            "Stripe test Previews must use a separate D1 database and test mode")
    return test


def verify_version_binding(version, expected, *, exact=True):
    details = json.loads(run(*WRANGLER, "versions", "view", version, "--config", CONFIG, "--json", capture=True))
    actual = {item["name"]: item["id"] for item in details["resources"]["bindings"] if item["type"] == "d1"}
    if not exact:
        actual = {name: database_id for name, database_id in actual.items() if name in expected}
    require(actual == {name: item["database_id"] for name, item in expected.items()},
            "Worker version has unexpected D1 bindings")


def verify_binding(*, exact=True):
    expected = {"ENTITLEMENTS_DB": database_binding("production")}
    current = json.loads(run(*WRANGLER, "deployments", "status", "--config", CONFIG, "--json", capture=True))
    for version in current["versions"]:
        verify_version_binding(version["version_id"], expected, exact=exact)
    offers = json.loads(run("curl", "--fail", "--silent", "--show-error", "--max-time", "20",
                            ORIGIN + "/api/billing/offers", capture=True))["offers"]
    require(set(offers) == {"monthly", "yearly", "lifetime"}, "Production D1-backed offers are unavailable")
    print("Verified live D1 bindings and billing.", flush=True)
    return expected


def check_database(binding, *, config=CONFIG, allow_pending=False):
    name = binding["database_name"]
    migrations = sorted(path.name for path in MIGRATIONS.glob("*.sql"))
    checks = json.loads(run(*WRANGLER, "d1", "execute", name, "--config", config, "--remote", "--json",
                            "--command", "SELECT name FROM d1_migrations ORDER BY id;"
                            " SELECT name FROM sqlite_schema WHERE type = 'table'"
                            " AND substr(name, 1, 7) != 'sqlite_' AND substr(name, 1, 4) != '_cf_'"
                            " AND name != 'd1_migrations'; PRAGMA foreign_key_check;", capture=True))
    require(len(checks) == 3 and all(check["success"] for check in checks), f"D1 schema checks failed for {name}")
    applied = [row["name"] for row in checks[0]["results"]]
    require(applied == (migrations[:len(applied)] if allow_pending else migrations) and applied,
            f"Unexpected D1 migration history for {name}: {applied}")
    expected_tables = D1_TABLES
    if "0004_billing_and_audit.sql" in applied:
        expected_tables = expected_tables | {"stripe_events", "admin_audit_log"}
    if "0006_backoffice.sql" in applied:
        expected_tables = expected_tables | {"events", "outbox_state", "tokens", "consumers", "idempotency", "guard"}
    if "0007_admin_command_requests.sql" in applied:
        expected_tables = expected_tables | {"admin_command_requests"}
    require({row["name"] for row in checks[1]["results"]} == expected_tables, f"Unexpected D1 tables for {name}")
    require(not checks[2]["results"], f"D1 foreign-key violations in {name}")
    print(f"Verified D1 schema and foreign keys for {name} at {applied[-1]}.", flush=True)
    return migrations[len(applied):]


def migrate_database(environment):
    binding = database_binding(environment)
    if environment == "production":
        verify_binding(exact=False)
        apply_migrations(binding, CONFIG)
        return

    # Wrangler's D1 commands require a top-level binding, even for a Preview database.
    with TemporaryDirectory(prefix="office-resume-stripe-d1.") as directory:
        config = Path(directory) / "wrangler.json"
        config.write_text(json.dumps({"d1_databases": [{**binding, "migrations_dir": str(MIGRATIONS)}]}))
        apply_migrations(binding, config)


def apply_migrations(binding, config):
    if not check_database(binding, config=config, allow_pending=True):
        return
    name = binding["database_name"]
    restore_point = json.loads(run(*WRANGLER, "d1", "time-travel", "info", name,
                                   "--config", config, "--json", capture=True))
    bookmark = restore_point.get("bookmark")
    require(isinstance(bookmark, str) and bookmark, f"Unable to record a pre-migration bookmark for {name}")
    print(f"D1 bookmark before migrating {name} ({binding['database_id']}): {bookmark}", flush=True)
    run(*WRANGLER, "d1", "migrations", "apply", name, "--config", config, "--remote")
    check_database(binding, config=config)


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


def verify_apple_silicon(executable):
    architectures = run("lipo", "-archs", executable, capture=True).split()
    require(architectures == [b"arm64"], f"{executable.name} must contain only Apple silicon code")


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
            if int(metadata["CFBundleVersion"]) > LAST_UNIVERSAL_BUILD:
                verify_apple_silicon(bundle / "Contents/MacOS" / info["CFBundleExecutable"])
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
    apple_silicon_only = int(build) > LAST_UNIVERSAL_BUILD
    if apple_silicon_only:
        require(new.findtext(f"{SPARKLE}hardwareRequirements") == "arm64",
                "The newest Sparkle update must require Apple silicon")

    def item_keys(rows):
        return {int(item.findtext(f"{SPARKLE}version")): (
            item.findtext("pubDate"), item.findtext(f"{SPARKLE}hardwareRequirements"),
            item.find("enclosure").attrib) for item in rows}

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
                if apple_silicon_only:
                    executable = work / "OfficeResume"
                    with update.open("Office Resume.app/Contents/MacOS/" + info["CFBundleExecutable"]) as source:
                        with executable.open("wb") as target:
                            shutil.copyfileobj(source, target)
                    verify_apple_silicon(executable)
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


def get_live_release(work):
    release = work / "release"
    updates = release / "updates"
    updates.mkdir(parents=True)
    manifest = updates / "appcast.xml"
    get(FEED, manifest)
    key = base64.b64decode(plistlib.loads((ROOT / "App/Updates.plist").read_bytes())["SUPublicEDKey"], validate=True)
    latest = verify_manifest(manifest, work, key)[0]
    version = latest.findtext(f"{SPARKLE}shortVersionString")
    number = latest.findtext(f"{SPARKLE}version")
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Invalid published version")
    require(re.fullmatch(r"[0-9]+", number), "Invalid published build")
    name = f"OfficeResume-{version}-{number}.zip"
    get("/updates/" + name, updates / name)
    get(DMG, release / "Office Resume.dmg")
    return release


def stage_assets(assets):
    for path, asset in assets.items():
        destination = SITE / path.lstrip("/")
        destination.parent.mkdir(parents=True, exist_ok=True)
        if destination != asset:
            shutil.copyfile(asset, destination)
    run("npm", "run", "build", "--prefix", "Website")


def require_main(expected):
    if expected:
        tip = run("git", "ls-remote", "--exit-code", "origin", "refs/heads/main", capture=True).decode().split()[0]
        require(tip == expected, "main moved after deployment verification")



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".build/distribution/release")
    parser.add_argument("--reuse-live", action="store_true", help="reuse and verify the signed assets already in production")
    parser.add_argument("--expected-main", help="refuse deployment unless this commit is still on main")
    parser.add_argument("--build", action="store_true", help="build, sign and notarize before publishing")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--deploy", action="store_true")
    modes.add_argument("--verify-live", action="store_true")
    modes.add_argument("--check-tests", action="store_true", help="run the headless release regression tests only")
    modes.add_argument("--check-d1", action="store_true", help="verify the production D1 schema and foreign keys")
    modes.add_argument("--migrate-d1", choices=("stripe-test", "production"), help="bookmark and apply pending D1 migrations")
    args = parser.parse_args()
    if args.reuse_live and (not args.deploy or args.build):
        parser.error("--reuse-live requires a deployment without --build")
    if args.expected_main and not args.deploy:
        parser.error("--expected-main requires --deploy")
    if args.build and (args.verify_live or args.check_tests or args.check_d1 or args.migrate_d1
                       or args.artifacts.resolve() != ROOT / ".build/distribution/release"):
        parser.error("--build uses the default output directory and cannot run a check-only mode")
    if args.reuse_live:
        run("npm", "test", "--prefix", "Website")
    elif args.check_tests or (args.deploy and not args.build):
        check_release_tests()
    if args.check_tests:
        return
    if args.check_d1:
        check_database(database_binding("production"))
        return
    if args.migrate_d1:
        migrate_database(args.migrate_d1)
        return
    # The serving version can have additional bindings that the new version removes.
    expected = verify_binding(exact=not args.deploy)
    if args.deploy:
        check_database(expected["ENTITLEMENTS_DB"])
    if args.build:
        run(ROOT / "scripts/build-package.sh")
    with TemporaryDirectory(prefix="office-resume-publish.") as folder:
        work = Path(folder)
        release = get_live_release(work) if args.reuse_live else args.artifacts.resolve()
        assets = verify_assets(release, work)
        if args.deploy:
            run("npm", "ci", "--prefix", "Website/backoffice", "--no-audit", "--no-fund")
            stage_assets(assets)
            require_main(args.expected_main)
            output = run(*WRANGLER, "versions", "upload", "--config", CONFIG, "--keep-vars", "--strict", capture=True)
            print(output.decode(), flush=True)
            version = re.search(rb"Worker Version ID:\s+([0-9a-f-]{36})", output)
            require(version, "Wrangler did not identify an uploaded version; no deployment was made")
            version_id = version[1].decode()
            verify_version_binding(version_id, expected)
            require_main(args.expected_main)
            run(*WRANGLER, "versions", "deploy", version_id + "@100", "--config", CONFIG, "--yes")
            verify_live(assets, work, attempts=5)
            verify_binding()
            check_database(expected["ENTITLEMENTS_DB"])
        elif args.verify_live:
            verify_live(assets, work)


if __name__ == "__main__":
    main()
