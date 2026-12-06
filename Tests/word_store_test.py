import fcntl
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
import zipfile
from pathlib import Path
from unittest.mock import patch
from xml.etree import ElementTree as ET

RESOURCES = Path(__file__).resolve().parents[1] / "Sources/OfficeResume/Resources"
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from profile_scratch import temporary_root

sys.path.insert(0, str(RESOURCES))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "AddIn/Reference"))
import word_store as ws


def package(marker):
    return f"""<pkg:package xmlns:pkg="{ws.PKG}" xmlns:w="{ws.WORD}" xmlns:mc="urn:mc" xmlns:new="urn:new">
<pkg:part pkg:name="/_rels/.rels" pkg:contentType="application/vnd.openxmlformats-package.relationships+xml"><pkg:xmlData><Relationships xmlns="{ws.RELS}"><Relationship Id="r1" Type="{sorted(ws.DOCUMENT_REL)[1]}" Target="word/document.xml"/></Relationships></pkg:xmlData></pkg:part>
<pkg:part pkg:name="/word/document.xml" pkg:contentType="{ws.MAIN_TYPE}"><pkg:xmlData><w:document mc:Ignorable="new"><w:body><w:p><w:r><w:rPr><w:b/></w:rPr><w:t>{marker}</w:t></w:r></w:p></w:body></w:document></pkg:xmlData></pkg:part>
<pkg:part pkg:name="/word/media/image1.png" pkg:contentType="image/png"><pkg:binaryData>YWJj</pkg:binaryData></pkg:part></pkg:package>"""


def capture(ordinal, name, path="", marker="marker", saved=None):
    header = [str(ordinal), name, str(path), "10.5", "20", "350", "400", "0"]
    if saved is not None:
        header.append(str(saved))
    return "\n".join(header + [package(marker)])


class GenerationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=temporary_root())
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.owner = patch.dict(os.environ, {"OFFICE_RESUME_WORD_OWNER": str(os.getpid())})
        self.owner.start()
        self.addCleanup(self.owner.stop)
        self.lock = (self.root / "command.lock").open("wb")
        self.addCleanup(self.lock.close)
        fcntl.flock(self.lock, fcntl.LOCK_EX)

    def new(self, mode="quit"):
        store = ws.Store(self.root, str(uuid.uuid4()))
        store.execute("prepare", mode)
        return store

    def previous(self):
        store = self.new()
        store.execute("stage", capture(1, "Untitled1", marker="prior"))
        store.execute("commit", "1")
        store.execute("cancel", "")
        state = ws.get_json(store.state)
        state["pending"] = False
        ws.put_json(store.state, state)
        self.assertEqual(self.marker(store), "prior")
        return store

    def marker(self, store, idx=1, kind="generations"):
        path = self.root / kind / store.request / (str(idx) + ".docx")
        with zipfile.ZipFile(path) as z:
            main = z.read("word/document.xml")
            self.assertIn(b'xmlns:new="urn:new"', main)
            self.assertEqual(z.read("word/media/image1.png"), b"abc")
            tree = ET.fromstring(main)
            self.assertIsNotNone(tree.find(".//{%s}b" % ws.WORD))
            return tree.find(".//{%s}t" % ws.WORD).text

    def test_distinct_packages_and_single_commit(self):
        before = self.previous()
        store = self.new()
        store.execute("stage", capture(1, "North", marker="north"))
        store.execute("stage", capture(2, "South", marker="south"))
        self.assertEqual(ws.get_json(store.state)["generation"], before.request)
        store.execute("commit", "2")
        self.assertEqual(ws.get_json(store.state), dict(generation=store.request, previous=before.request, pending=True))
        self.assertEqual(self.marker(store), "north")
        self.assertEqual(self.marker(store, 2), "south")
        self.assertEqual(self.marker(before), "prior")
        self.assertRaisesRegex(ValueError, "pending resume", self.new)
        with patch.dict(os.environ, OFFICE_RESUME_WORD_HOST_PID="323", OFFICE_RESUME_WORD_HOST_LAUNCH="100.125"):
            self.assertRaisesRegex(ValueError, "pending resume", self.new)

    def test_pending_retry_requires_the_same_word_instance(self):
        host = {"OFFICE_RESUME_WORD_HOST_PID": "323", "OFFICE_RESUME_WORD_HOST_LAUNCH": "1800000000.125"}
        with patch.dict(os.environ, host):
            pending = self.new()
            pending.execute("stage", capture(1, "One", marker="pending"))
            pending.execute("commit", "1")
            pending.execute("cancel", "")
            original_pointer = pending.state.read_bytes()
            self.assertEqual(ws.get_json(pending.state)["hostPID"], 323)
            self.assertEqual(ws.get_json(pending.state)["hostLaunch"], 1800000000.125)
            # A failed retry on the same live instance can still resume the first checkpoint.
            retry = self.new()
            retry.execute("stage", capture(1, "One", marker="partial"))
            self.assertRaisesRegex(ValueError, "inventory", retry.execute, "commit", "2")
        for other in ({}, dict(host, OFFICE_RESUME_WORD_HOST_PID="324"),
                      dict(host, OFFICE_RESUME_WORD_HOST_LAUNCH="1800000000.126")):
            with self.subTest(other=other), patch.dict(os.environ, other):
                self.assertRaisesRegex(ValueError, "pending resume", self.new)
                probe = self.new("probe")
                probe.execute("stage", capture(1, "Probe"))
                probe.execute("commit", "1")
                self.assertEqual(pending.state.read_bytes(), original_pointer)
        with patch.dict(os.environ, host):
            retry = self.new()
            retry.execute("stage", capture(1, "One", marker="fresh"))
            retry.execute("commit", "1")
            self.assertEqual(ws.get_json(retry.state)["previous"], pending.request)
            self.assertEqual(self.marker(pending), "pending")
            self.assertEqual(self.marker(retry), "fresh")

    def test_retry_covers_all_prior_documents_and_allows_additions(self):
        real = self.root / "documents"
        real.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(real, target_is_directory=True)
        original = real / "Meeting.docx"
        ws.flat_to_docx(package("saved"), original)
        other = self.root / original.name
        ws.flat_to_docx(package("other"), other)
        with patch.dict(os.environ, OFFICE_RESUME_WORD_HOST_PID="323", OFFICE_RESUME_WORD_HOST_LAUNCH="100.125"):
            old = self.new()
            old.execute("stage", capture(1, "Document1"))
            old.execute("stage", capture(2, original.name, alias / original.name, "first edit"))
            old.execute("commit", "2")
            original_pointer = old.state.read_bytes()
            # A different file with the same basename and a different untitled
            # document cannot replace either item, even when the count matches.
            partial = self.new()
            partial.execute("stage", capture(1, "Document2"))
            partial.execute("stage", capture(2, other.name, other, "other edit"))
            self.assertRaisesRegex(ValueError, "missing from retry: Document1, Meeting.docx",
                                   partial.execute, "commit", "2")
            self.assertEqual(partial.state.read_bytes(), original_pointer)
            self.assertEqual(self.marker(old, 2), "first edit")

            complete = self.new()
            complete.execute("stage", capture(1, original.name, original, "latest edit"))
            complete.execute("stage", capture(2, "Document2", marker="new work"))
            complete.execute("stage", capture(3, "Document1", marker="unsaved latest"))
            complete.execute("commit", "3")
            self.assertEqual(ws.get_json(complete.state)["previous"], old.request)
            self.assertEqual([self.marker(complete, n) for n in (1, 2, 3)],
                             ["latest edit", "new work", "unsaved latest"])

    def test_document_closure_requires_current_committed_quit(self):
        early = self.new()
        with self.assertRaisesRegex(ValueError, "current committed quit"):
            early.execute("closed-documents", "")
        self.assertFalse((early.request_dir / "closed").exists())
        committed = self.new()
        committed.execute("stage", capture(1, "Document1"))
        committed.execute("commit", "1")
        self.assertEqual(committed.execute("closed-documents", ""), "OK")
        self.assertEqual((committed.request_dir / "closed").read_text(), committed.request)
        probe = self.new("probe")
        with self.assertRaisesRegex(ValueError, "current committed quit"):
            probe.execute("closed-documents", "")
        self.assertFalse((probe.request_dir / "closed").exists())

    def test_frames_match_swift_resume_bounds(self):
        for index, value in [(3, "-100000"), (4, "100000"), (5, "100000"), (6, "100001"),
                             (5, "0"), (6, "-1"), (3, "NaN"), (6, "inf"), (7, "-1"), (7, "3")]:
            with self.subTest(index=index, value=value):
                fields = capture(1, "WindowOne").split("\n")
                fields[index] = value
                store = self.new()
                self.assertRaisesRegex(ValueError, "WindowOne: invalid window", store.execute, "stage",
                                       "\n".join(fields))
                self.assertFalse(store.state.exists())
        fields = capture(1, "WindowOne").split("\n")
        fields[3:8] = ["-99999.99", "99999.99", "99999.99", "0.01", "2"]
        store = self.new()
        store.execute("stage", "\n".join(fields))
        item = store.staging / "1.json"
        row = ws.get_json(item)
        row["height"] = 100000
        ws.put_json(item, row)
        self.assertRaisesRegex(ValueError, "WindowOne: invalid window", store.execute, "commit", "1")
        self.assertFalse(store.state.exists())

    def test_probe_does_not_publish(self):
        before = self.previous()
        state = before.state.read_bytes()
        original = self.root / "Named.docx"
        ws.flat_to_docx(package("saved"), original)
        capture_store = self.new("probe")
        capture_store.execute("stage", capture(1, original.name, original, "unsaved"))
        capture_store.execute("commit", "1")
        self.assertEqual(before.state.read_bytes(), state)
        self.assertEqual(self.marker(capture_store, kind="probes"), "unsaved")
        manifest = ws.get_json(self.root / "probes" / capture_store.request / "manifest.json")
        self.assertEqual(manifest["documents"][0]["originalSHA256"], ws.digest(original))

    def test_failed_second_stage_keeps_previous(self):
        before = self.previous()
        store = self.new()
        store.execute("stage", capture(1, "One"))
        broken = capture(2, "Two").replace(ws.MAIN_TYPE, "application/other")
        with self.assertRaisesRegex(ValueError, "Two"):
            store.execute("stage", broken)
        self.assertIn("Two", (store.request_dir / "error.txt").read_text())
        self.assertRaisesRegex(ValueError, "failed", store.execute, "commit", "1")
        self.assertEqual(ws.get_json(store.state)["generation"], before.request)

    def test_interruption_invalidates_late_callbacks(self):
        before = self.previous()
        abandoned = self.new()
        abandoned.execute("stage", capture(1, "Discarded"))
        recovered = self.new()
        abandoned.execute("cancel", "")
        self.assertRaisesRegex(ValueError, "stale", abandoned.execute, "stage", capture(2, "Late"))
        self.assertEqual(recovered.execute("begin", ""), "quit")
        self.assertEqual(ws.get_json(recovered.state)["generation"], before.request)

    def test_source_changed_during_capture(self):
        before = self.previous()
        store = self.new("probe")
        original = self.root / "Source.docx"
        ws.flat_to_docx(package("base"), original)
        store.execute("stage", capture(1, original.name, original, "live"))
        original.write_bytes(b"newer")
        with self.assertRaisesRegex(ValueError, "Source.docx: original changed"):
            store.execute("commit", "1")
        self.assertEqual(original.read_bytes(), b"newer")
        self.assertEqual(ws.get_json(store.state)["generation"], before.request)

    def test_publish_interrupted_before_pointer(self):
        before = self.previous()
        store = self.new()
        store.execute("stage", capture(1, "One"))
        real = ws.put_json

        def crash(path, data):
            if path == store.state:
                raise OSError("publication interrupted")
            real(path, data)

        with patch.object(ws, "put_json", side_effect=crash):
            self.assertRaisesRegex(OSError, "interrupted", store.execute, "commit", "1")
        self.assertEqual(ws.get_json(store.state)["generation"], before.request)
        self.assertEqual(self.marker(before), "prior")

    def test_failed_directory_sync_rolls_back_published_pointer(self):
        before = self.previous()
        previous_pointer = before.state.read_bytes()
        store = self.new()
        store.execute("stage", capture(1, "One"))
        real_sync = ws.sync_directory
        failed = False

        def once(path):
            nonlocal failed
            if path == self.root and not failed:
                failed = True
                raise OSError("cannot sync pointer directory")
            real_sync(path)

        with patch.object(ws, "sync_directory", side_effect=once):
            self.assertRaisesRegex(OSError, "sync pointer", store.execute, "commit", "1")
        self.assertTrue(failed)
        self.assertEqual(store.state.read_bytes(), previous_pointer)

    def test_unsupported_packages_stop_the_generation(self):
        good = capture(1, "Test")
        for invalid in (
                good.replace("/word/media/image1.png", "/../image.png"),
                good.replace("image/png", "application/vnd.ms-office.vbaProject"),
                good.replace("YWJj", "Y!Jj"),
                good.replace('Target="word/document.xml"', 'Target="word/missing.xml"'),
                good.replace("<pkg:package", "<!DOCTYPE test SYSTEM 'unused'><pkg:package")):
            with self.subTest():
                store = self.new()
                self.assertRaisesRegex(ValueError, "Test", store.execute, "stage", invalid)
                self.assertFalse(store.state.exists())

    def test_host_saved_requires_matching_live_and_disk_package(self):
        original = self.root / "Clean.docx"
        ws.flat_to_docx(package("same text"), original)
        clean = self.new()
        clean.execute("stage", capture(1, original.name, original, "same text", saved=1))
        self.assertIs(ws.get_json(clean.staging / "1.json")["saved"], True)
        for recorded in (0, None):
            dirty = self.new()
            dirty.execute("stage", capture(1, original.name, original, "same text", saved=recorded))
            self.assertIs(ws.get_json(dirty.staging / "1.json")["saved"], False)
        external = self.new()
        self.assertRaisesRegex(ValueError, "contents differ", external.execute, "stage",
                               capture(1, original.name, original, "other text", saved=1))
        self.assertFalse(external.state.exists())
        diagnostic = self.new("probe")
        diagnostic.execute("stage", capture(1, original.name, original, "other text", saved=1))
        self.assertIs(ws.get_json(diagnostic.staging / "1.json")["saved"], False)

    def test_named_restore_eligibility_is_required_before_quit(self):
        store = self.new()
        original = self.root / "Source.docx"
        ws.flat_to_docx(package("base"), original)
        with patch.dict(sys.modules, word_body=unittest.mock.Mock(restore_strategy=lambda *_: None)):
            self.assertRaisesRegex(ValueError, "Source.docx: cannot restore", store.execute, "stage",
                                   capture(1, original.name, original, "edited"))
        self.assertFalse(store.state.exists())

    def test_incomplete_or_corrupt_generation(self):
        for fault in ("count", "checksum", "duplicate", "path"):
            with self.subTest(fault=fault):
                store = self.new("probe")
                store.execute("stage", capture(1, "One"))
                if fault == "path":
                    self.assertRaisesRegex(ValueError, "local DOCX", store.execute, "stage",
                                           capture(2, "evil.docx", "../evil.docx"))
                    continue
                if fault == "checksum":
                    (store.staging / "1.docx").chmod(0o600)
                    (store.staging / "1.docx").write_bytes(b"truncated")
                if fault == "duplicate":
                    store.execute("stage", capture(2, "ONE"))
                count = "2" if fault in ("count", "duplicate") else "1"
                with self.assertRaises(ValueError):
                    store.execute("commit", count)
                self.assertFalse(store.state.exists())

    def test_python_cli_uses_utf8_payload_and_shared_command_lock(self):
        request = str(uuid.uuid4())
        payload = self.root / "payload.txt"
        env = dict(os.environ, OFFICE_RESUME_WORD_ROOT=str(self.root), PYTHONDONTWRITEBYTECODE="1")
        for op, body, reply in [
                ("prepare", "probe", "OK"), ("begin", "", "probe"),
                ("stage", capture(1, "Résumé", marker="é"), "OK"), ("commit", "1", "OK"),
                ("cancel", "", "OK")]:
            payload.write_text(body, encoding="utf-8")
            result = subprocess.run([sys.executable, str(Path(ws.__file__)),
                                     op, request, str(payload)], env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), reply)
        self.assertEqual(self.marker(ws.Store(self.root, request), kind="probes"), "é")

    def test_owner_and_lock(self):
        store = self.new()
        fcntl.flock(self.lock, fcntl.LOCK_UN)
        self.assertRaisesRegex(ValueError, "released", store.execute, "stage", capture(1, "One"))
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        proc = subprocess.Popen([sys.executable, "-c", "pass"])
        proc.wait()
        ws.put_json(store.active, dict(id=store.request, mode="quit", owner=proc.pid))
        self.assertRaisesRegex(ValueError, "exited", store.execute, "begin", "")


if __name__ == "__main__":
    unittest.main()
