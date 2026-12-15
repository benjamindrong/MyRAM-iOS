"""Use the reviewed Runline native verification implementation, independent of checkout state."""
import subprocess
import sys
from pathlib import Path

REVISION = "10dd1d32ba48b2e95b214297521397fc39f4fe14"
SOURCE = REVISION + ":tools/native-ui/verify_native.py"


def run():
    if "--plan-push" in sys.argv[1:]:
        if sys.argv[1:] != ["--plan-push"]:
            raise SystemExit("Push checks do not accept native selectors")
        repo = Path(__file__).resolve().parents[2]
        raise SystemExit(subprocess.run(["sh", "Scripts/pre-push"], cwd=repo).returncode)
    blob = subprocess.check_output(["git", "-C", "/Users/Shared/Dev/Runline", "show", SOURCE])
    module = {"__name__": "native_gate"}
    exec(compile(blob, SOURCE, "exec"), module)
    module["main"]("MyRAM")


if __name__ == "__main__":
    run()
