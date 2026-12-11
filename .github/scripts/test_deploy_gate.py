import unittest

from deploy_gate import classify, main


class DeploymentGate(unittest.TestCase):
    def test_panel_and_read_projections_can_deploy(self):
        self.assertEqual(classify(["Website/backoffice/src/screens/accounts.tsx", "Website/src/backoffice/records.js"]), "auto")

    def test_public_site_changes_deploy_after_ci(self):
        site = ["Website/site/index.html", "Website/site/style.css", "Website/site/theme.js", "Website/site/icons/office-resume.png"]
        self.assertEqual(classify(site), "auto")
        for protected in ("Website/site/_headers", "Website/site/launch-offers.js", ".github/office-auto-deploy-paths.txt"):
            with self.subTest(path=protected):
                self.assertEqual(classify([*site, protected]), "manual")

    def test_migration_or_access_change_wins_over_safe_change(self):
        panel = "Website/backoffice/src/screens/overview.tsx"
        for path in ("Website/migrations/0007.sql", "Website/src/backoffice/api.js", "Website/src/backoffice/commands.js",
                     "Website/src/admin.js", "Website/src/admin-session.js", "Website/src/billing.js", "Website/src/stripe.js",
                     "Website/src/launch-checkouts.js", "Website/src/device-login.js", "Website/src/entitlements.js", "Website/worker.js",
                     "Website/wrangler.jsonc", ".github/workflows/deploy-office.yml", "Website/src/new-runtime.js",
                     "Website/backoffice/src/main.tsx", "Website/backoffice/src/screens/admin-tools.tsx",
                     "Website/backoffice/src/lib/dataProvider.ts", "Website/backoffice/src/screens/records.tsx"):
            with self.subTest(path=path):
                self.assertEqual(classify([panel, path]), "manual")

    def test_tests_and_docs_do_not_deploy(self):
        self.assertEqual(classify(["Website/README.md", "Website/test/backoffice.test.js", "Sources/App.swift"]), "none")

    def test_first_deploy_is_manual(self):
        self.assertEqual(main("", "head"), "manual")


if __name__ == "__main__":
    unittest.main()
