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

### App-only visual evidence

The existing native editor tests attach PNGs from the exact synthetic window they
own: AppKit content-view rendering for the hosted production Mac editor and UIKit
window-hierarchy rendering for the native iOS editor fixture. These are test-host
window images, not screenshots of a packaged application or device display.
They are retained in the existing XCTest result bundle, not a second collector.
XCUITest launch smoke continues to assert foreground launch without acquiring a
composited screen image: Apple's screenshot API can include covering content.
Both shared schemes request that automatic system attachments be disabled.
Before claiming privacy qualification, verify actual Xcode capture settings and
result attachments on isolated test data, including a deliberately unrelated
synthetic overlapping window. Never capture the display or crop it as a fallback.

The native AppKit and UIKit suites now contain executable overlapping synthetic
window regressions and wrong/hidden-target rejection at the actual rendering
seam. Run these tests before qualifying a screenshot path. These tests do not
prove external packaged application window capture or the behavior of Xcode's
automatic recording. The scheme's attachment lifetime is a retention setting;
do not treat it alone as a guarantee that Xcode did not acquire other pixels.

### Automatic hosted Mac window-evidence trigger

The existing PR workflow runs the two synthetic AppKit window-capture tests on
draft PRs when the capture fixture, Mac scheme, or owning workflow changes.
Non-draft code changes continue to run the complete existing Mac suite. Both
jobs check out the actual PR head, not GitHub's temporary merge commit. The
native job retains its original result bundle, log, summary and candidate and
sibling identities as one GitHub Actions artifact. This is a transfer copy of
hosted evidence, not a sealed local canonical evidence manifest; reconcile the
actual job result and preserve required originals in the existing local evidence
authority before treating CI evidence as completion. No simulator or local app
installation is performed by this hosted trigger. iOS UI automation remains
subject to the separate implicit-acquisition and installation-ownership gates.
