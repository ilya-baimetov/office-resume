import copy
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import native_login_session as witness


class LoginWitnessTests(unittest.TestCase):
    def test_menu_registration_reads_status_without_selecting_an_action(self):
        running = {witness.MENU: [dict(path=str(witness.INSTALLED))]}
        with patch.object(witness, "processes", return_value=running), patch.object(
                witness, "command", return_value='[["Open at Login · On", true]]') as read:
            self.assertEqual(witness.registered_login(True), "on")
            self.assertEqual(Path(read.call_args.args[-1]).name, "menu_action.js")

    def test_menu_registration_rejects_pending_approval(self):
        running = {witness.MENU: [dict(path=str(witness.INSTALLED))]}
        with patch.object(witness, "processes", return_value=running), patch.object(
                witness, "command", return_value='[["Open at Login · Pending", true]]'):
            with self.assertRaisesRegex(ValueError, "settled login preference"):
                witness.registered_login(True)

    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.profile = Path(sandbox.name).resolve()
        self.folder = self.profile / "Temp/restart-acceptance-test"
        self.folder.mkdir(parents=True)
        self.resident = dict(pid=12, path=str(witness.INSTALLED), launch=20)
        self.before = dict(boot="boot-one", user="tester", uid=123, appVersion="1", build="2",
                           executable="abc", login="on", officeVersions={}, macOS="fixture",
                           running={witness.MENU: [self.resident]},
                           session=dict(staged=False, outstandingOutlook=0, hosts={
                               app: dict(generation="fixture", resumed=None) for app in witness.OFFICE}))

    def observe(self, registration, sample):
        self.before["login"] = registration
        (self.folder / "before.json").write_text(json.dumps(self.before))
        current = dict(self.before, boot="boot-two", running=sample[0])
        original_mask = os.umask(0o077)
        try:
            with (patch.object(witness, "PROFILE", self.profile),
                  patch.object(witness.sys, "argv", ["witness", "after-login", str(self.folder)]),
                  patch.object(witness, "snapshot", return_value=current),
                  patch.object(witness, "processes", return_value=sample[1]),
                  patch.object(witness.time, "monotonic", side_effect=[0, 1, 66]),
                  patch.object(witness.time, "sleep"), redirect_stdout(io.StringIO())):
                witness.main()
        finally:
            os.umask(original_mask)

    def test_replaced_enabled_process_cannot_pass_on_a_quiet_retry(self):
        running = {witness.MENU: [self.resident]}
        replaced = copy.deepcopy(running)
        replaced[witness.MENU][0]["launch"] += 1
        with self.assertRaisesRegex(ValueError, "process changed"):
            self.observe("on", [running, replaced])
        with self.assertRaises(FileExistsError):
            self.observe("on", [running, running])
        self.assertFalse((self.folder / "after-login.json").exists())

    def test_disabled_login_accepts_empty_interval(self):
        self.observe("off", [{}, {}])
        evidence = json.loads((self.folder / "after-login.json").read_bytes())
        self.assertEqual(evidence["processSamples"], 1)

    def test_enabled_login_accepts_one_stable_process(self):
        running = {witness.MENU: [self.resident]}
        self.observe("on", [running, running])
        evidence = json.loads((self.folder / "after-login.json").read_bytes())
        self.assertEqual(evidence["end"]["running"], running)

    def test_transient_office_launch_fails_even_when_gone_by_last_sample(self):
        with self.assertRaisesRegex(ValueError, "Office opened"):
            self.observe("off", [{}, {"com.microsoft.Word": [dict(pid=2)]}])
        self.assertFalse((self.folder / "after-login.json").exists())


if __name__ == "__main__":
    unittest.main()
