import unittest

from deploy_gate import classify, main


class DeploymentGate(unittest.TestCase):
    def test_panel_and_read_projections_can_deploy(self):
        self.assertEqual(classify(["Website/backoffice/src/screens/accounts.tsx", "Website/src/backoffice/records.js"]), "auto")

    def test_migration_or_access_change_wins_over_safe_change(self):
        panel = "Website/backoffice/src/main.tsx"
        for path in ("Website/migrations/0007.sql", "Website/src/backoffice/api.js", "Website/src/backoffice/commands.js",
                     "Website/src/billing.js", "Website/src/device-login.js", "Website/src/entitlements.js", "Website/worker.js",
                     "Website/wrangler.jsonc", ".github/workflows/deploy-office.yml", "Website/src/new-runtime.js"):
            with self.subTest(path=path):
                self.assertEqual(classify([panel, path]), "manual")

    def test_tests_and_docs_do_not_deploy(self):
        self.assertEqual(classify(["Website/README.md", "Website/test/backoffice.test.js", "Sources/App.swift"]), "none")

    def test_first_deploy_is_manual(self):
        self.assertEqual(main("", "head"), "manual")


if __name__ == "__main__":
    unittest.main()
