#!/bin/bash
set -eEuo pipefail

if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s EXISTING_IOS_SIMULATOR_UDID\n' "$0"
  exit 0
fi
[[ $# == 1 && "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]
# Bash can read a long file incrementally. Execute the complete immutable Git blob.
if [[ "$0" != myram-installed-worker ]]; then
  revision=$(jq -er .candidate "$NATIVE_UI_RUN/manifests/ownership.json")
  [[ "$revision" =~ ^[0-9a-f]{40}$ && "$(git rev-parse HEAD)" == "$revision" ]]
  worker=$(git show "$revision:Scripts/run-installed-session.sh")
  exec /bin/bash -c "$worker" myram-installed-worker "$1"
fi
device=$1
source_root=$(git rev-parse --show-toplevel)
candidate=$(git rev-parse HEAD)
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
parent=/Users/Shared/Dev/Evidence/MyRAM/UI-Automation
[ "$(realpath "$parent")" = /Volumes/DevArchive/Evidence/MyRAM/UI-Automation ]
diskutil info -plist /Volumes/DevArchive | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); assert d["VolumeUUID"]=="0A0B33E2-61C1-4767-8FA3-9124DF44B70B" and d["MountPoint"]=="/Volumes/DevArchive" and not d["Internal"] and d["Writable"]'
run=${NATIVE_UI_RUN:?Missing registered simulator ownership}
work=${NATIVE_UI_WORK:?Missing registered scratch ownership}
owner=${NATIVE_UI_OWNER:?Missing owner token}
bundle=${NATIVE_UI_BUNDLE:?Missing scoped bundle identity}
[[ "$(realpath "$run")" == "/Volumes/DevArchive/Evidence/MyRAM/UI-Automation/${run##*/}" ]]
[[ "$(jq -r .token "$run/manifests/ownership.json")" == "$owner" ]]
[[ "$(jq -r .candidate "$run/manifests/ownership.json")" == "$candidate" ]]
[[ "$(jq -r .device "$run/manifests/ownership.json")" == "$device" ]]
[[ "$(jq -r .work "$run/manifests/ownership.json")" == "$work" ]]
[[ "$(jq -r .bundle "$run/manifests/ownership.json")" == "$bundle" ]]
[[ "$(cat "$work/.verification-owner")" == "$owner" ]]
printf '%s\n' "$candidate" > "$run/manifests/candidate-sha.txt"
printf '%s\n' "$work" > "$run/manifests/disposable-path.txt"
initial=$(cat "$run/raw/device-initial.json")
owned_boot=false
owned_app=false
cleanup() {
  local verdict=$?
  set +e
  cd "$source_root" || return 1
  if [[ "$owned_app" == true ]]; then
    local installed
    if installed=$(xcrun simctl get_app_container "$device" "$bundle" app 2>"$work/container-probe.log"); then
      [[ "$(identity "$installed")" == "$(cat "$run/manifests/build-identity.sha256")" ]] || return 1
      xcrun simctl uninstall "$device" "$bundle" || return 1
    fi
    if xcrun simctl get_app_container "$device" "$bundle" app > "$work/absence-probe.log" 2>&1; then return 1; fi
    grep -q 'NSPOSIXErrorDomain, code=2' "$work/absence-probe.log" || return 1
  fi
  if [[ "$owned_boot" == true ]]; then
    xcrun simctl shutdown "$device" || return 1
  fi
  if lsof -nP +D "$work" 2>/dev/null | awk 'NR>1 && $4!="cwd" {active=1} END{exit !active}'; then
    return 1
  fi
  python3 "$source_root/Scripts/retire-verification-worktree.py" "$work" "$run" "$candidate" || return 1
  rm -r "$work" || return 1
  printf '%s\n' 'Disposable installation removed and original simulator state restored.'
  return "$verdict"
}
trap 'cleanup > "$run/raw/cleanup.log" 2>&1' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git clone --quiet --shared --no-checkout "$source_root" "$work/repository"
git -C "$work/repository" worktree add --quiet --detach "$work/source" "$candidate"
cd "$work/source"
if [[ "$(jq -r .state <<< "$initial")" == Shutdown ]]; then
  : > "$run/manifests/boot-intent"
  xcrun simctl boot "$device"
  owned_boot=true
  xcrun simctl bootstatus "$device" -b > "$run/raw/boot.log" 2>&1
fi
scope="${owner:0:8}"
dependency=/Users/Shared/Dev/NearbySyncCore
dependency_sha=4ab9eb91e6390947a7a2e9a4c2ec74012b4bc0e2
[[ "$(git -C "$dependency" rev-parse HEAD)" == "$dependency_sha" ]]
[[ -z "$(git -C "$dependency" status --porcelain --untracked-files=all)" ]]
ln -s "$dependency" "$work/NearbySyncCore"
printf '%s\n' "$dependency_sha" > "$run/manifests/dependency-sha.txt"
python3 Scripts/configure-myram-verification.py --root "$work/source" --profile automated --simulator-scope "$scope" \
  --manifest-output "$run/manifests/verification-identity.json" > "$run/raw/configuration.log" 2>&1
git diff --binary > "$run/raw/identity-overlay.patch"
derived="$work/derived"
xcodebuild -project MyRAM.xcodeproj -scheme MyRAM -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" -resultBundlePath "$run/raw/build.xcresult" -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO 'OTHER_SWIFT_FLAGS=$(inherited) -D MYRAM_INSTALLED_VERIFICATION' build-for-testing > "$run/raw/build.log" 2>&1
app="$derived/Build/Products/Debug-iphonesimulator/MyRAM.app"
products="$derived/Build/Products"
unit_config="$products/OwnedEditorOnly.xctestrun"
python3 - "$products" "$unit_config" "$bundle" <<'PYCONFIG'
import plistlib, sys
from pathlib import Path
products, destination = map(Path, sys.argv[1:3])
configs = [plistlib.loads(path.read_bytes()) for path in products.glob('MyRAM_*.xctestrun')]
matches = [config for config in configs if config.get('MyRAMTests', {}).get('TestHostBundleIdentifier') == sys.argv[3]]
assert len(matches) == 1
data = matches[0]
unit = data['MyRAMTests']
assert not unit.get('IsUITestBundle', False)
assert not any('Runner.app' in path or 'MyRAMUITests' in path for path in unit['DependentProductPaths'])
destination.write_bytes(plistlib.dumps({'MyRAMTests': unit, '__xctestrun_metadata__': data['__xctestrun_metadata__']}))
for store in ("offline", "captured"):
    unit.setdefault("EnvironmentVariables", {})["MYRAM_INSTALLED_STORE"] = store
    (products / (store + ".xctestrun")).write_bytes(plistlib.dumps({
        "MyRAMTests": unit, "__xctestrun_metadata__": data["__xctestrun_metadata__"]
    }))
PYCONFIG
cp "$unit_config" "$products/offline.xctestrun" "$products/captured.xctestrun" "$run/raw/"
if xcrun simctl get_app_container "$device" "$bundle" app > "$run/raw/preinstall.log" 2>&1; then exit 1; fi
rg -qi 'No such file or directory' "$run/raw/preinstall.log"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" = "$bundle" ]
identity() {
  (cd "$1" && shasum -a 256 Info.plist MyRAM PlugIns/MyRAMTests.xctest/MyRAMTests)
}
identity "$app" > "$run/manifests/build-identity.sha256"
owned_app=true
xcrun simctl install "$device" "$app"
installed=$(xcrun simctl get_app_container "$device" "$bundle" app)
identity "$installed" > "$run/manifests/installed-identity.sha256"
cmp -s "$run/manifests/build-identity.sha256" "$run/manifests/installed-identity.sha256"
# Stage only an exclusively-created fixture in this run's verified disposable container.
journal_fixture() {
  local container
  container=$(xcrun simctl get_app_container "$device" "$bundle" data) || return 1
  python3 - "$container" "$device" "$bundle" "$1" "$run/manifests/verification-identity.json" <<'PYJOURNAL'
from pathlib import Path
import sys, plistlib
import json
container, device, bundle, mode, identity = sys.argv[1:]
root = Path(container).resolve(strict=True)
expected = Path.home() / "Library/Developer/CoreSimulator/Devices" / device / "data/Containers/Data/Application"
assert root.parent == expected.resolve(strict=True)
metadata = plistlib.loads((root / ".com.apple.mobile_container_manager.metadata.plist").read_bytes())
assert metadata["MCMMetadataIdentifier"] == bundle
storage = json.loads(Path(identity).read_bytes())["storage"]["verification_root"]
assert storage and Path(storage).name == storage and storage not in (".", "..", "MyRAM")
directory = root / "Library/Application Support" / storage
assert directory.resolve() == directory
if mode == "captured":
    import hashlib, sqlite3
    source = Path("/Users/Shared/Dev/Evidence/MyRAM/MYR-238/MYR238-ColdCapture-20261031T173436040581Z-16437")
    assert source.resolve(strict=True) == Path("/Volumes/DevArchive/Evidence") / source.relative_to("/Users/Shared/Dev/Evidence")
    index = (source / "raw/group-file-index.json").read_bytes()
    assert hashlib.sha256(index).hexdigest() == "167697597fe08806887db8055e3de0a9c80d6d89ca5a2a72d1477cdb4ce8feba"
    entries = {item["path"]: item for item in json.loads(index)}
    for suffix in ("", "-wal", "-shm"):
        name = "Library/Application Support/MyRAM_Main.store" + suffix
        original = source / "raw/group-container" / name
        assert not original.is_symlink()
        data = original.read_bytes()
        assert hashlib.sha256(data).hexdigest() == entries[name]["sha256"]
        with (directory.parent / ("captured.store" + suffix)).open("xb") as output:
            output.write(data)
    with sqlite3.connect((directory.parent / "captured.store").as_uri() + "?mode=ro", uri=True) as db:
        assert db.execute("pragma quick_check").fetchall() == [("ok",)]
        count = db.execute("select count(*) from ZNOTE").fetchone()[0]
        assert count == 23, count
    print("Verified sealed store family and 23 notes on disposable copy")
    sys.exit(0)
journal = directory / "pending-sync-recovery-journal.json"
payload = b'{"syntheticInterruptedJournal":true}'
if mode == "stage":
    directory.mkdir(parents=True, exist_ok=True)
    with journal.open("xb") as stream:
        stream.write(payload)
else:
    assert not journal.is_symlink() and journal.read_bytes() == payload
    if mode == "recover":
        journal.unlink()
print(mode, "verified isolated journal")
PYJOURNAL
}
focus=${MYRAM_INSTALLED_FOCUS:-all}
case "$focus" in
  all|controls|inline) printf '%s\n' "$focus" > "$run/manifests/test-scope.txt" ;;
  *) exit 2 ;;
esac
scenario_status=0
captured_ready=false
for scenario in testInstalledInlineHeadingAndList testInstalledInlineTable \
  testInstalledAccessibleFormatting testInstalledKeyboardDismissal testInstalledOfflineWrite testInstalledOfflineRead testInstalledOfflineRecovered \
  testInstalledHeadingAndList testInstalledNestedList testInstalledPreviewSearchAndSelection testInstalledRapidToggle \
  testInstalledNewNoteAndTitles testInstalledFolderRename testInstalledListDiagnostics testInstalledEditorDiagnostics \
  testInstalledFormattingOverflow testInstalledRenderedPreview testInstalledCapturedWrite testInstalledCapturedRead; do
  if [[ "$focus" == inline && "$scenario" != testInstalledInline* ]]; then continue; fi
  if [[ "$focus" == controls ]]; then
    case "$scenario" in testInstalledKeyboardDismissal|testInstalledRapidToggle) continue ;; esac
  fi
  config="$unit_config"
  if [[ "$scenario" == testInstalledOffline* ]]; then config="$products/offline.xctestrun"; fi
  if [[ "$scenario" == testInstalledCaptured* ]]; then config="$products/captured.xctestrun"; fi
  case "$scenario" in
    testInstalledCapturedWrite)
      installed=$(xcrun simctl get_app_container "$device" "$bundle" app)
      [[ "$(identity "$installed")" == "$(cat "$run/manifests/build-identity.sha256")" ]]
      [[ "$(/usr/libexec/PlistBuddy -c 'Print :MyRAMVerificationOfflineRestore' "$installed/Info.plist")" == true ]]
      if journal_fixture captured >> "$run/raw/journal.log"; then
        captured_ready=true
      else
        scenario_status=1
        continue
      fi ;;
    testInstalledCapturedRead) [[ "$captured_ready" == true ]] || continue ;;
    testInstalledOfflineWrite) journal_fixture stage >> "$run/raw/journal.log" ;;
    testInstalledOfflineRead) journal_fixture check >> "$run/raw/journal.log" ;;
    testInstalledOfflineRecovered) journal_fixture recover >> "$run/raw/journal.log" ;;
  esac
  python3 - "$device" "$bundle" "$scenario" "$config" "$run/raw" > "$run/raw/$scenario.log" 2>&1 <<'PYCASE' || scenario_status=1
import subprocess, sys, time
from pathlib import Path
device, bundle, scenario, config, output = sys.argv[1:]
command = ["xcodebuild", "test-without-building", "-xctestrun", config,
           "-destination", "platform=iOS Simulator,id=" + device, "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
           "-only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/" + scenario,
           "-resultBundlePath", output + "/" + scenario + ".xcresult"]
def simctl(action, *args):
    return subprocess.check_output(["xcrun", "simctl", action, device, bundle, *args],
                                   text=True, timeout=20).strip()
def lifecycle_marker():
    # Xcode can move the app's data container when it reinstalls the host.
    # Always resolve the current installation by simulator and scoped bundle.
    container = Path(simctl("get_app_container", "data"))
    marker = container / "Library/Application Support/editor-backgrounded"
    if not container.is_absolute() or marker.resolve() != marker:
        raise ValueError("Unexpected lifecycle marker path")
    return marker
marker = None
if scenario in ("testInstalledOfflineWrite", "testInstalledCapturedWrite"):
    marker = lifecycle_marker()
    if marker.exists() or marker.is_symlink():
        raise ValueError("Stale lifecycle marker")
deadline = time.monotonic() + 180
with subprocess.Popen(command) as test:
    try:
        while marker and test.poll() is None and time.monotonic() < deadline:
            try:
                marker = lifecycle_marker()
            except subprocess.CalledProcessError:
                # During a reinstall there may be no current registration.
                if test.poll() is not None:
                    break
                continue
            if marker.is_file() and not marker.is_symlink():
                pid = marker.read_text()
                if pid:
                    if not pid.isdecimal() or simctl("launch") != bundle + ": " + pid:
                        raise ValueError("Did not reactivate the original editor process")
                    print("Reactivated background editor process", pid, flush=True)
                    break
            try:
                test.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                pass
        sys.exit(test.wait(timeout=max(0, deadline - time.monotonic())))
    finally:
        if test.poll() is None:
            test.kill()
PYCASE
  if ! xcrun xcresulttool get test-results tests --path "$run/raw/$scenario.xcresult" > "$run/raw/$scenario.json" ||
     ! jq -e --arg name "$scenario()" '[.. | objects | select(.nodeType? == "Test Case")] |
       length == 1 and .[0].name == $name and .[0].result == "Passed"' "$run/raw/$scenario.json" >/dev/null; then
    scenario_status=1
  fi
done
if [[ "$focus" == inline ]]; then exit "$scenario_status"; fi
if [[ "$focus" == all ]]; then
python3 -c 'import subprocess,sys; sys.exit(subprocess.run(sys.argv[1:],timeout=150).returncode)' \
  xcodebuild test-without-building -xctestrun "$unit_config" -destination "platform=iOS Simulator,id=$device" \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/testInstalledNotesListCreatesAndOpensNativeEditor \
  -only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/testNativeUndoSurvivesProductionResignationAndBothReconciliationPasses \
  -only-testing:MyRAMTests/MarkdownPreviewIntegrationTests \
  -only-testing:MyRAMTests/MarkdownPreviewParserTests \
  -resultBundlePath "$run/raw/test.xcresult" > "$run/raw/test.log" 2>&1
xcrun xcresulttool get test-results summary --path "$run/raw/test.xcresult" > "$run/raw/test-summary.json"
jq -e '.result == "Passed" and .passedTests == 34 and .failedTests == 0 and .passedTests == .totalTestCount' "$run/raw/test-summary.json"
xcrun xcresulttool get test-results tests --path "$run/raw/test.xcresult" > "$run/raw/test-tree.json"
for selector in testInstalledNotesListCreatesAndOpensNativeEditor \
  testNativeUndoSurvivesProductionResignationAndBothReconciliationPasses \
  testModeAfterSelectionChangeDifferentIDResetsToEdit testSearchInteractionPolicyHidesInPreview \
  testTableProjectsAsOneOrderedStructuredBlockWithInlineSemantics testNestedUnorderedListInsideOrderedListUsesUnorderedStyle; do
  grep -Fq "$selector" "$run/raw/test-tree.json"
done
xcrun xcresulttool export attachments --path "$run/raw/test.xcresult" --output-path "$run/raw/attachments" > "$run/raw/attachment-export.log" 2>&1
attachments=("$run/raw/attachments/"*.png)
[[ "${#attachments[@]}" == 2 ]]
for image in "${attachments[@]}"; do
  sips -g pixelHeight "$image" | grep -Eq 'pixelHeight: [1-9][0-9]*'
done
! cmp -s "${attachments[0]}" "${attachments[1]}"
(cd "$run" && shasum -a 256 raw/attachments/* > manifests/PNG-SHA256SUMS && shasum -a 256 -c manifests/PNG-SHA256SUMS)
fi

python3 - "$run/raw" <<'PYPROCESSES'
import json, re, sys
from pathlib import Path
raw = Path(sys.argv[1])
results = {}
for phase in ("OfflineWrite", "OfflineRead", "OfflineRecovered", "CapturedWrite", "CapturedRead"):
    log = (raw / ("testInstalled" + phase + ".log")).read_text()
    matches = re.findall(r"^Offline (?:write|read) process (\d+)$", log, re.MULTILINE)
    if len(matches) != 1:
        raise ValueError("Missing unique process record for " + phase)
    if phase.endswith("Write") and "Reactivated background editor process " + matches[0] not in log:
        raise ValueError("Missing same-process foreground acceptance")
    results[phase] = int(matches[0])
if len(set(results.values())) != len(results):
    raise ValueError("Relaunch did not produce distinct app processes")
(raw / "relaunch.json").write_text(json.dumps(results, indent=2) + "\n")
PYPROCESSES
exit "$scenario_status"
