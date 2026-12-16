"""Execute the installed editor scenario dispatch without Xcode or a simulator."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest


class InstalledEditorFailFastTests(unittest.TestCase):
    def run_dispatch(self, failure, focus="all"):
        worker = Path(__file__).resolve().parents[1] / "run-installed-session.sh"
        source = worker.read_text()
        start = source.index('focus=${MYRAM_INSTALLED_FOCUS:-all}')
        end = source.index('if [[ "$focus" == all ]]; then', start)
        dispatch = source[start:end]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "raw").mkdir()
            (root / "manifests").mkdir()
            trace = root / "trace"
            env = dict(os.environ, RUN=tmp, TRACE=str(trace), FAILURE=failure,
                       MYRAM_INSTALLED_FOCUS=focus)
            prelude = r'''
set -eEuo pipefail
run=$RUN
products=$RUN
unit_config=$RUN/config
device=fixture
bundle=fixture
journal_fixture() { printf 'journal:%s\n' "$1" >> "$TRACE"; }
python3() {
  cat >/dev/null
  printf 'test:%s\n' "$4" >> "$TRACE"
  if [[ "$4" == testInstalledOfflineRead && "$FAILURE" == timeout ]]; then return 124; fi
}
xcrun() {
  printf 'parse:%s\n' "${@: -1}" >> "$TRACE"
  if [[ "${@: -1}" == *testInstalledOfflineRead.xcresult && "$FAILURE" == missing ]]; then return 1; fi
  printf '{}\n'
}
jq() {
  if [[ "${@: -1}" == *testInstalledOfflineRead.json && "$FAILURE" == invalid ]]; then return 1; fi
}
'''
            result = subprocess.run(["bash", "-c", prelude + dispatch], env=env,
                                    text=True, capture_output=True, timeout=10)
            return result, trace.read_text().splitlines()

    def test_timeout_stops_before_parse_or_dependent_recovery(self):
        result, trace = self.run_dispatch("timeout")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(trace[-1], "test:testInstalledOfflineRead")
        self.assertIn("testInstalledOfflineRead", result.stderr)
        self.assertNotIn("journal:recover", trace)

    def test_missing_or_invalid_result_stops_before_dependent_recovery(self):
        for failure in ("missing", "invalid"):
            with self.subTest(failure=failure):
                result, trace = self.run_dispatch(failure)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(trace[-1].endswith("testInstalledOfflineRead.xcresult"))
                self.assertNotIn("journal:recover", trace)
                self.assertIn("testInstalledOfflineRead", result.stderr)

    def test_keyboard_remediation_only_executes_title_and_keyboard(self):
        result, trace = self.run_dispatch("none", focus="keyboard-remediation")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([line for line in trace if line.startswith("test:")],
                         ["test:testInstalledNewNoteAndTitles", "test:testInstalledKeyboardDismissal"])
        self.assertFalse(any(line.startswith("journal:") for line in trace))

    def test_inline_success_executes_both_selected_scenarios(self):
        result, trace = self.run_dispatch("none", focus="inline")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([line for line in trace if line.startswith("test:")],
                         ["test:testInstalledInlineHeadingAndList", "test:testInstalledInlineTable"])


if __name__ == "__main__":
    unittest.main()
