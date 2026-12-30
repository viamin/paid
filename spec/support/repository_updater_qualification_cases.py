"""Checks the durable, disposable evidence for RDR-087 issue #6285.

The checked receipt is evidence, not an updater adapter. It keeps fixture
identity, supported public interfaces, and negative findings inspectable.

@spec UPGRADE-010 UPGRADE-011 UPGRADE-012 UPGRADE-013 UPGRADE-014 UPGRADE-015 UPGRADE-034 UPGRADE-035
"""

import hashlib
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EVIDENCE = ROOT / "docs/experiments/repository-updater-qualification"
FIXTURES = EVIDENCE / "fixtures"
RECEIPT = EVIDENCE / "receipt-2026-12-25.json"
EXPECTED = {"Gemfile", "package.json", ".tool-versions", "compose.yaml", ".github/workflows/ci.yml", "renovate.json", "updatecli.yaml"}


class RepositoryUpdaterQualificationCases(unittest.TestCase):
    def test_the_receipt_binds_the_identical_fixture_and_machine_interfaces(self):
        receipt = json.loads(RECEIPT.read_text())
        paths = {item["path"] for item in receipt["fixture_files"]}
        self.assertEqual(paths, EXPECTED)
        for item in receipt["fixture_files"]:
            contents = (FIXTURES / item["path"]).read_bytes()
            self.assertEqual(item["sha256"], hashlib.sha256(contents).hexdigest())
        bound = {item["path"]: item["sha256"] for item in receipt["fixture_files"]}
        for item in receipt["fixture_changes_after_execution"]:
            self.assertIn(item["path"], bound)
            self.assertNotEqual(item["executed_sha256"], bound[item["path"]])
        outcomes = {item["candidate"]: item for item in receipt["candidates"]}
        self.assertEqual(set(outcomes), {"paid_agents", "dependabot_core", "renovate", "updatecli"})
        self.assertEqual(outcomes["renovate"]["interface"], "public CLI local dry-run")
        self.assertEqual(outcomes["updatecli"]["interface"], "public CLI pipeline diff")
        self.assertEqual(outcomes["dependabot_core"]["status"], "interface_unavailable")
        self.assertEqual(receipt["selection"]["selected"], [])
        self.assertIn("one producer", receipt["selection"]["recommendation"])


if __name__ == "__main__":
    unittest.main()
