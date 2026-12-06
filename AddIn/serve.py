"""Private loopback service for the document checkpoint task pane."""
import argparse
import hashlib
import hmac
import json
import os
import re
import secrets
import ssl
import tempfile
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from xml.etree import ElementTree

ASSETS = Path(__file__).resolve().parent
LIMIT = 128 * 1024 * 1024
ORIGIN = "https://localhost:37841"
# Preserve the format declared by the package's main part.
FORMATS = {
    "/word/document.xml": {
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml": "docx",
        "application/vnd.ms-word.document.macroEnabled.main+xml": "docm",
    },
    "/xl/workbook.xml": {
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml": "xlsx",
        "application/vnd.ms-excel.sheet.macroEnabled.main+xml": "xlsm",
    },
    "/ppt/presentation.xml": {
        "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml": "pptx",
        "application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml": "pptm",
    },
}


def package_format(path):
    with zipfile.ZipFile(path) as package:
        if sum(item.file_size for item in package.infolist()) > 512 * 1024 * 1024:
            raise ValueError("expanded package exceeds the prototype limit")
        if package.testzip() is not None:
            raise ValueError("damaged Office package")
        header = package.getinfo("[Content_Types].xml")
        if header.file_size > 1024 * 1024:
            raise ValueError("oversized content type manifest")
        root = ElementTree.fromstring(package.read(header))
        for item in root:
            part = item.get("PartName")
            suffix = FORMATS.get(part, {}).get(item.get("ContentType"))
            if suffix and part.lstrip("/") in package.namelist():
                return suffix
    raise ValueError("unsupported Office package")


def checkpoint(stream, length, folder):
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=folder, delete=False) as temp:
        stage = Path(temp.name)
    try:
        remaining = length
        digest = hashlib.sha256()
        with stage.open("wb") as writer:
            while remaining:
                chunk = stream.read(min(remaining, 1024 * 1024))
                if not chunk:
                    raise ValueError("incomplete upload")
                writer.write(chunk)
                digest.update(chunk)
                remaining -= len(chunk)
            writer.flush()
            os.fsync(writer.fileno())
        suffix = package_format(stage)
        latest = folder / ("Latest." + suffix)
        if latest.exists():
            with latest.open("rb") as reader:
                if hashlib.file_digest(reader, "sha256").digest() == digest.digest():
                    return latest
            # Publish the previous copy before replacing the current good one.
            previous = folder / ("Previous." + suffix)
            link = stage.with_suffix(".link")
            try:
                os.link(latest, link)
                os.replace(link, previous)
            finally:
                link.unlink(missing_ok=True)
        os.replace(stage, latest)
        return latest
    finally:
        stage.unlink(missing_ok=True)


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(20)

    def log_message(self, *args):
        pass

    def reply(self, status, body, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        assets = {"/taskpane.html": "text/html; charset=utf-8", "/checkpoint.js": "text/javascript"}
        if self.path not in assets:
            return self.send_error(404)
        self.reply(200, (ASSETS / self.path[1:]).read_bytes(), assets[self.path])

    def do_POST(self):
        match = re.fullmatch(r"/checkpoint/([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})", self.path)
        if not match:
            return self.send_error(404)
        if self.headers.get("Origin") != ORIGIN or not hmac.compare_digest(
                self.headers.get("Authorization", ""), "Bearer " + self.server.token):
            return self.send_error(403)
        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 0 < length <= LIMIT:
                return self.send_error(413)
            path = checkpoint(self.rfile, length, self.server.vault / match[1])
        except (ValueError, KeyError, RuntimeError, EOFError, ElementTree.ParseError, zipfile.BadZipFile):
            return self.send_error(422, "Incomplete or unsupported Office package")
        except OSError:
            return self.send_error(500, "Local checkpoint failed")
        self.reply(200, json.dumps({"file": str(path)}).encode(), "application/json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cert", required=True, type=Path)
    parser.add_argument("--key", required=True, type=Path)
    parser.add_argument("--storage", type=Path, default=Path.home() / ".OfficeResume")
    args = parser.parse_args()
    profile = Path.home() / ".OfficeResume"
    args.storage = args.storage.expanduser().resolve()
    if not args.storage.is_relative_to(profile):
        parser.error("storage must be inside ~/.OfficeResume")
    os.umask(0o077)
    args.storage.mkdir(mode=0o700, parents=True, exist_ok=True)
    keyfile = args.storage / "pairing"
    try:
        with keyfile.open("x") as out:
            out.write(secrets.token_urlsafe(32))
    except FileExistsError:
        pass
    token = keyfile.read_text()
    if not re.fullmatch(r"[a-zA-Z0-9_-]{43}", token):
        raise SystemExit("Invalid local pairing file")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    with HTTPServer(("127.0.0.1", 37841), Handler) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        server.token = token
        server.vault = args.storage / "Documents"
        manifest = args.storage / "OfficeResume.xml"
        manifest.write_text((ASSETS / "manifest.xml").read_text().replace("PAIRING_TOKEN", token))
        print(f"Local add-in manifest: {manifest}", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
