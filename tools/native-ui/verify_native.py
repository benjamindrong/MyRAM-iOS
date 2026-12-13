"""Use the reviewed Runline native verification implementation, independent of checkout state."""
import subprocess

REVISION = "70f582cc79779478c6f27c08e1af3bb778109cb0"
SOURCE = REVISION + ":tools/native-ui/verify_native.py"


def run():
    blob = subprocess.check_output(["git", "-C", "/Users/Shared/Dev/Runline", "show", SOURCE])
    module = {"__name__": "native_gate"}
    exec(compile(blob, SOURCE, "exec"), module)
    module["main"]("MyRAM")


if __name__ == "__main__":
    run()
