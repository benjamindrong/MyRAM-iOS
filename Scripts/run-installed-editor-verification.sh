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
supervisor=$(git -C "$toolkit" show "db5ebf5ac59cff7a613664793da75d9d2f669c12:tools/native-ui/ios/simulator-run-ownership.py")
exec python3 -c "$supervisor" --project MyRAM ${extra:+"$extra"} "$here/run-installed-session.sh" "$1"
