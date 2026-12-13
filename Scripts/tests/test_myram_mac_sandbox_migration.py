import importlib.util
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("myram_mac_sandbox_migration", Path(__file__).resolve().parents[1] / "myram_mac_sandbox_migration.py")
m = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(m)


class MigrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / "home"
        self.shared = self.home / "Library/Application Support/MyRAM"
        self.shared.mkdir(parents=True)
        self.source = self.root / "reviewed-backup"
        self.source.mkdir()
        (self.source / "state.json").write_bytes(b'{"state":"synthetic"}')
        self.staging = self.root / "staging"
        self.staging.mkdir()

    def profile(self, name, ident):
        bundle, group = m.PROFILES[name]
        prefs = self.home / "Library/Preferences" / (bundle + ".plist")
        prefs.parent.mkdir(parents=True, exist_ok=True)
        prefs.write_bytes(plistlib.dumps({m.DEVICE_KEY: ident, m.PEER_KEY: b"synthetic-archive"}))
        store = self.home / "Library/Group Containers" / group / "Library/Application Support/MyRAM_Main.store"
        store.parent.mkdir(parents=True)
        store.write_bytes(b"synthetic-store")

    def report(self):
        return m.inspect_legacy(self.home)

    def test_two_predecessors_block_even_with_single_owner_outgoing_queue(self):
        self.profile("debug", "00000000-0000-4000-8000-000000000001")
        self.profile("release", "00000000-0000-4000-8000-000000000002")
        (self.shared / "mac-unsent-batch-queue.json").write_text(json.dumps({"version":2,"batches":[{"originDeviceID":"00000000-0000-4000-8000-000000000002","secret":"not reported"}]}))
        actor = self.shared / "AnchoredSequenceActor"
        actor.mkdir()
        (actor / "actor-state.json").write_bytes(b"synthetic")
        report = self.report()
        self.assertEqual(report["outgoing_batches"], {"release":1})
        self.assertTrue(report["shared_actor_state_present"])
        self.assertEqual(report["decision"], "multiple_predecessors_require_ownership_resolution")
        self.assertNotIn("secret", json.dumps(report))
        self.assertNotIn("00000000-0000", json.dumps(report))
        with self.assertRaises(m.MigrationBlocked):
            m.stage_reviewed_snapshot(self.source,self.staging,owner_report=report,approved_owner="release",approved_digest=m.snapshot_index(self.source)[0])
        self.assertEqual(list(self.staging.iterdir()), [])

    def test_single_predecessor_requires_review_and_stages_exact_snapshot(self):
        self.profile("release", "00000000-0000-4000-8000-000000000002")
        report = self.report()
        self.assertEqual(report["decision"], "single_observed_predecessor_requires_review")
        approved = m.snapshot_index(self.source)
        stage = m.stage_reviewed_snapshot(self.source,self.staging,owner_report=report,approved_owner="release",approved_digest=approved[0])
        self.assertEqual(m.snapshot_index(stage/"payload"), approved)
        self.assertEqual(m.snapshot_index(self.source), approved)
        receipt = json.loads((stage/"receipt.json").read_text())
        self.assertEqual(receipt["bundle_identifier"], m.PROFILES["release"][0])
        self.assertEqual(receipt["snapshot_sha256"], approved[0])

    def test_unknown_origin_blocks_exclusive_review(self):
        self.profile("release", "00000000-0000-4000-8000-000000000002")
        (self.shared/"mac-unsent-batch-queue.json").write_text(json.dumps({"version":1,"batches":[{"originDeviceID":"00000000-0000-4000-8000-000000000003"}]}))
        self.assertEqual(self.report()["decision"],"incomplete_or_conflicting_predecessor")

    def test_snapshot_change_rejects_before_staging(self):
        self.profile("release", "00000000-0000-4000-8000-000000000002")
        approved=m.snapshot_index(self.source)[0]
        (self.source/"state.json").write_bytes(b"changed")
        with self.assertRaises(m.MigrationBlocked):
            m.stage_reviewed_snapshot(self.source,self.staging,owner_report=self.report(),approved_owner="release",approved_digest=approved)
        self.assertEqual(list(self.staging.iterdir()), [])

    def test_interrupted_copy_removes_only_owned_stage(self):
        self.profile("release", "00000000-0000-4000-8000-000000000002")
        existing=self.staging/"existing";existing.mkdir()
        approved=m.snapshot_index(self.source)[0]
        with patch.object(m.shutil,"copytree",side_effect=OSError("injected")):
            with self.assertRaises(OSError):
                m.stage_reviewed_snapshot(self.source,self.staging,owner_report=self.report(),approved_owner="release",approved_digest=approved)
        self.assertEqual(list(self.staging.iterdir()), [existing])
        self.assertEqual(m.snapshot_index(self.source)[0], approved)

    def test_symlink_rejected(self):
        (self.source/"link").symlink_to(self.source/"state.json")
        with self.assertRaises(m.MigrationBlocked):m.snapshot_index(self.source)

    def test_unattributed_legacy_blocks(self):
        (self.shared/"unattributed.json").write_bytes(b"synthetic")
        self.assertEqual(self.report()["decision"],"unattributed_legacy_state")


if __name__ == "__main__":
    unittest.main()
