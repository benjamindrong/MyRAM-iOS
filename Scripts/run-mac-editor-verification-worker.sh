#!/bin/bash
set -eEuo pipefail
read -r -u "${NATIVE_UI_START_FD:?Missing ownership coordinator pipe}" admission
[[ "$admission" == start ]] || exit 1

if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s\n' "$0"
  exit 0
fi
[[ $# == 0 ]] || exit 1
source_root=$(git rev-parse --show-toplevel)
candidate=$(git rev-parse HEAD)
[[ -z "$(git status --porcelain --untracked-files=all)" ]] || exit 1
parent=/Users/Shared/Dev/Evidence/MyRAM/UI-Automation
[ "$(realpath "$parent")" = /Volumes/DevArchive/Evidence/MyRAM/UI-Automation ]
diskutil info -plist /Volumes/DevArchive | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); assert d["VolumeUUID"]=="0A0B33E2-61C1-4767-8FA3-9124DF44B70B" and d["MountPoint"]=="/Volumes/DevArchive" and not d["Internal"] and d["Writable"]'
run=${NATIVE_UI_RUN:?Missing durable run}
work=${NATIVE_UI_WORK:?Missing scoped workspace}
token=${NATIVE_UI_OWNER:?Missing run owner}
[[ "$(realpath "$run")" == "/Volumes/DevArchive/Evidence/MyRAM/UI-Automation/${run##*/}" ]] || exit 1
[[ "$(cat "$work/.verification-owner")" == "$token" ]] || exit 1
printf '%s\n' "$candidate" > "$run/manifests/candidate-sha.txt"
cleanup() {
  local verdict=$?
  cd "$source_root" || return 1
  if lsof -nP +D "$work" 2>/dev/null | awk 'NR>1 && $4!="cwd" {active=1} END{exit !active}'; then
    return 1
  fi
  python3 "$source_root/Scripts/retire-verification-worktree.py" "$work" "$run" "$candidate" || return 1
  rm -r "$work" || return 1
  printf '%s\n' 'Hosted Mac process exited and disposable build and checkout removed.' |
    tee "$run/manifests/cleanup.txt"
  return "$verdict"
}
trap 'cleanup > "$run/raw/cleanup.log" 2>&1' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git clone --quiet --shared --no-checkout "$source_root" "$work/repository"
git -C "$work/repository" worktree add --quiet --detach "$work/source" "$candidate"
cd "$work/source"
bundle=com.northsignalstudio.myram.mac.automated.verification
dependency=/Users/Shared/Dev/NearbySyncCore
dependency_sha=4ab9eb91e6390947a7a2e9a4c2ec74012b4bc0e2
[[ "$(git -C "$dependency" rev-parse HEAD)" == "$dependency_sha" ]] || exit 1
[[ -z "$(git -C "$dependency" status --porcelain --untracked-files=all)" ]] || exit 1
ln -s "$dependency" "$work/NearbySyncCore"
printf '%s\n' "$dependency_sha" > "$run/manifests/dependency-sha.txt"
python3 Scripts/configure-myram-verification.py --root "$work/source" --profile automated \
  --manifest-output "$run/manifests/verification-identity.json" > "$run/raw/configuration.log" 2>&1
git diff --binary > "$run/raw/identity-overlay.patch"
derived="$work/derived"
build=(xcodebuild -project MyRAM.xcodeproj -scheme MyRAMMac -destination 'platform=macOS'
       -derivedDataPath "$derived" -disableAutomaticPackageResolution -skipPackageUpdates
       -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES)
"${build[@]}" -allowProvisioningUpdates -resultBundlePath "$run/raw/build.xcresult" build-for-testing > "$run/raw/build.log" 2>&1
app="$derived/Build/Products/Debug/MyRAMMac.app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "$bundle" ]] || exit 1
# Verify the signed host, not just the build settings, before launching XCTest.
codesign --verify --deep --strict --verbose=2 "$app" 2> "$run/raw/host-signature.log"
codesign -d --entitlements - --xml "$app" > "$run/raw/host-entitlements.plist"
plutil -extract 'com\.apple\.security\.app-sandbox' raw -expect bool "$run/raw/host-entitlements.plist" | grep -qx true
(cd "$app/Contents" && shasum -a 256 Info.plist MacOS/MyRAMMac) > "$run/manifests/build-identity.sha256"
python3 -c 'import subprocess,sys; sys.exit(subprocess.run(sys.argv[1:],timeout=100).returncode)' \
  "${build[@]}" -resultBundlePath "$run/raw/test.xcresult" \
  -only-testing:MyRAMMacTests/MacMarkdownPreviewIntegrationTests/testInstalledSidebarCreatesAndOpensNativeEditor \
  test-without-building > "$run/raw/test.log" 2>&1
xcrun xcresulttool get test-results summary --path "$run/raw/test.xcresult" > "$run/raw/test-summary.json"
jq -e '.passedTests == 1 and .failedTests == 0 and .totalTestCount == 1' "$run/raw/test-summary.json"
xcrun xcresulttool export attachments --path "$run/raw/test.xcresult" --output-path "$run/raw/attachments" > "$run/raw/attachment-export.log" 2>&1
attachments=("$run/raw/attachments/"*.png)
[[ "${#attachments[@]}" == 2 ]] || exit 1
for image in "${attachments[@]}"; do
  sips -g pixelHeight "$image" | grep -Eq 'pixelHeight: [1-9][0-9]*'
done
if cmp -s "${attachments[0]}" "${attachments[1]}"; then
  echo "Expected distinct sidebar and editor captures." >&2
  exit 1
else
  [ "$?" -eq 1 ] || exit 1
fi
(cd "$run" && shasum -a 256 raw/attachments/* > manifests/PNG-SHA256SUMS && shasum -a 256 -c manifests/PNG-SHA256SUMS)
