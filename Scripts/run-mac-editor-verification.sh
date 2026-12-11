#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == --help ]]; then
  printf 'Usage: %s [--recover-only]\n' "$0"
  exit 0
fi
if [[ $# -ne 0 && ( $# -ne 1 || "$1" != --recover-only ) ]]; then exit 2; fi
here=$(cd "$(dirname "$0")" && pwd -P)
toolkit=${NATIVE_UI_TOOLKIT_REPO:-/Users/Shared/Dev/Runline}
supervisor=$(git -C "$toolkit" show "1b3c84b5ab7158ee23a3afd933d2279755205a46:tools/native-ui/native-host-ownership.py")
exec python3 -c "$supervisor" --retire-worktree "$here/retire-verification-worktree.py" --evidence MyRAM/UI-Automation --run-prefix installed-mac-editor- \
  --working-prefix myram-editor-mac. --lock myram-desktop --bundle com.northsignalstudio.myram.mac.automated.verification \
  --launcher derived/Build/Products/Debug/MyRAMMac.app/Contents/MacOS/MyRAMMac \
  "$@" "$here/run-mac-editor-verification-worker.sh"
