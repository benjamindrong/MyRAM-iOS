#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s EXISTING_IOS_SIMULATOR_UDID\n' "$0"
  exit 0
fi
extra=
if [[ "${1:-}" == --recover-only ]]; then extra=--recover-only; shift; fi
[[ $# == 1 ]]
here=$(cd "$(dirname "$0")" && pwd -P)
toolkit=${NATIVE_UI_TOOLKIT_REPO:-/Users/Shared/Dev/Runline}
supervisor=$(git -C "$toolkit" show "1b3c84b5ab7158ee23a3afd933d2279755205a46:tools/native-ui/ios/simulator-run-ownership.py")
exec python3 -c "$supervisor" --retire-worktree "$here/retire-verification-worktree.py" \
  --evidence MyRAM/UI-Automation --run-prefix installed-editor- \
  --working-prefix myram-installed- --bundle-prefix com.northsignalstudio.myram.automated.verification.s --family 'iPhone|iPad' \
  --identity Info.plist --identity MyRAM --identity PlugIns/MyRAMTests.xctest/MyRAMTests \
  ${extra:+"$extra"} "$here/run-installed-session.sh" "$1"
