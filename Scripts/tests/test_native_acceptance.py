"""Real Git scope and read-only receipt verification regressions."""
import hashlib
import importlib.util
import json
import pathlib
import subprocess
import tempfile
import unittest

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

    def test_diverged_target_cannot_certify_merge(self):
        head = self.change("Scripts/pre-push", "hook")
        self.git("checkout", "--detach", "-q", self.base)
        target = self.change("README.md", "advanced target")
        with self.assertRaisesRegex(ValueError, "Integrate the exact"):
            gate.inspect(self.repo, self.authority, target, head,
                         lambda: self.fail("No native gate load on stale candidate"))

    def test_empty_scope_cannot_certify_release(self):
        with self.assertRaisesRegex(ValueError, "no independent scope"):
            self.inspect(self.base)


if __name__ == "__main__":
    unittest.main()
