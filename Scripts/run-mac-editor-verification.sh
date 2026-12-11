#!/bin/bash
set -eEuo pipefail

if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s\n' "$0"
  exit 0
fi
[[ $# == 0 ]]
source_root=$(git rev-parse --show-toplevel)
candidate=$(git rev-parse HEAD)
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
parent=/Users/Shared/Dev/Evidence/MyRAM/UI-Automation
[ "$(realpath "$parent")" = /Volumes/DevArchive/Evidence/MyRAM/UI-Automation ]
diskutil info -plist /Volumes/DevArchive | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); assert d["VolumeUUID"]=="0A0B33E2-61C1-4767-8FA3-9124DF44B70B" and d["MountPoint"]=="/Volumes/DevArchive" and not d["Internal"] and d["Writable"]'
run="$parent/installed-mac-editor-$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | cut -c1-8)"
mkdir -p "$run"/{raw,manifests}
printf '%s\n' "$run"
printf '%s\n' "$candidate" > "$run/manifests/candidate-sha.txt"
work=$(mktemp -d /private/tmp/myram-editor-mac.XXXXXX)
printf '%s\n' "$work" > "$run/manifests/disposable-path.txt"
cleanup() {
  local verdict=$?
  cd "$source_root" || return 1
  if lsof -nP +D "$work" 2>/dev/null | awk 'NR>1 && $4!="cwd" {active=1} END{exit !active}'; then
    return 1
  fi
  rm -r "$work" || return 1
  printf '%s\n' 'Hosted Mac process exited and disposable build and checkout removed.'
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
[[ "$(git -C "$dependency" rev-parse HEAD)" == "$dependency_sha" ]]
[[ -z "$(git -C "$dependency" status --porcelain --untracked-files=all)" ]]
ln -s "$dependency" "$work/NearbySyncCore"
printf '%s\n' "$dependency_sha" > "$run/manifests/dependency-sha.txt"
python3 Scripts/configure-myram-verification.py --root "$work/source" --profile automated \
  --manifest-output "$run/manifests/verification-identity.json" > "$run/raw/configuration.log" 2>&1
git diff --binary > "$run/raw/identity-overlay.patch"
derived="$work/derived"
python3 -c 'import subprocess,sys; sys.exit(subprocess.run(sys.argv[1:],timeout=240).returncode)' \
  xcodebuild -project MyRAM.xcodeproj -scheme MyRAMMac -destination 'platform=macOS' \
  -derivedDataPath "$derived" -resultBundlePath "$run/raw/test.xcresult" \
  -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO \
  -only-testing:MyRAMMacTests/MacMarkdownPreviewIntegrationTests/testHostedEditorRetainsOnlyOwnedPixelsAfterNativeTextInput \
  CODE_SIGNING_ALLOWED=NO test > "$run/raw/test.log" 2>&1
app="$derived/Build/Products/Debug/MyRAMMac.app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "$bundle" ]]
(cd "$app/Contents" && shasum -a 256 Info.plist MacOS/MyRAMMac) > "$run/manifests/build-identity.sha256"
xcrun xcresulttool get test-results summary --path "$run/raw/test.xcresult" > "$run/raw/test-summary.json"
jq -e '.passedTests == 1 and .failedTests == 0 and .totalTestCount == 1' "$run/raw/test-summary.json"
xcrun xcresulttool export attachments --path "$run/raw/test.xcresult" --output-path "$run/raw/attachments" > "$run/raw/attachment-export.log" 2>&1
attachments=("$run/raw/attachments/"*.png)
[[ "${#attachments[@]}" == 2 ]]
for image in "${attachments[@]}"; do
  sips -g pixelHeight "$image" | grep -Eq 'pixelHeight: [1-9][0-9]*'
done
! cmp -s "${attachments[0]}" "${attachments[1]}"
(cd "$run" && shasum -a 256 raw/attachments/* > manifests/PNG-SHA256SUMS && shasum -a 256 -c manifests/PNG-SHA256SUMS)
