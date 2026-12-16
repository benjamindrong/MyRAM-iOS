# MyRAM Scripts

## Reset macOS local storage

`reset-myram-mac-local-storage.sh` resets exactly one MyRAMMac build configuration. It stops only the selected Debug or Release app, waits for that app to exit, then removes that configuration's SwiftData store, external blob storage, and widget snapshot.

Run from the repository root:

```bash
Scripts/reset-myram-mac-local-storage.sh debug
Scripts/reset-myram-mac-local-storage.sh release
```

Preview the selected paths without stopping the app or deleting anything:

```bash
Scripts/reset-myram-mac-local-storage.sh debug --dry-run
```

Skip the confirmation prompt:

```bash
Scripts/reset-myram-mac-local-storage.sh debug --yes
```

Without `--yes`, enter `RESET DEBUG` or `RESET RELEASE` when prompted.

The reset preserves the other build configuration and does not remove `~/Library/Application Support/MyRAM`, because that sync-state directory is shared between Debug and Release.

If the selected app cannot be stopped, the script aborts before deleting local data.

> Warning: A reset permanently deletes the selected configuration's local note data and widget snapshot.

## Resolve a frozen verification contract

`myram_verification_contract.py` converts an already-frozen MyRAM authority manifest into a deterministic, immutable verification/evidence contract. It performs no network access, Git operations, runner generation, or verification execution.

Run the MYR-196 reference replay from the repository root:

```bash
python3 Scripts/myram_verification_contract.py \
  --rules Scripts/myram-verification-contract-v1.json \
  --authority Scripts/tests/fixtures/myr-196-authority.json
```

The resolver validates repository, candidate, changed-path, and authority identity before selecting only the approved `always-required`, `changed-area`, and `explicit-authority` mappings. Unsupported paths or obligations and missing, conflicting, or stale authority fail closed with `F01`–`F04` and produce no contract on standard output.

Successful output is one canonical compact JSON object plus a trailing line feed. `contract_sha256` is the SHA-256 of that canonical JSON with the digest field absent.

Run the focused tests with:

```bash
python3 -m unittest discover -s Scripts/tests -p 'test_*.py'
```

## Reusable native test runner

Run a clean, **committed** candidate from the MyRAM checkout with one command:

```bash
python3 Scripts/verify.py                           # iPhone simulator UI tests (default)
python3 Scripts/verify.py ui                        # all MyRAMUITests
python3 Scripts/verify.py ui --only MyRAMUITests/MyRAMUITests/testNewNoteOpensWithoutAttachments
python3 Scripts/verify.py ios --only MyRAMTests/EditorFormattingMutationApplierTests
python3 Scripts/verify.py ios                       # all iOS app tests
python3 Scripts/verify.py mac                       # all Mac tests
python3 Scripts/verify.py all                       # Mac + iOS + UI + Release builds
python3 Scripts/verify.py physical                  # Real isolated Mac-iPhone pair/reconnect
python3 Scripts/verify.py physical-sync             # Bidirectional application sync and restart
```

Add or update ordinary `MyRAMUITests`, `MyRAMTests`, or `MyRAMMacTests` test cases for each task; no runner edits or per-ticket test scripts are needed. Xcode Test Navigator also continues to work normally.

The runner verifies the clean `HEAD` commit and the repository-owned NearbySyncCore pin, preflights the locally installed Eclipse Temurin 17 (`java`, `jlink`, `jpackage`), creates **disposable sibling worktrees** from those exact commits, and applies the repository's `automated` Verification identity in that worktree only. The iOS automated-test app, storage, service name, and test bundles differ from production and other Verification campaigns. The runner resets only the disposable automated-test app on its chosen simulator, never production or any other test app. It automatically prefers an already booted iPhone simulator and never creates one; override with `--simulator UUID` or `MYRAM_SIMULATOR_ID=UUID`.

Focused selectors must name a test target and class (optionally a method). `--only` is accepted only with `ui`, `ios`, or `mac`. No test selector may silently pass with zero tests. The runner rejects uncommitted source/test changes, disallowed repository identity, missing pinned dependency, and overlapping test runs. Xcode result bundles and original execution logs are retained under the existing `<workspace>/Evidence/MyRAM/AutomatedVerification/<run-id>/raw/` authority; its root must already exist (including an approved external-storage redirect). A checkout outside the workspace (for example on external working storage) names that same existing directory with `--evidence-authority /absolute/path/Evidence`; any other path is refused. The single sealed, SHA-256-indexed HOME-48 V1 manifest is `manifests/run.json`, with source SHA, phase evidence, and the original files within each `.xcresult` bundle recorded without rewriting native captures. No parallel root `manifest.json` is generated. Temporary worktrees and DerivedData are removed. The `physical` suite builds and launches an isolated signed MYR371 Mac app and runs the dedicated native XCUITest on the sole available physical iOS device (or an explicitly pinned `MYRAM_PHYSICAL_IPHONE_ID` / `--iphone-udid`). It requires native iPhone XCTest evidence and actual Mac connected/disconnected/reconnected session events before PASS. Both production apps and their data remain untouched. macOS/iOS permission prompts still require genuine OS authorization; missing native evidence never passes. Other ticket-specific physical acceptance is not implied.

The `physical-sync` mode reuses the registered signed `myr227test` application-sync Test Host profile. It builds both exact-candidate apps, verifies their signatures and candidate identities, launches its own Mac process and runs a dedicated physical iPhone XCUITest. The Debug-only Mac scenario uses the ordinary native editor binding and AppKit text insertion, save and sync paths. Each run creates one uniquely named synthetic note, checks bidirectional title-only and title/body changes, zero pending durable work, and restart restoration on both devices. Existing Test Host notes and queues are preserved; the synthetic note is retained. Quit an already-running Mac MYR-227 Test Host before executing, keep the iPhone unlocked and authorize necessary system prompts. The existing physical-device pin and canonical evidence manifest apply. Manual visual comparison and zoom acceptance are not inferred from sync success.

## Feature-branch publication

Install the reviewed, versioned `Scripts/pre-push` as the local Git pre-push hook (preserve any independently required hooks). The installed copy checks the immutable commits from Git's ref-update input, not the checked-out branch; it works when publishing an older feature branch that does not contain the native UI runner. It checks branch identity, fast-forward updates and the candidate diff, and never launches a device, simulator or desktop UI. The legacy `Scripts/verify.py ui --plan-push` entry point delegates to the same check. A successful push does not certify native acceptance or authorize merge/release. Run the existing native verification separately where required, preserve exact-candidate evidence and enforce outstanding acceptance at merge/release review. The local hook cannot enforce acceptance on GitHub-side merges.

## Merge/release installed-editor acceptance

Before an authorized merge or release, run the read-only acceptance check from
the exact committed candidate, using the exact current merge target (or approved
release baseline) SHA. The target must already be an ancestor of the candidate;
a diverged PR head cannot certify an integrated merge:

    python3 Scripts/verify.py acceptance --base TARGET_SHA

The command does not invoke Xcode, simulators, desktop automation, or a new
permission grant. It seals the change selection, target, merge base, candidate,
pinned native verifier, result, and any original receipt identity/artifact hashes
in the existing AutomatedVerification evidence run. The explicit native runner
uses the same versioned installed-editor path classification. Unclassified impact
must be resolved in that contract during review. For narrowly scoped non-editor
changes, `tools/native-ui/reviewed-impact-v1.json` records the exact target,
complete behavioral changed-path set and before/after Git blob identities with
the reviewer’s rationale. A stale target, changed input or additional behavioral
path invalidates the whole decision; classified editor requirements cannot be
waived. The record is proposed in the PR and must be approved through the same
review as its implementation. It is an applicability decision, not evidence that
the relevant native feature tests passed. An installed-editor receipt is not
sufficient evidence for a different behavior such as storage migration or
packaging. No native receipt is required for classified tooling/documentation
changes. Evidence reuse is restricted to identical inputs or the documented
publication/documentation-only exceptions, and preserves the original SHA.
The explicit native runner uses that same receipt validator and may not apply
its former independent parent-reuse exceptions. Simulator selection applies
when new platform evidence is needed, not to already-admissible receipts.
Missing, invalid, or stale required evidence blocks the review, never a feature
push. Run the existing explicit native scenario only for applicable outstanding
editor acceptance. This check complements, not replaces, ticket-specific native
acceptance and deterministic verification. GitHub-side merges remain outside
local hook enforcement; the merge/release reviewer must check the sealed result
against the exact candidate and target.
