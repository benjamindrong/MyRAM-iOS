#!/usr/bin/env python3
"""Serialize installed verification and reconcile exact recoverable simulator owners."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import uuid

EVIDENCE = Path("/Users/Shared/Dev/Evidence")
SCRATCH = Path("/private/tmp")
VOLUME = Path("/Volumes/DevArchive")
ARCHIVE_UUID = "0A0B33E2-61C1-4767-8FA3-9124DF44B70B"


def command(*argv, check=True, timeout=180):
    return subprocess.run(argv, check=check, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=timeout)


def sim(*argv, **options):
    return command("xcrun", "simctl", *argv, **options)


def state(device, family):
    inventory = json.loads(sim("list", "devices", "available", "-j").stdout)
    devices = [item for batch in inventory["devices"].values() for item in batch
               if item["udid"] == device and re.search(family, item["deviceTypeIdentifier"])]
    if len(devices) != 1 or devices[0]["state"] not in {"Shutdown", "Booted"}:
        raise ValueError("Expected one accessible simulator in a stable state")
    return devices[0]


def owned_container(device, bundle):
    result = sim("get_app_container", device, bundle, "app", check=False)
    if result.returncode == 0:
        return Path(result.stdout.decode().strip()).resolve(strict=True)
    if b"NSPOSIXErrorDomain, code=2" in result.stdout:
        return None
    raise RuntimeError(result.stdout.decode(errors="replace"))


def save(path, data):
    temp = path.with_suffix(".pending")
    with temp.open("w") as stream:
        json.dump(data, stream, sort_keys=True, indent=2)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    temp.replace(path)


def sha(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def identity(app, files):
    return "".join(f"{sha(app / item)}  {item}\n" for item in files)


def active_users(work):
    result = command("lsof", "-nP", "+D", str(work), check=False)
    lines = result.stdout.decode(errors="replace").splitlines()
    return [line for line in lines[1:] if len(line.split()) > 4 and line.split()[3] != "cwd"]


def reconcile(directory, args, device):
    ledger = directory / "manifests/ownership.json"
    owner = json.loads(ledger.read_bytes())
    if owner["device"] != device or owner.get("cleanup") == "verified":
        return
    token = str(uuid.UUID(owner["token"]))
    if owner["bundle"] != args.bundle_prefix + token[:8] or owner["identity_files"] != args.identity:
        raise ValueError(f"Invalid recorded ownership of {directory}")
    work = SCRATCH / (args.working_prefix + token)
    if str(work) != owner["work"] or (work.exists() and work.resolve() != work):
        raise ValueError(f"Invalid scratch ownership for {directory}")
    if work.is_dir():
        marker = work / ".verification-owner"
        if marker.is_symlink() or marker.read_text() != token:
            raise ValueError(f"Missing exact scratch owner for {directory}")
        if active_users(work):
            raise RuntimeError(f"Owned files are still in use: {work}")
    initial = owner["initial_state"]
    current = state(device, args.family)["state"]
    expected = directory / "manifests/build-identity.sha256"
    if expected.is_file() and current == "Shutdown":
        sim("boot", device)
        sim("bootstatus", device, "-b")
        current = "Booted"
    if expected.is_file():
        try:
            installed = owned_container(device, owner["bundle"])
            if installed is not None:
                if identity(installed, args.identity) != expected.read_text():
                    raise ValueError("Installed executable differs from the recorded build")
                sim("uninstall", device, owner["bundle"])
                if owned_container(device, owner["bundle"]) is not None:
                    raise RuntimeError("Disposable installation is still present")
        finally:
            if initial == "Shutdown" and current == "Booted":
                sim("shutdown", device)
    elif initial == "Shutdown" and current == "Booted":
        if not (directory / "manifests/boot-intent").is_file():
            raise RuntimeError("Cannot establish ownership of the newly booted simulator")
        sim("shutdown", device)
    if work.exists():
        shutil.rmtree(work)
    if state(device, args.family)["state"] != initial:
        raise RuntimeError("Simulator did not return to its preexisting state")
    owner["cleanup"] = "verified"
    owner["outcome"] = "recovered-interruption"
    save(ledger, owner)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence", required=True)
    parser.add_argument("--run-prefix", required=True)
    parser.add_argument("--working-prefix", required=True)
    parser.add_argument("--bundle-prefix", required=True)
    parser.add_argument("--family", required=True)
    parser.add_argument("--identity", action="append", required=True)
    parser.add_argument("--recover-only", action="store_true")
    parser.add_argument("runner")
    parser.add_argument("device")
    args = parser.parse_args()
    device = str(uuid.UUID(args.device)).upper()
    disk = plistlib.loads(command("diskutil", "info", "-plist", str(VOLUME)).stdout)
    if (disk["VolumeUUID"] != ARCHIVE_UUID or disk["MountPoint"] != str(VOLUME)
            or disk["Internal"] or not disk["Writable"]):
        raise ValueError("Canonical external evidence volume is unavailable")
    parent = EVIDENCE / args.evidence
    if parent.resolve(strict=True) != VOLUME / "Evidence" / args.evidence:
        raise ValueError("Evidence path escaped the canonical root")
    with os.fdopen(os.open(SCRATCH / f"native-ui-simulator-{device}.lock",
                           os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        for directory in sorted(parent.glob(args.run_prefix + "*")):
            if (directory / "manifests/ownership.json").is_file():
                reconcile(directory, args, device)
        if args.recover_only:
            return 0
        repo = Path(command("git", "rev-parse", "--show-toplevel").stdout.decode().strip())
        candidate = command("git", "rev-parse", "HEAD").stdout.decode().strip()
        if command("git", "status", "--porcelain", "--untracked-files=all").stdout:
            raise ValueError("Expected a clean exact-candidate source checkout")
        token = str(uuid.uuid4())
        timestamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        directory = parent / (args.run_prefix + timestamp + "-" + token[:8])
        directory.mkdir(mode=0o700)
        (directory / "raw").mkdir()
        (directory / "manifests").mkdir()
        initial = state(device, args.family)
        work = SCRATCH / (args.working_prefix + token)
        owner = dict(token=token, device=device, bundle=args.bundle_prefix+token[:8], work=str(work),
                     candidate=candidate, initial_state=initial["state"], identity_files=args.identity,
                     cleanup="pending")
        ledger = directory / "manifests/ownership.json"
        save(ledger, owner)
        work.mkdir(mode=0o700)
        (work / ".verification-owner").write_text(token)
        save(directory / "raw/device-initial.json", initial)
        env = dict(os.environ, NATIVE_UI_RUN=str(directory), NATIVE_UI_WORK=str(work),
                   NATIVE_UI_OWNER=token, NATIVE_UI_BUNDLE=owner["bundle"])
        print(directory, flush=True)
        result = subprocess.run(["/bin/bash", args.runner, device], cwd=repo, env=env,
                                pass_fds=(lock.fileno(),))
        if (not work.exists() and state(device, args.family)["state"] == initial["state"]
                and (directory / "raw/cleanup.log").is_file()):
            owner.update(cleanup="verified", outcome="passed" if result.returncode == 0 else "failed")
            save(ledger, owner)
        else:
            reconcile(directory, args, device)
        return result.returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print(exc, file=sys.stderr)
        sys.exit(1)
