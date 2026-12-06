"""Publish a complete native Word capture. Called by the Office Resume command and its Word bridge."""
import base64
import fcntl
import hashlib
import json
import math
import os
import posixpath
import re
import shutil
import stat
import sys
import tempfile
import unicodedata
import uuid
import zipfile
from pathlib import Path
from urllib.parse import unquote, urlsplit
from xml.dom import Node, minidom
from xml.etree import ElementTree as ET

PKG = "http://schemas.microsoft.com/office/2006/xmlPackage"
CT = "http://schemas.openxmlformats.org/package/2006/content-types"
RELS = "http://schemas.openxmlformats.org/package/2006/relationships"
WORD = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
STRICT_WORD = "http://purl.oclc.org/ooxml/wordprocessingml/main"
DOCUMENT_REL = {
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument",
    "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument",
}
MAIN_TYPE = "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"
LIMIT = 128 * 1024 * 1024
EXPANDED_LIMIT = 512 * 1024 * 1024


def sync_file(file):
    file.flush()
    os.fsync(file.fileno())
    if sys.platform == "darwin":
        fcntl.fcntl(file, fcntl.F_FULLFSYNC)


def sync_directory(directory):
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        temporary = Path(out.name)
        try:
            out.write(data)
            sync_file(out)
            os.replace(temporary, path)
            sync_directory(path.parent)
        finally:
            temporary.unlink(missing_ok=True)


def put_json(path, value):
    atomic_write(path, json.dumps(value, ensure_ascii=False).encode("utf-8"))


def get_json(path):
    return json.loads(path.read_bytes())


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as src:
        before = os.fstat(src.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("expected a regular file")
        while True:
            block = src.read(1024 * 1024)
            if not block:
                break
            sha.update(block)
        after = path.stat()
    if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns) != (
            after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns):
        raise ValueError("file changed during capture")
    return sha.hexdigest()


def elements(parent):
    return [node for node in parent.childNodes if node.nodeType == Node.ELEMENT_NODE]


def valid_part(name):
    if (not name.startswith("/") or "\\" in name or "?" in name or "#" in name
            or any(p in ("", ".", "..") for p in name[1:].split("/"))
            or any(ord(c) < 32 for c in name)
            or re.search(r"%(?:2e|2f|5c|00)", name, re.I)):
        raise ValueError("invalid OPC part name")


def xml_bytes(wrapper):
    # Some Office versions declare namespaces on the package or xmlData, including
    # prefixes referenced only by markup-compatibility attributes. Keep their bindings.
    roots = elements(wrapper)
    if len(roots) != 1:
        raise ValueError("expected one root in an XML part")
    root = roots[0]
    node = wrapper
    while node.nodeType == Node.ELEMENT_NODE:
        for key in node.attributes.keys():
            if (key == "xmlns" or key.startswith("xmlns:")) and not root.hasAttribute(key):
                root.setAttribute(key, node.getAttribute(key))
        node = node.parentNode
    return b"".join(child.toxml(encoding="utf-8") for child in wrapper.childNodes)


def flat_to_docx(xml, path):
    if "<!DOCTYPE" in xml or "<!ENTITY" in xml:
        raise ValueError("unexpected DTD in Word export")
    with minidom.parseString(xml) as dom, zipfile.ZipFile(path, "x", zipfile.ZIP_DEFLATED) as archive:
        root = dom.documentElement
        if (root.namespaceURI, root.localName) != (PKG, "package"):
            raise ValueError("expected a Word Flat OPC package")
        content_types = ET.Element("Types", xmlns=CT)
        names = set()
        for part in elements(root):
            if (part.namespaceURI, part.localName) != (PKG, "part"):
                raise ValueError("unexpected OPC record")
            name = part.getAttributeNS(PKG, "name")
            mime = part.getAttributeNS(PKG, "contentType")
            valid_part(name)
            if (name.casefold() in names or name.casefold() == "/[content_types].xml"
                    or not mime or "vba" in mime.casefold() or "macroenabled" in mime.casefold()
                    or "vbaproject" in name.casefold()):
                raise ValueError("duplicate or unsupported package part")
            names.add(name.casefold())
            wrappers = elements(part)
            if len(wrappers) != 1 or wrappers[0].namespaceURI != PKG:
                raise ValueError("missing package part data")
            wrapper = wrappers[0]
            if wrapper.localName == "xmlData":
                data = xml_bytes(wrapper)
            elif wrapper.localName == "binaryData" and not elements(wrapper):
                value = "".join(n.data for n in wrapper.childNodes if n.nodeType in (
                    Node.TEXT_NODE, Node.CDATA_SECTION_NODE))
                data = base64.b64decode("".join(value.split()), validate=True)
            else:
                raise ValueError("unknown package part representation")
            archive.writestr(name[1:], data)
            ET.SubElement(content_types, "Override", PartName=name, ContentType=mime)
        archive.writestr("[Content_Types].xml", ET.tostring(content_types, encoding="utf-8"))
    validate_docx(path)


def validate_relationships(archive, names):
    for entry in names:
        if not entry.endswith(".rels"):
            continue
        folder, name = posixpath.split(entry)
        if posixpath.basename(folder) != "_rels":
            raise ValueError("unexpected relationships part")
        parent = posixpath.dirname(folder)
        source = posixpath.join(parent, name[:-5])
        if entry != "_rels/.rels" and source not in names:
            raise ValueError("missing relationship source")
        root = ET.fromstring(archive.read(entry))
        if root.tag != "{%s}Relationships" % RELS:
            raise ValueError("invalid relationships part")
        ids = set()
        for rel in root:
            target = rel.get("Target")
            identifier = rel.get("Id")
            if not target or not identifier or identifier in ids:
                raise ValueError("ambiguous package relationship")
            ids.add(identifier)
            if rel.get("TargetMode") == "External":
                continue
            uri = urlsplit(target)
            if uri.scheme or uri.netloc or uri.query or rel.get("TargetMode", "Internal") != "Internal":
                raise ValueError("ambiguous internal relationship target")
            target_path = uri.path
            if not target_path and uri.fragment:
                resolved = source
            elif target_path.startswith("/"):
                resolved = posixpath.normpath(target_path[1:])
            else:
                resolved = posixpath.normpath(posixpath.join(parent, target_path))
            if resolved not in names and unquote(resolved) not in names:
                raise ValueError("missing internal relationship target " + target)


def validate_docx(path):
    with zipfile.ZipFile(path) as archive:
        if sum(item.file_size for item in archive.infolist()) > EXPANDED_LIMIT:
            raise ValueError("expanded Word package is too large")
        if archive.testzip() is not None:
            raise ValueError("damaged Word package")
        validate_relationships(archive, set(archive.namelist()))
        types = ET.fromstring(archive.read("[Content_Types].xml"))
        if not any(part.get("PartName") == "/word/document.xml" and part.get("ContentType") == MAIN_TYPE
                   for part in types.findall("{%s}Override" % CT)):
            raise ValueError("expected a macro-free Word document")
        rels = ET.fromstring(archive.read("_rels/.rels"))
        main = [r for r in rels.findall("{%s}Relationship" % RELS) if r.get("Type") in DOCUMENT_REL]
        if (len(main) != 1 or main[0].get("Target") not in ("word/document.xml", "/word/document.xml")
                or main[0].get("TargetMode", "Internal") != "Internal"):
            raise ValueError("unidentified main Word part")
        doc = ET.fromstring(archive.read("word/document.xml"))
        if doc.tag not in {"{%s}document" % WORD, "{%s}document" % STRICT_WORD}:
            raise ValueError("invalid main Word part")
        body_tag = doc.tag[:-len("document")] + "body"
        if len(doc.findall(body_tag)) != 1:
            raise ValueError("missing Word body")


def check_frame(geometry, state):
    if (not all(type(n) in (int, float) and math.isfinite(n) and abs(n) < 100_000 for n in geometry)
            or min(geometry[2:]) <= 0 or type(state) is not int or state not in (0, 1, 2)):
        raise ValueError("invalid window geometry or state")


class Store:
    def __init__(self, root, request):
        if str(uuid.UUID(request)) != request.lower():
            raise ValueError("invalid request UUID")
        self.root = Path(root)
        self.request = request
        self.active = self.root / "active.json"
        self.state = self.root / "state.json"
        self.request_dir = self.root / "requests" / request
        self.staging = self.request_dir / "stage"

    def verify_owner(self, pid):
        if not isinstance(pid, int) or pid < 2:
            raise ValueError("missing command owner")
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            raise ValueError("Word capture command has exited")
        with (self.root / "command.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            raise ValueError("Word capture command released its lock")

    def ensure_active(self):
        if not self.active.exists() or get_json(self.active)["id"] != self.request:
            raise ValueError("stale Word capture request")
        active = get_json(self.active)
        self.verify_owner(active["owner"])
        return active["mode"]

    def prepare(self, mode):
        owner = int(os.environ.get("OFFICE_RESUME_WORD_OWNER", "0"))
        self.verify_owner(owner)
        if mode not in ("quit", "probe"):
            raise ValueError("unknown capture mode")
        host = {}
        if mode == "quit":
            pid = os.environ.get("OFFICE_RESUME_WORD_HOST_PID")
            launch = os.environ.get("OFFICE_RESUME_WORD_HOST_LAUNCH")
            if pid is not None or launch is not None:
                if not pid or not launch:
                    raise ValueError("incomplete Word process identity")
                host = {"hostPID": int(pid), "hostLaunch": float(launch)}
                if host["hostPID"] < 2 or not math.isfinite(host["hostLaunch"]) or host["hostLaunch"] <= 0:
                    raise ValueError("invalid Word process identity")
            state = get_json(self.state) if self.state.exists() else {"pending": False}
            if type(state.get("pending")) is not bool:
                raise ValueError("invalid pending session state")
            if state["pending"] and (not host or any(state.get(k) != v for k, v in host.items())):
                raise ValueError("a planned session is pending resume")
        # Swift holds command.lock throughout capture. Replacing an abandoned request
        # invalidates all its callbacks without touching the committed generation.
        for name in ("requests", "generations", "probes"):
            (self.root / name).mkdir(mode=0o700, exist_ok=True)
        self.request_dir.mkdir(mode=0o700)
        self.staging.mkdir(mode=0o700)
        sync_directory(self.request_dir)
        sync_directory(self.request_dir.parent)
        put_json(self.active, {"id": self.request, "mode": mode, "owner": owner, **host})

    def stage(self, data, mode):
        header = data.split("\n", 8)
        if len(header) != 9:
            raise ValueError("incomplete Word capture response")
        index, name, path, left, top, width, height, state, body = header
        # Older bridges supplied XML immediately after the window state. They
        # cannot attest that a named window was clean.
        if body.lstrip().startswith("<"):
            host_saved, xml = False, body
        else:
            saved_flag, sep, xml = body.partition("\n")
            if not sep or saved_flag not in ("0", "1"):
                raise ValueError(f"{name}: invalid Word saved flag")
            host_saved = saved_flag == "1"
        ordinal = int(index)
        original = Path(path) if path else None
        if (ordinal < 1 or str(ordinal) != index or not name or len(name) > 255 or
                any(ord(c) < 32 for c in name) or "/" in name):
            raise ValueError("invalid document identity")
        try:
            geometry = [float(n) for n in (left, top, width, height)]
            state = int(state)
            check_frame(geometry, state)
            if original and (not original.is_absolute() or ".." in original.parts
                             or original.suffix.lower() != ".docx"
                             or unicodedata.normalize("NFC", original.name) != unicodedata.normalize("NFC", name)):
                raise ValueError("expected the matching local DOCX path")
            fingerprint = digest(original) if original else None
            destination = self.staging / (index + ".docx")
            flat_to_docx(xml, destination)
            saved = host_saved
            if original and (mode == "quit" or host_saved):
                from word_body import restore_strategy
                strategy = restore_strategy(original, destination)
                saved = host_saved and strategy == "clean"
                if mode == "quit":
                    if host_saved and not saved:
                        raise ValueError("Word reports this document saved but its contents differ from the original")
                    if strategy is None:
                        raise ValueError("cannot restore all edits to the original in memory")
            destination.chmod(0o400)
            with destination.open("rb") as out:
                sync_file(out)
            put_json(self.staging / (index + ".json"), dict(
                ordinal=ordinal, name=name, original=path or None, originalSHA256=fingerprint, saved=saved,
                filename=destination.name, sha256=digest(destination), left=geometry[0],
                top=geometry[1], width=geometry[2], height=geometry[3], state=state))
        except Exception as exc:
            raise ValueError(f"{name}: {exc}") from exc

    def check_retry_coverage(self, generation, items):
        if str(uuid.UUID(generation)) != generation.lower():
            raise ValueError("invalid pending generation")
        prior = get_json(self.root / "generations" / generation / "manifest.json")
        if prior.get("version") != 1 or prior.get("generation") != generation or not prior["documents"]:
            raise ValueError("cannot identify pending generation inventory")

        def identity(doc):
            if doc["original"] is not None:
                # Older manifests stored the original URL alone. New generations
                # retain its canonical path at commit, even if an alias later moves.
                path = doc.get("canonicalOriginal") or str(Path(doc["original"]).resolve())
                return "file", path
            return "untitled", doc["name"]

        current = {identity(doc) for doc in items}
        missing = [doc["name"] for doc in prior["documents"] if identity(doc) not in current]
        if missing:
            raise ValueError("pending Word documents missing from retry: " + ", ".join(missing))

    def commit(self, count, mode):
        count = int(count)
        items = [get_json(p) for p in self.staging.glob("*.json")]
        items.sort(key=lambda doc: doc["ordinal"])
        if count < 1 or len(items) != count or any(d["ordinal"] != i for i, d in enumerate(items, 1)):
            raise ValueError("Word window inventory differs from the staged session")
        names = set()
        files = set()
        for doc in items:
            name = doc["name"]
            try:
                check_frame([doc[k] for k in ("left", "top", "width", "height")], doc["state"])
                package = self.staging / doc["filename"]
                if digest(package) != doc["sha256"]:
                    raise ValueError("staged package changed")
                if name.casefold() in names:
                    raise ValueError("ambiguous Word window identity")
                names.add(name.casefold())
                if doc["original"]:
                    original = Path(doc["original"])
                    doc["canonicalOriginal"] = str(original.resolve(strict=True))
                    info = original.stat()
                    identity = (info.st_dev, info.st_ino)
                    if identity in files:
                        raise ValueError("multiple windows for the same original")
                    files.add(identity)
                    if digest(original) != doc["originalSHA256"]:
                        raise ValueError("original changed during capture")
            except Exception as exc:
                raise ValueError(f"{name}: {exc}") from exc
        prior = self.state.read_bytes() if mode == "quit" and self.state.exists() else None
        state = json.loads(prior) if prior is not None else None
        if state is not None and state["pending"]:
            self.check_retry_coverage(state["generation"], items)
        put_json(self.staging / "manifest.json", {
            "version": 1, "generation": self.request, "documents": items})
        destination = self.root / ("probes" if mode == "probe" else "generations") / self.request
        self.staging.rename(destination)
        sync_directory(destination.parent)
        sync_directory(self.request_dir)
        if mode == "quit":
            previous = state["generation"] if state is not None else None
            self.ensure_active()
            try:
                active = get_json(self.active)
                pointer = {"generation": self.request, "previous": previous, "pending": True}
                if "hostPID" in active:
                    pointer.update(hostPID=active["hostPID"], hostLaunch=active["hostLaunch"])
                put_json(self.state, pointer)
            except OSError:
                # A directory sync can fail after the pointer rename. Restore its
                # prior contents before reporting failure to the waiting Word host.
                if self.state.exists() and get_json(self.state)["generation"] == self.request:
                    if prior is not None:
                        atomic_write(self.state, prior)
                    else:
                        self.state.unlink()
                        sync_directory(self.root)
                raise

    def execute(self, op, data):
        if op == "prepare":
            self.prepare(data.strip())
            return "OK"
        if op == "cancel":
            if self.active.exists() and get_json(self.active)["id"] == self.request:
                self.active.unlink()
                sync_directory(self.root)
                if self.staging.exists():
                    shutil.rmtree(self.staging)
            return "OK"
        mode = self.ensure_active()
        if op == "begin":
            return mode
        if op == "fail":
            self.record_error(data)
            return "OK"
        if (self.request_dir / "error.txt").exists():
            raise ValueError("this capture failed")
        try:
            if op == "closed-documents":
                state = get_json(self.state) if self.state.exists() else {}
                if mode != "quit" or state.get("pending") is not True or state.get("generation") != self.request:
                    raise ValueError("Word closure requires the current committed quit")
                atomic_write(self.request_dir / "closed", self.request.encode("ascii"))
            elif op == "stage":
                self.stage(data, mode)
            elif op == "commit":
                self.commit(data.strip(), mode)
            else:
                raise ValueError("unknown Word store operation")
        except Exception as exc:
            self.record_error(str(exc))
            raise
        return "OK"

    def record_error(self, message):
        path = self.request_dir / "error.txt"
        if not path.exists():
            atomic_write(path, message[:4096].encode("utf-8"))


def main():
    op, request, payload = sys.argv[1:]
    root = Path(os.environ.get("OFFICE_RESUME_WORD_ROOT",
                Path.home() / ".OfficeResume/Word"))
    os.umask(0o077)
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    source = Path(payload)
    limit = LIMIT if op == "stage" else 16384
    if source.stat().st_size > limit:
        raise ValueError("Word bridge payload is too large")
    # Serializes individual bridge calls against cancel and takeover after a crash.
    # The command-level lock is deliberately separate, so Word can call back.
    with (root / "store.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        result = Store(root, request).execute(op, source.read_text(encoding="utf-8-sig"))
    print(result)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        sys.exit(str(error))
