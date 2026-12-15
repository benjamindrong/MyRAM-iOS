"""Exercise the versioned publication hook with real Git objects, without UI."""
import pathlib
import subprocess
import tempfile
import unittest

HOOK = pathlib.Path(__file__).resolve().parents[1] / "pre-push"
ZERO = "0" * 40


class PrePushTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = pathlib.Path(self.tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.base = self.commit("base\n")
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.head = self.commit("changed\n")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def commit(self, content):
        (self.root / "note.txt").write_text(content)
        self.git("add", "note.txt")
        self.git("commit", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def invoke(self, oid, previous=ZERO, remote="refs/heads/feature", local=None):
        row = f"{local or oid} {oid} {remote} {previous}\n"
        return subprocess.run(["sh", str(HOOK)], cwd=self.root, input=row,
                              text=True, capture_output=True)

    def test_exact_sha_publication_works_without_native_ui_files(self):
        self.git("checkout", "--detach", "-q", self.base)
        result = self.invoke(self.head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.head, result.stdout)
        self.assertIn("native acceptance assessed separately", result.stdout)

    def test_dirty_checkout_does_not_change_immutable_scope(self):
        (self.root / "note.txt").write_text("uncommitted  \n")
        self.assertEqual(self.invoke(self.head).returncode, 0)

    def test_whitespace_error_in_pushed_commit_is_rejected(self):
        bad = self.commit("bad  \n")
        self.assertNotEqual(self.invoke(bad).returncode, 0)

    def test_existing_branch_fast_forward_passes(self):
        self.assertEqual(self.invoke(self.head, self.base).returncode, 0)

    def test_non_fast_forward_fails(self):
        self.assertNotEqual(self.invoke(self.base, self.head).returncode, 0)

    def test_main_push_rejected(self):
        self.assertNotEqual(self.invoke(self.head, remote="refs/heads/main").returncode, 0)

    def test_delete_and_tag_rejected(self):
        self.assertNotEqual(self.invoke(ZERO, self.head, local="(delete)").returncode, 0)
        self.assertNotEqual(self.invoke(self.head, remote="refs/tags/v1").returncode, 0)

    def test_no_updates_is_noop(self):
        result = subprocess.run(["sh", str(HOOK)], cwd=self.root, input="",
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
