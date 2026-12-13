"""Use the reviewed Runline native verification implementation, independent of checkout state."""
import subprocess

REVISION = "c2af038171fa277ac25b9358580e18ac1486009a"
SOURCE = REVISION + ":tools/native-ui/verify_native.py"


def run():
    blob = subprocess.check_output(["git", "-C", "/Users/Shared/Dev/Runline", "show", SOURCE])
    module = {"__name__": "native_gate"}
    exec(compile(blob, SOURCE, "exec"), module)
    module["main"]("MyRAM")


if __name__ == "__main__":
    run()
