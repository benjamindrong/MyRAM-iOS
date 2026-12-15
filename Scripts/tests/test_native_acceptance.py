"""Real Git scope and read-only receipt verification regressions."""
import hashlib
import importlib.util
import json
import pathlib
import subprocess
import tempfile
import unittest
from unittest.mock import Mock

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "tools/native-ui/verify_native.py"
SPEC = importlib.util.spec_from_file_location("native_acceptance", SCRIPT)
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)


class NativeAcceptanceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.authority = self.root / "Evidence"
        self.parent = self.authority / "MyRAM/UI-Automation"
        self.parent.mkdir(parents=True)
        self.git("init", "-q")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.base = self.change("README.md", "base")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

    def change(self, path, content):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)
        self.git("add", path)
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def inspect(self, head, loader=None):
        if loader is None:
            loader = lambda: self.fail("Unnecessary native gate load")
        return gate.inspect(self.repo, self.authority, self.base, head, loader)

    def test_tooling_does_not_require_native_receipts(self):
        head = self.change("Scripts/pre-push", "hook")
        report = self.inspect(head)
        self.assertEqual(report["status"], "passed")
        self.assertEqual(report["selection"][0]["status"], "not_applicable")
        self.assertTrue(all(x["status"] == "not_applicable" for x in report["requirements"]))

    def test_unknown_packaging_or_storage_impact_blocks_without_launch(self):
        head = self.change("MyRAM/PersistenceManager.swift", "change")
        report = self.inspect(head)
        self.assertEqual(report["status"], "outstanding")
        self.assertEqual(report["selection"][0]["status"], "outstanding")

    def test_editor_platform_selection(self):
        self.assertEqual(gate.selected(gate.selection(["MyRAM/Views/NoteEditorView.swift"])),
                         ["iphone", "ipad"])
        self.assertEqual(gate.selected(gate.selection(["MyRAM/Mac/MacNoteEditorView.swift"])), ["mac"])
        self.assertEqual(gate.selected(gate.selection(["MyRAM/Markdown/MarkdownPreview.swift"])),
                         ["mac", "iphone", "ipad"])

    def test_missing_receipt_is_outstanding(self):
        head = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        report = self.inspect(head, lambda: {})
        self.assertEqual(report["status"], "outstanding")
        self.assertEqual(report["requirements"][0]["status"], "outstanding")

    def receipt(self, source):
        run = self.parent / "test-run"
        run.mkdir()
        (run / "manifests").mkdir()
        (run / "raw").mkdir()
        ledger = run / "manifests/host-ownership.json"
        ledger.write_text(json.dumps(dict(candidate=source, cleanup="verified", outcome="passed",
                                         work=str(self.root / "removed"))))
        for name in ("one.png", "two.png"):
            (run / "raw" / name).write_bytes(name.encode())
        def proof(path, candidate, device):
            self.assertEqual(candidate, source)
            self.assertIsNone(device)
            owner = json.loads((path / "manifests/host-ownership.json").read_text())
            if owner["candidate"] != candidate:
                raise ValueError("wrong candidate")
            files = [path / "manifests/host-ownership.json", *sorted((path / "raw").glob("*.png"))]
            return {str(p.relative_to(self.parent)): hashlib.sha256(p.read_bytes()).hexdigest() for p in files}
        key = lambda sha, platform, device: f"native-pass-{sha}-{platform}-{device or 'host'}"
        marker = self.parent / (key(source, "mac", None) + "-fixture") / "manifests/run.json"
        marker.parent.mkdir(parents=True)
        marker.write_text(json.dumps(dict(candidate=source, platform="mac", device=None,
                                          project="MyRAM", status="passed", run=run.name,
                                          hashes=proof(run, source, None))))
        return run, marker, lambda: dict(proof=proof, receipt_key=key)

    def test_exact_receipt_and_documentation_equivalent_reuse(self):
        source = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        _, marker, loader = self.receipt(source)
        report = self.inspect(source, loader)
        self.assertEqual(report["status"], "passed")
        evidence = report["requirements"][0]["evidence"]
        self.assertEqual(evidence["receipt_sha256"], hashlib.sha256(marker.read_bytes()).hexdigest())
        head = self.change("docs/editor.md", "docs")
        evidence = self.inspect(head, loader)["requirements"][0]["evidence"]
        self.assertEqual(evidence["source_candidate"], source)
        self.assertEqual(evidence["unchanged_input_exceptions"], ["docs/editor.md"])

    def test_changed_input_does_not_reuse_receipt(self):
        source = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        _, _, loader = self.receipt(source)
        head = self.change("MyRAM/Mac/MacNoteEditorView.swift", "changed editor")
        self.assertEqual(self.inspect(head, loader)["status"], "outstanding")

    def test_tampered_or_redirected_receipt_evidence_fails(self):
        source = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        run, _, loader = self.receipt(source)
        image = run / "raw/one.png"
        image.write_bytes(b"tampered")
        self.assertEqual(self.inspect(source, loader)["status"], "outstanding")
        image.unlink()
        outside = self.root / "outside.png"
        outside.write_bytes(b"one.png")
        image.symlink_to(outside)
        self.assertEqual(self.inspect(source, loader)["status"], "outstanding")

    def native_module(self, loader):
        module = loader()
        module["has_receipt"] = Mock(side_effect=AssertionError("Legacy reuse policy"))
        module["equivalent_parent"] = Mock(side_effect=AssertionError("Legacy parent policy"))
        executed = Mock()

        def native_verify(project, head, platform, parent, device, env):
            # The pinned producer first consults has_receipt, then traverses
            # equivalent_parent, then executes if no reusable receipt exists.
            if module["has_receipt"](project, head, platform, parent, device):
                return
            self.assertIsNone(module["equivalent_parent"](project, head))
            executed(project, head, platform, parent, device, env)

        module["verify"] = native_verify
        gate.bind_native_policy(module, self.repo)
        return module, executed

    def test_execution_and_review_reuse_the_same_documentation_receipt(self):
        source = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        _, _, loader = self.receipt(source)
        head = self.change("docs/editor.md", "documentation")
        module, executed = self.native_module(loader)
        module["verify"]("MyRAM", head, "mac", self.parent, None, {})
        executed.assert_not_called()
        report = self.inspect(head, loader)
        self.assertEqual(report["status"], "passed")
        self.assertEqual(report["requirements"][0]["evidence"]["source_candidate"], source)

    def test_legacy_dispatcher_exception_cannot_bypass_shared_policy(self):
        source = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        _, _, loader = self.receipt(source)
        head = self.change("Scripts/verify.py", "changed dispatcher contract")
        module, executed = self.native_module(loader)
        self.assertEqual(self.inspect(head, loader)["status"], "outstanding")
        with self.assertRaisesRegex(ValueError, "did not publish an admissible receipt"):
            module["verify"]("MyRAM", head, "mac", self.parent, None, {})
        executed.assert_called_once_with("MyRAM", head, "mac", self.parent, None, {})

    def test_new_execution_must_publish_evidence_accepted_by_review(self):
        head = self.change("MyRAM/Mac/MacNoteEditorView.swift", "editor")
        module, executed = self.native_module(lambda: {})
        # No receipt exists yet, so no native proof callback is needed until
        # the producer publishes one. Use the fixture producer as that seam.
        def publish(*args):
            _, _, loader = self.receipt(head)
            module.update(loader())
        executed.side_effect = publish
        module["verify"]("MyRAM", head, "mac", self.parent, None, {})
        executed.assert_called_once()
        self.assertEqual(self.inspect(head, lambda: module)["status"], "passed")

    def test_diverged_target_cannot_certify_merge(self):
        head = self.change("Scripts/pre-push", "hook")
        self.git("checkout", "--detach", "-q", self.base)
        target = self.change("README.md", "advanced target")
        with self.assertRaisesRegex(ValueError, "Integrate the exact"):
            gate.inspect(self.repo, self.authority, target, head,
                         lambda: self.fail("No native gate load on stale candidate"))

    def record_review(self, candidate, changed_paths):
        record = {"schema": "myram.installed-editor-reviewed-impact.v1", "reviews": [
            {"target": self.base, "source": "review fixture", "changes": [
                {"path": path, "before": gate.tree_entry(self.repo, self.base, path),
                 "after": gate.tree_entry(self.repo, candidate, path),
                 "reason": "Reviewed non-editor behavior; covered by focused native tests"}
                for path in changed_paths]}]}
        return self.change(gate.REVIEW_PATH, json.dumps(record))

    def test_reviewed_non_editor_scope_is_exact_and_persisted(self):
        path = "MyRAM/Platform/PublicLink.swift"
        candidate = self.change(path, "link")
        head = self.record_review(candidate, [path])
        report = self.inspect(head)
        self.assertEqual(report["status"], "passed")
        row = next(row for row in report["selection"] if row["path"] == path)
        self.assertEqual(row["status"], "not_applicable")
        self.assertEqual(row["review"]["target"], self.base)
        self.assertEqual(row["review"]["after"], gate.tree_entry(self.repo, head, path))
        self.assertEqual(self.inspect(self.change(path, "changed link"))["status"], "outstanding")

    def test_review_does_not_cover_additional_source_inputs(self):
        path = "MyRAM/Platform/PublicLink.swift"
        candidate = self.change(path, "link")
        self.record_review(candidate, [path])
        head = self.change("MyRAM/PersistenceManager.swift", "unreviewed")
        report = self.inspect(head)
        self.assertEqual(report["status"], "outstanding")
        self.assertTrue(all(row["status"] == "outstanding" for row in report["selection"]
                            if row["path"] in (path, "MyRAM/PersistenceManager.swift")))

    def test_review_cannot_waive_classified_editor_acceptance(self):
        editor = "MyRAM/Mac/MacNoteEditorView.swift"
        self.change(editor, "editor")
        other = "MyRAM/Platform/PublicLink.swift"
        candidate = self.change(other, "link")
        head = self.record_review(candidate, [editor, other])
        report = self.inspect(head, lambda: {})
        self.assertEqual(report["status"], "outstanding")
        self.assertEqual(report["requirements"][0]["status"], "outstanding")
        self.assertEqual(next(row for row in report["selection"] if row["path"] == editor)["status"],
                         "required")

    def test_empty_scope_cannot_certify_release(self):
        with self.assertRaisesRegex(ValueError, "no independent scope"):
            self.inspect(self.base)


if __name__ == "__main__":
    unittest.main()
