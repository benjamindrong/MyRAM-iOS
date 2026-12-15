"""Non-destructive pre-sandbox migration planning and verified snapshot staging.

The historical Mac sync root was shared by Debug and Release. Never clone its
actor reservation state into independent writable stores. Ownership must be
established before staging. This module does not install or launch MyRAM.
"""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import tempfile
import uuid

PROFILES = {
    "debug": ("com.northsignalstudio.myram.mac.dev", "group.com.northsignalstudio.myram.mac.dev.widget"),
    "release": ("com.northsignalstudio.myram.mac", "group.com.northsignalstudio.myram.mac.widget"),
}
DEVICE_KEY = "myram.sync.deviceID"
PEER_KEY = "myram.sync.mpcPeerID"
TRUST_KEY = "myram.sync.trustedPeers"


class MigrationBlocked(RuntimeError):
    pass


def entry_kind(path):
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return "absent"
    if stat.S_ISREG(mode):
        return "file"
    if stat.S_ISDIR(mode):
        return "directory"
    raise MigrationBlocked("Unexpected symlink or special file in migration input")


def stable_bytes(path):
    # Refuse symlinks and detect concurrent changes to individual input files.
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f:
        before = os.fstat(f.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise MigrationBlocked("Migration input is not a regular file")
        data = f.read()
        after = os.fstat(f.fileno())
    current = path.lstat()
    def identity(s):
        return s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns
    if identity(before) != identity(after) or identity(after) != identity(current):
        raise MigrationBlocked("Migration input changed while reading")
    return data


def uuid_value(value):
    if not isinstance(value, str):
        return None
    try:
        return str(uuid.UUID(value))
    except ValueError:
        return None


def inspect_legacy(home):
    """Read existing metadata only; returned report contains no identifiers or text."""
    home = Path(home)
    library = home / "Library"
    report = {"profiles": {}, "shared_sync_state": "absent", "outgoing_batches": {},
              "sequence_files": {}, "shared_actor_state_present": False,
              "unattributed_root_entries": 0, "decision": "blocked", "exclusive_owner": None}
    ids = {}
    for name, (bundle, group) in PROFILES.items():
        prefs = library / "Preferences" / (bundle + ".plist")
        sandbox = library / "Containers" / bundle / "Data" / "Library"
        group_support = library / "Group Containers" / group / "Library" / "Application Support"
        store = group_support / "MyRAM_Main.store"
        markers = [entry_kind(p) for p in (store, group_support / "MyRAM_Main.store-wal",
                    group_support / "MyRAM_Main.store-shm", group_support / ".MyRAM_Main_SUPPORT")]
        pref_state = entry_kind(prefs)
        sandbox_state = entry_kind(sandbox / "Application Support" / "MyRAM")
        sandbox_pref = entry_kind(sandbox / "Preferences" / (bundle + ".plist"))
        if pref_state not in ("absent", "file") or sandbox_pref not in ("absent", "file") or sandbox_state not in ("absent", "directory"):
            raise MigrationBlocked("Unexpected preference or sandbox storage type")
        if any(v not in ("absent", "file") for v in markers[:3]) or markers[3] not in ("absent", "directory"):
            raise MigrationBlocked("Unexpected database storage type")
        values = plistlib.loads(stable_bytes(prefs)) if pref_state == "file" else {}
        if not isinstance(values, dict):
            raise MigrationBlocked("Unexpected preference format")
        ids[name] = uuid_value(values.get(DEVICE_KEY))
        report["profiles"][name] = {
            "prior_state": any(v != "absent" for v in markers + [pref_state, sandbox_pref, sandbox_state]),
            "database_present": markers[0] == "file", "legacy_preferences_present": pref_state == "file",
            "device_identity_valid": ids[name] is not None,
            "transport_archive_present": isinstance(values.get(PEER_KEY), bytes) and bool(values[PEER_KEY]),
            "trust_present": TRUST_KEY in values,
            "sandbox_sync_present": sandbox_state != "absent", "sandbox_preferences_present": sandbox_pref != "absent",
        }
    def owner(value):
        key = uuid_value(value)
        matches = [name for name, ident in ids.items() if key is not None and key == ident]
        return matches[0] if len(matches) == 1 else "unattributed"
    def add(counts, key):
        counts[key] = counts.get(key, 0) + 1
    shared = library / "Application Support" / "MyRAM"
    report["shared_sync_state"] = entry_kind(shared)
    if report["shared_sync_state"] not in ("absent", "directory"):
        raise MigrationBlocked("Shared sync root is not a directory")
    if report["shared_sync_state"] == "directory":
        entries = sorted(shared.iterdir())
        for entry in entries:
            kind = entry_kind(entry)
            if entry.name == "mac-unsent-batch-queue.json" and kind == "file":
                queue = json.loads(stable_bytes(entry))
                if not isinstance(queue, dict) or queue.get("version") not in (1, 2) or not isinstance(queue.get("batches"), list):
                    raise MigrationBlocked("Unrecognized outgoing queue format")
                for batch in queue["batches"]:
                    add(report["outgoing_batches"], owner(batch.get("originDeviceID") if isinstance(batch, dict) else None))
            elif entry.name == "sync-batch-sequences" and kind == "directory":
                for counter in entry.iterdir():
                    if entry_kind(counter) != "file":
                        raise MigrationBlocked("Unexpected sequence storage entry")
                    name = counter.name
                    suffix = next((s for s in ("-counter.json", "-sequence-less.json") if name.endswith(s)), None)
                    add(report["sequence_files"], owner(name[:-len(suffix)]) if suffix else "unattributed")
            elif entry.name == "AnchoredSequenceActor" and kind == "directory":
                report["shared_actor_state_present"] = entry_kind(entry / "actor-state.json") != "absent"
                # The actor store does not encode a Mac configuration owner.
                report["unattributed_root_entries"] += 1
            else:
                report["unattributed_root_entries"] += 1
    prior = [name for name, info in report["profiles"].items() if info["prior_state"]]
    if len(prior) > 1:
        report["decision"] = "multiple_predecessors_require_ownership_resolution"
    elif len(prior) == 1:
        name = prior[0]
        info = report["profiles"][name]
        if (info["database_present"] and info["device_identity_valid"] and info["transport_archive_present"]
                and not info["sandbox_sync_present"] and not info["sandbox_preferences_present"]
                and not (set(report["outgoing_batches"]) | set(report["sequence_files"])) - {name}):
            # Not proof that other historical installations never existed. A
            # reviewed backup and explicit ownership attestation remain required.
            report["decision"] = "single_observed_predecessor_requires_review"
            report["exclusive_owner"] = name
        else:
            report["decision"] = "incomplete_or_conflicting_predecessor"
    elif report["shared_sync_state"] == "absent":
        report["decision"] = "no_observed_predecessor"
    else:
        report["decision"] = "unattributed_legacy_state"
    return report


def snapshot_index(root):
    """Hash a quiescent, reviewed snapshot; never follow symlinks."""
    root = Path(root)
    if entry_kind(root) != "directory":
        raise MigrationBlocked("Snapshot root missing or invalid")
    records = []
    def walk(directory):
        for entry in sorted(directory.iterdir()):
            kind = entry_kind(entry)
            name = entry.relative_to(root).as_posix()
            if kind == "directory":
                records.append({"path": name, "kind": kind})
                walk(entry)
            elif kind == "file":
                data = stable_bytes(entry)
                records.append({"path": name, "kind": kind, "size_bytes": len(data),
                                "sha256": hashlib.sha256(data).hexdigest()})
            else:
                raise MigrationBlocked("Snapshot changed during inventory")
    walk(root)
    records.sort(key=lambda r: r["path"].encode("utf-8"))
    encoded = "".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n" for r in records).encode()
    return hashlib.sha256(encoded).hexdigest(), records


def stage_reviewed_snapshot(source, staging_parent, *, owner_report, approved_owner, approved_digest):
    """Stage a verified backup, not live storage. No destination is replaced.

    Caller must have reviewed the immutable backup and its ownership. The
    receipt is published last; an incomplete stage is never a valid handoff.
    No CLI invokes this on production. Actual cutover is separately authorized.
    """
    if (approved_owner not in PROFILES or owner_report.get("decision") != "single_observed_predecessor_requires_review"
            or owner_report.get("exclusive_owner") != approved_owner):
        raise MigrationBlocked("Exclusive predecessor ownership is not established")
    source, staging_parent = Path(source), Path(staging_parent)
    if entry_kind(staging_parent) != "directory":
        raise MigrationBlocked("Staging parent missing or invalid")
    if staging_parent.resolve().is_relative_to(source.resolve()) or source.resolve().is_relative_to(staging_parent.resolve()):
        raise MigrationBlocked("Snapshot and staging roots must be separate")
    digest, records = snapshot_index(source)
    if not records or digest != approved_digest:
        raise MigrationBlocked("Approved snapshot digest mismatch or empty snapshot")
    stage = Path(tempfile.mkdtemp(prefix="myram-migration-", dir=staging_parent))
    try:
        payload = stage / "payload"
        shutil.copytree(source, payload, symlinks=True)
        if snapshot_index(payload) != (digest, records) or snapshot_index(source) != (digest, records):
            raise MigrationBlocked("Snapshot changed or copy does not match")
        receipt = {"version": 1, "owner": approved_owner, "bundle_identifier": PROFILES[approved_owner][0],
                   "snapshot_sha256": digest, "entries": records}
        # Flush staged bytes before publishing the receipt. This is a verified
        # staging package, not a promise of power-loss-safe live installation.
        for record in records:
            if record["kind"] == "file":
                with (payload / record["path"]).open("rb") as f:
                    os.fsync(f.fileno())
        with (stage / "receipt.pending").open("x", encoding="utf-8") as f:
            json.dump(receipt, f, sort_keys=True, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.rename(stage / "receipt.pending", stage / "receipt.json")
        return stage
    except BaseException:
        shutil.rmtree(stage)
        raise


# The release is the sole continuation of the old shared store. The backup is
# never split or assigned to Debug, and its contents are never overwritten.
# Stage only from a quiescent, explicitly reviewed backup, not a live home.
RELEASE_MIGRATION_NAME = "MyRAMMigration"
MIGRATION_RECEIPT = ".myram-migration-receipt.json"
ADMISSION_MARKER = ".myram-sandbox-admission.json"


def stage_release_continuation(backup_home, staging_parent, *, approved_digest):
    """Produce the package Apple may copy into the Release sandbox at launch.

    backup_home mirrors the old Library and must remain offline/immutable.
    The complete historical shared root has exactly one successor (Release),
    not two inferred historical owners. Reject any non-Release outgoing batch.
    No live database, preference, or sandbox directory is modified here.
    """
    backup_home, staging_parent = Path(backup_home), Path(staging_parent)
    bundle, group = PROFILES["release"]
    if backup_home.resolve() == Path.home().resolve():
        raise MigrationBlocked("An offline backup is required, not the live home directory")
    report = inspect_legacy(backup_home)
    info = report["profiles"]["release"]
    if (not info["database_present"] or not info["device_identity_valid"]
            or not info["transport_archive_present"] or info["sandbox_sync_present"]
            or info["sandbox_preferences_present"] or set(report["outgoing_batches"]) - {"release"}):
        raise MigrationBlocked("Release continuation is not supported by the reviewed backup")
    if entry_kind(staging_parent) != "directory" or staging_parent.name != bundle:
        raise MigrationBlocked("Use the exact Release-specific staging parent")
    if staging_parent.resolve().is_relative_to(backup_home.resolve()) or backup_home.resolve().is_relative_to(staging_parent.resolve()):
        raise MigrationBlocked("Backup and staging roots must be separate")
    source = backup_home / "Library/Application Support/MyRAM"
    digest, entries = snapshot_index(source)
    if digest != approved_digest or not entries or any(e["path"].split("/")[0] in {MIGRATION_RECEIPT, MIGRATION_RECEIPT + ".pending", ADMISSION_MARKER} for e in entries):
        raise MigrationBlocked("Unapproved or reserved migration contents")
    prefs_path = backup_home / "Library/Preferences" / (bundle + ".plist")
    prefs_bytes = stable_bytes(prefs_path)
    prefs = plistlib.loads(prefs_bytes)
    if not uuid_value(prefs.get(DEVICE_KEY)) or not isinstance(prefs.get(PEER_KEY), bytes) or not prefs[PEER_KEY]:
        raise MigrationBlocked("Release identity changed during staging")
    if TRUST_KEY in prefs and not isinstance(prefs[TRUST_KEY], bytes):
        raise MigrationBlocked("Unrecognized trust archive format")
    store_support = backup_home / "Library/Group Containers" / group / "Library/Application Support"
    store_digest, store_entries = snapshot_index(store_support)
    # Bind only the database family; the widget snapshot may be refreshed by
    # the extension and is already stored in the same preserved app group.
    store_entries = [e for e in store_entries if e["path"].split("/")[0] in {
        "MyRAM_Main.store", "MyRAM_Main.store-wal", "MyRAM_Main.store-shm", ".MyRAM_Main_SUPPORT"}]
    destination = staging_parent / RELEASE_MIGRATION_NAME
    if entry_kind(destination) != "absent":
        raise MigrationBlocked("Release migration package already exists")
    # Claim the final name exclusively. The receipt is published last; an
    # interrupted package without a receipt cannot be admitted.
    destination.mkdir(mode=0o700, exist_ok=False)
    payload = destination
    try:
        shutil.copytree(source, payload, symlinks=True, dirs_exist_ok=True)
        if snapshot_index(payload) != (digest, entries) or snapshot_index(source) != (digest, entries):
            raise MigrationBlocked("Migration snapshot changed during copy")
        if (snapshot_index(store_support)[0] != store_digest or stable_bytes(prefs_path) != prefs_bytes
                or inspect_legacy(backup_home) != report):
            raise MigrationBlocked("Backup database or identity changed during staging")
        receipt = {
            "version": 1, "bundle_identifier": bundle,
            "device_id": uuid_value(prefs[DEVICE_KEY]),
            "peer_archive_sha256": hashlib.sha256(prefs[PEER_KEY]).hexdigest(),
            "trust_archive_sha256": hashlib.sha256(prefs[TRUST_KEY]).hexdigest() if isinstance(prefs.get(TRUST_KEY), bytes) else None,
            "entries": entries, "store_entries": store_entries,
        }
        for entry in entries:
            if entry["kind"] == "file":
                with (payload / entry["path"]).open("rb") as f:
                    os.fsync(f.fileno())
        with (payload / (MIGRATION_RECEIPT + ".pending")).open("x", encoding="utf-8") as f:
            json.dump(receipt, f, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.rename(payload / (MIGRATION_RECEIPT + ".pending"), payload / MIGRATION_RECEIPT)
        return destination
    except BaseException:
        shutil.rmtree(destination)
        raise


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="Prepare a reviewed Release migration package from an offline backup")
    parser.add_argument("backup_home", type=Path)
    parser.add_argument("staging_parent", type=Path)
    parser.add_argument("--approved-digest", required=True)
    args = parser.parse_args()
    print(stage_release_continuation(args.backup_home, args.staging_parent, approved_digest=args.approved_digest))
