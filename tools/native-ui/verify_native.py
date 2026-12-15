"""MyRAM's versioned installed-editor acceptance selection and receipt check."""
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

REVISION = "10dd1d32ba48b2e95b214297521397fc39f4fe14"
SOURCE = REVISION + ":tools/native-ui/verify_native.py"
REPO = Path(__file__).resolve().parents[2]
PLATFORMS = ("mac", "iphone", "ipad")
POLICY_VERSION = 1
# These paths affect publication/verification tooling, not installed editor
# behavior. Changes to actual runners, packaging and app code are not exempt.
TOOLING = {
    "Scripts/pre-push", "Scripts/verify.py", "tools/native-ui/verify_native.py",
    "Scripts/tests/test_pre_push.py", "Scripts/tests/test_native_verifier.py",
    "Scripts/tests/test_native_acceptance.py", "tools/native-ui/reviewed-impact-v1.json",
}
# Evidence reuse is stricter than applicability: changes to a verification
# dispatcher or its contract are not automatically equivalent.
REUSE_ONLY = {"Scripts/pre-push", "Scripts/tests/test_pre_push.py"}


def documentation(path):
    return path in ("README.md", "Scripts/README.md", "LICENSE") or (
        path.startswith("docs/") and path.endswith(".md"))


def classify(path):
    if documentation(path) or path in TOOLING:
        return (), "publication, verification tooling or documentation only"
    if path.startswith(("MyRAM/Mac/MacEditor", "MyRAM/Mac/MacMarkdownPreview")) or path in {
        "MyRAM/Mac/MacNoteEditorView.swift", "MyRAM/Mac/MacNoteViewZoom.swift",
        "MyRAM/Mac/MacTextViewRepresentable.swift", "Scripts/run-mac-editor-verification.sh",
        "Scripts/run-mac-editor-verification-worker.sh",
    }:
        return ("mac",), "installed native Mac editor scenario"
    if path.startswith("MyRAM/Views/Editor/") or path in {
        "MyRAM/Views/NoteDetailView.swift", "MyRAM/Views/NoteEditorView.swift",
        "Scripts/run-installed-editor-verification.sh", "Scripts/run-installed-session.sh",
        "MyRAM.xcodeproj/xcshareddata/xcschemes/MyRAMInstalledEditor.xcscheme",
    }:
        return ("iphone", "ipad"), "installed iOS editor scenario"
    if path.startswith(("MyRAM/Markdown/", "MyRAM/Sync/EditorApplication/")):
        return PLATFORMS, "shared installed editor scenario"
    # In particular, packaging, migration, synchronization and unknown changes
    # require scoped impact review; an editor screenshot is not proof of them.
    return None, "unclassified impact; resolve applicable acceptance in the versioned contract"


def selection(paths, reviewed=None):
    reviewed = reviewed or {}
    rows = []
    for path in sorted(set(paths)):
        platforms, reason = classify(path)
        if platforms is None and path in reviewed:
            decision = reviewed[path]
            rows.append(dict(path=path, platforms=(), status="not_applicable",
                             reason=decision["reason"], review=decision))
        else:
            rows.append(dict(path=path, platforms=platforms, reason=reason,
                             status="outstanding" if platforms is None else
                             "required" if platforms else "not_applicable"))
    return rows


def selected(rows):
    return [p for p in PLATFORMS if any(p in (row["platforms"] or ()) for row in rows)]


def git(repo, *args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=repo)


def paths_between(repo, source, head):
    return [p.decode("utf-8", "surrogateescape") for p in git(
        repo, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", source, head, "--"
    ).split(b"\0") if p]


REVIEW_PATH = "tools/native-ui/reviewed-impact-v1.json"


def tree_entry(repo, revision, path):
    data = git(repo, "ls-tree", "-z", revision, "--", ":(literal)" + path)
    if not data:
        return None
    entry, name = data.removesuffix(b"\0").split(b"\t", 1)
    if name.decode("utf-8", "surrogateescape") != path:
        raise ValueError("Unexpected reviewed tree entry")
    return entry.decode("ascii")


def reviewed_impacts(repo, base, head, paths):
    """Bind a reviewed non-editor decision to the entire exact behavioral diff.

    A changed source/test/build input invalidates the decision. A review cannot
    override a classified native editor requirement or mark evidence passed.
    """
    unknown = {path for path in paths if classify(path)[0] is None}
    if not unknown:
        return {}
    entry = tree_entry(repo, head, REVIEW_PATH)
    if entry is None:
        return {}
    if not re.fullmatch(r"100644 blob [0-9a-f]{40}", entry):
        raise ValueError("Reviewed impact must be a regular committed JSON blob")
    document = json.loads(git(repo, "cat-file", "blob", entry.split()[-1]))
    if (not isinstance(document, dict) or set(document) != {"schema", "reviews"}
            or document["schema"] != "myram.installed-editor-reviewed-impact.v1"
            or not isinstance(document["reviews"], list)):
        raise ValueError("Invalid reviewed-impact contract")
    scope = {p for p in paths if classify(p)[0] != ()}
    actual = {p: (tree_entry(repo, base, p), tree_entry(repo, head, p)) for p in scope}
    matches = []
    for review in document["reviews"]:
        if (not isinstance(review, dict) or set(review) != {"target", "source", "changes"}
                or not oid(review["target"]) or not isinstance(review["source"], str)
                or not review["source"].strip() or not isinstance(review["changes"], list)):
            raise ValueError("Invalid reviewed-impact record")
        decisions = {}
        for change in review["changes"]:
            if (not isinstance(change, dict) or set(change) != {"path", "before", "after", "reason"}
                    or not isinstance(change["path"], str) or not change["path"]
                    or change["path"] in decisions or not isinstance(change["reason"], str)
                    or not change["reason"].strip()
                    or change["before"] == change["after"]
                    or any(v is not None and (not isinstance(v, str)
                        or not re.fullmatch(r"100(?:644|755) blob [0-9a-f]{40}", v))
                           for v in (change["before"], change["after"]))):
                raise ValueError("Invalid reviewed-impact change")
            decisions[change["path"]] = change
        if (review["target"] == base and set(decisions) == scope
                and all(actual[p] == (d["before"], d["after"]) for p, d in decisions.items())):
            matches.append({p: dict(decisions[p], source=review["source"], target=base,
                                    contract_blob=entry.split()[-1]) for p in unknown})
    if len(matches) > 1:
        raise ValueError("Ambiguous reviewed-impact decisions")
    return matches[0] if matches else {}


def oid(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{40}", value) is not None


def commit(repo, value):
    return oid(value) and git(repo, "cat-file", "-t", value).strip() == b"commit"


def load_gate():
    blob = subprocess.check_output(["git", "-C", "/Users/Shared/Dev/Runline", "show", SOURCE])
    module = {"__name__": "native_gate"}
    exec(compile(blob, SOURCE, "exec"), module)
    return module


def canonical_file(path, root):
    # No evidence symlink may redirect a read outside its canonical run.
    relative = path.relative_to(root)
    return path.is_file() and all(not (root / p).is_symlink()
                                  for p in (relative, *relative.parents))


def receipt_for(repo, parent, head, platform, module):
    if not parent.is_dir() or parent.is_symlink():
        return None
    for marker in sorted(parent.glob("native-pass-*/manifests/run.json"), reverse=True):
        try:
            if not canonical_file(marker, parent):
                continue
            raw = marker.read_bytes()
            receipt = json.loads(raw)
            source, device = receipt["candidate"], receipt["device"]
            if (receipt["project"], receipt["platform"], receipt["status"]) != (
                    "MyRAM", platform, "passed"):
                continue
            if (platform == "mac" and device is not None) or (
                    platform != "mac" and (not isinstance(device, str) or
                    not re.fullmatch(r"[0-9A-Fa-f-]{36}", device))):
                continue
            if not commit(repo, source):
                continue
            changed = paths_between(repo, source, head)
            if not all(documentation(p) or p in REUSE_ONLY for p in changed):
                continue
            key = module["receipt_key"](source, platform, device)
            if not marker.parent.parent.name.startswith(key + "-"):
                continue
            name = receipt["run"]
            if not isinstance(name, str) or Path(name).name != name or name in ("", ".", ".."):
                continue
            run = parent / name
            if not run.is_dir() or run.is_symlink() or run.resolve().parent != parent.resolve():
                continue
            if (run / "manifests/retention.log").exists():
                continue  # MyRAM's installed-editor receipts have no Android retention redirect.
            ledger = run / "manifests" / ("ownership.json" if device else "host-ownership.json")
            images = sorted((run / "raw").rglob("*.png"))
            if not all(canonical_file(p, parent) for p in [ledger, *images]):
                continue
            if receipt["hashes"] != module["proof"](run, source, device):
                continue
            return dict(source_candidate=source, device=device, receipt=str(marker),
                        receipt_sha256=hashlib.sha256(raw).hexdigest(), run=name,
                        unchanged_input_exceptions=changed, artifact_hashes=receipt["hashes"])
        except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.CalledProcessError):
            # Invalid/stale evidence never counts; another independently valid receipt may.
            continue
    return None


def inspect(repo, authority, target, head, loader=load_gate):
    if not commit(repo, target) or not commit(repo, head):
        raise ValueError("Use exact existing target and candidate commit SHAs")
    base = git(repo, "merge-base", target, head).decode().strip()
    if base != target:
        raise ValueError("Integrate the exact merge/release target before acceptance review")
    if base == head:
        raise ValueError("Candidate has no independent scope against target")
    paths = paths_between(repo, base, head)
    rows = selection(paths, reviewed_impacts(repo, base, head, paths))
    if not rows:
        raise ValueError("Empty candidate scope")
    required = selected(rows)
    parent = authority / "MyRAM" / "UI-Automation"
    if authority.name != "Evidence" or not authority.is_dir() or parent.parent.is_symlink():
        raise ValueError("Canonical Evidence authority required")
    module = loader() if required else None
    requirements = []
    for platform in PLATFORMS:
        if platform not in required:
            requirements.append(dict(platform=platform, status="not_applicable",
                                     reason="no classified installed-editor impact"))
            continue
        evidence = receipt_for(repo, parent, head, platform, module)
        requirements.append(dict(platform=platform, status="satisfied" if evidence else "outstanding",
                                 reason="candidate-bound installed-editor receipt",
                                 evidence=evidence))
    ready = not any(row["status"] == "outstanding" for row in rows + requirements)
    return dict(schema="myram.installed-editor-acceptance", version=POLICY_VERSION,
                repository="benjamindrong/MyRAM-iOS", target=target, base=base, candidate=head,
                verifier_revision=REVISION, selection=rows, requirements=requirements,
                status="passed" if ready else "outstanding")


def bind_native_policy(module, repo):
    """Use the pinned runner for execution/publication, not a second reuse policy."""
    native_verify = module["verify"]

    def has_receipt(project, head, platform, parent, device):
        if project != "MyRAM":
            raise ValueError("Unexpected native verification project")
        # The installed-editor requirement is platform-scoped; a selected
        # simulator is an execution input only when new evidence is needed.
        evidence = receipt_for(repo, parent, head, platform, module)
        if evidence is None:
            return False
        print("NATIVE_UI_VERIFIED", project, head, platform,
              evidence["source_candidate"], evidence["receipt"], flush=True)
        return True

    def verify(project, head, platform, parent, device, env):
        native_verify(project, head, platform, parent, device, env)
        # A newly published receipt must satisfy the same review contract.
        if not has_receipt(project, head, platform, parent, device):
            raise ValueError("Native execution did not publish an admissible receipt")

    module["select"] = lambda project, paths: selected(selection(paths))
    module["has_receipt"] = has_receipt
    # receipt_for already compares the complete input trees. Do not follow
    # the legacy runner's independently defined parent-reuse exceptions.
    module["equivalent_parent"] = lambda project, head: None
    module["verify"] = verify


def run():
    args = sys.argv[1:]
    if "--plan-push" in args:
        if args != ["--plan-push"]:
            raise SystemExit("Push checks do not accept native selectors")
        raise SystemExit(subprocess.run(["sh", "Scripts/pre-push"], cwd=REPO).returncode)
    if args and args[0] == "--check-acceptance":
        if len(args) != 4:
            raise SystemExit("Expected --check-acceptance TARGET CANDIDATE EVIDENCE")
        result = inspect(REPO, Path(args[3]), args[1], args[2])
        print(json.dumps(result, sort_keys=True))
        raise SystemExit(0 if result["status"] == "passed" else 1)
    module = load_gate()
    # The same policy drives the existing explicit native execution. Unknown
    # paths remain outstanding at review, rather than launching arbitrary UI.
    bind_native_policy(module, REPO)
    module["main"]("MyRAM")


if __name__ == "__main__":
    run()
