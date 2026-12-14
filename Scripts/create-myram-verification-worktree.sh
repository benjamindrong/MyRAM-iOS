#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bash Scripts/create-myram-verification-worktree.sh [--path PATH] [--profile default|myr227|myr227test|myr371|automated|ram22sandbox] [--fixture-manifest PATH] [--transport-only]

Creates a detached sibling worktree at the current candidate HEAD and converts
only that disposable checkout into the isolated "MyRAM Verification" variant.
The primary checkout is never modified.

Default PATH:
  <repo-parent>/MyRAM-iOS-Verification-<short-sha>
EOF
}

requested_path=""
profile="default"
fixture_manifest=""
transport_only=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --path)
      [[ $# -ge 2 ]] || { echo "Missing value for --path" >&2; exit 2; }
      requested_path="$2"
      shift 2
      ;;
    --profile)
      [[ $# -ge 2 ]] || { echo "Missing value for --profile" >&2; exit 2; }
      profile="$2"
      case "$profile" in default|myr227|myr227test|myr371|automated|ram22sandbox) ;; *) echo "Unknown Verification profile: $profile" >&2; exit 2;; esac
      shift 2
      ;;
    --fixture-manifest)
      [[ $# -ge 2 ]] || { echo "Missing value for --fixture-manifest" >&2; exit 2; }
      fixture_manifest="$2"
      shift 2
      ;;
    --transport-only)
      transport_only=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$profile" == myr371 && "$transport_only" != true ]]; then
  echo "MYR371 physical acceptance profile requires --transport-only." >&2
  exit 2
fi

repo_root="$(git rev-parse --show-toplevel)"
candidate_sha="$(git -C "$repo_root" rev-parse HEAD)"
short_sha="${candidate_sha:0:12}"
repo_parent="$(dirname "$repo_root")"
worktree_path="${requested_path:-$repo_parent/MyRAM-iOS-Verification-$profile-$short_sha}"

case "$worktree_path" in
  "$repo_root"|"$repo_root/"*)
    echo "Refusing to create Verification inside the primary checkout." >&2
    exit 1
    ;;
esac

if [[ -e "$worktree_path" ]]; then
  echo "Refusing to reuse existing path: $worktree_path" >&2
  exit 1
fi

cleanup_on_error() {
  local status=$?
  if [[ $status -ne 0 ]]; then
    git -C "$repo_root" worktree remove --force "$worktree_path" >/dev/null 2>&1 || true
  fi
  exit "$status"
}
trap cleanup_on_error EXIT

git -C "$repo_root" worktree add --detach "$worktree_path" "$candidate_sha"
configure_args=(--root "$worktree_path" --profile "$profile" --manifest-output "$worktree_path/MYR-221-VERIFICATION-IDENTITY.json")
if [[ -n "$fixture_manifest" ]]; then
  configure_args+=(--fixture-manifest "$fixture_manifest")
fi
if [[ "$transport_only" == true ]]; then
  configure_args+=(--transport-only)
fi
python3 "$worktree_path/Scripts/configure-myram-verification.py" "${configure_args[@]}"

trap - EXIT

cat <<EOF
MYR-221 Verification worktree prepared.
Source candidate: $candidate_sha
Verification profile: $profile
Worktree: $worktree_path
Installed app name: MyRAM Verification
iOS scheme to build: MyRAM
macOS scheme to build: MyRAMMac

This worktree intentionally contains only deterministic environmental identity
changes. Do not commit them. Remove it when the physical campaign is complete:
  git -C "$repo_root" worktree remove --force "$worktree_path"
EOF
