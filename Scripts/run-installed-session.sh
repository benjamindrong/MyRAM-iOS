#!/bin/bash
set -eEuo pipefail

if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s EXISTING_IOS_SIMULATOR_UDID\n' "$0"
  exit 0
fi
[[ $# == 1 && "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]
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
    xcrun simctl shutdown "$device" || return 1 || return 1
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
xcodebuild -project MyRAM.xcodeproj -scheme MyRAM -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" -resultBundlePath "$run/raw/build.xcresult" -disableAutomaticPackageResolution -skipPackageUpdates CODE_SIGNING_ALLOWED=NO build-for-testing > "$run/raw/build.log" 2>&1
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
PYCONFIG
cp "$unit_config" "$run/raw/"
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
scenario_status=0
for scenario in testInstalledFolderRename testInstalledListDiagnostics testInstalledEditorDiagnostics \
  testInstalledKeyboardDismissal testInstalledOfflineWrite testInstalledOfflineRead \
  testInstalledFormattingOverflow testInstalledRenderedPreview; do
  xcodebuild test-without-building -xctestrun "$unit_config" -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO "-only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/$scenario" \
    -resultBundlePath "$run/raw/$scenario.xcresult" > "$run/raw/$scenario.log" 2>&1 || scenario_status=1
done
python3 -c 'import subprocess,sys; sys.exit(subprocess.run(sys.argv[1:],timeout=150).returncode)' \
  xcodebuild test-without-building -xctestrun "$unit_config" -destination "platform=iOS Simulator,id=$device" \
  -parallel-testing-enabled NO \
  -only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/testInstalledNotesListCreatesAndOpensNativeEditor \
  -only-testing:MyRAMTests/MarkdownPreviewUIKitHarnessTests/testNativeUndoSurvivesProductionResignationAndBothReconciliationPasses \
  -only-testing:MyRAMTests/MarkdownPreviewIntegrationTests \
  -only-testing:MyRAMTests/MarkdownPreviewParserTests \
  -resultBundlePath "$run/raw/test.xcresult" > "$run/raw/test.log" 2>&1
xcrun xcresulttool get test-results summary --path "$run/raw/test.xcresult" > "$run/raw/test-summary.json"
jq -e '.result == "Passed" and .passedTests > 1 and .failedTests == 0 and .passedTests == .totalTestCount' "$run/raw/test-summary.json"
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

exit "$scenario_status"
