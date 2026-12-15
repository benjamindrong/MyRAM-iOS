#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import re
import subprocess
import sys
import uuid
from pathlib import Path
from typing import Any

VERIFICATION_PROFILES = {
    "default": "myram-verification-identities.json",
    "myr227": "myr227-verification-identities.json",
    "myr227test": "myr227-test-verification-identities.json",
    "myr371": "myr371-physical-verification-identities.json",
    "automated": "myram-automated-test-identities.json",
    "ram22sandbox": "ram22-sandbox-verification-identities.json",
}

PRODUCTION = {
    "ios_app_bundle_ids": [
        "com.northsignalstudio.myram.dev",
        "com.northsignalstudio.myram",
    ],
    "ios_widget_bundle_ids": [
        "com.northsignalstudio.myram.dev.widget",
        "com.northsignalstudio.myram.widget",
    ],
    "ios_test_bundle_ids": [
        "com.northsignalstudio.myram.tests",
        "com.northsignalstudio.myram.uitests",
    ],
    "mac_test_bundle_ids": ["com.northsignalstudio.myram.mac.tests"],
    "ios_app_groups": [
        "group.com.northsignalstudio.myram.dev.widget",
        "group.com.northsignalstudio.myram.widget",
    ],
    "mac_app_bundle_ids": [
        "com.northsignalstudio.myram.mac.dev",
        "com.northsignalstudio.myram.mac",
    ],
    "mac_widget_bundle_ids": [
        "com.northsignalstudio.myram.mac.dev.widget",
        "com.northsignalstudio.myram.mac.widget",
    ],
    "mac_app_groups": [
        "group.com.northsignalstudio.myram.mac.dev.widget",
        "group.com.northsignalstudio.myram.mac.widget",
    ],
    "storage_root_name": "MyRAM",
    "swiftdata_store_name": "MyRAM_Main",
    "multipeer_service_type": "myram-sync",
    "bonjour_service": "_myram-sync._tcp",
    "ios_url_scheme": "myram",
    "macos_url_scheme": "myram-mac",
}

EXPECTED_STORAGE_ROOT_FILES = {
    "MyRAM/Mac/Sync/MacLegacySyncReceiver.swift",
    "MyRAM/Mac/Sync/MacSyncBatchController.swift",
    "MyRAM/Sync/AnchoredSequence/FileBackedSyncOperationIDReservationStore.swift",
    "MyRAM/Sync/AnchoredSequence/NoteSequenceStateBootstrapMigrator.swift",
    "MyRAM/Sync/Batch/FileBackedSyncBatchAnchoredRecoveryStore.swift",
    "MyRAM/Sync/Batch/SyncBatchPayload.swift",
    "MyRAM/Sync/MyRAMSyncController.swift",
    "MyRAM/Sync/MyRAMSyncModels.swift",
    "MyRAM/Sync/Recovery/PendingSyncRecoveryJournal.swift",
    "MyRAM/Sync/SyncConflictStore.swift",
    "MyRAM/Sync/MyRAMSyncConflictService.swift",
}

EXPECTED_TEST_STORAGE_ROOT_FILES = {
    "MyRAMTests/MyRAMSyncOperationIDAllocatorTests.swift",
    "MyRAMTests/SyncBatchAnchoredRecoveryStoreTests.swift",
}

FIXED_CHANGED_FILES = {
    "MyRAM.xcodeproj/project.pbxproj",
    "MyRAM/Info.plist",
    "MyRAM/Mac/Info.plist",
    "MyRAM/PersistenceManager.swift",
    "MyRAM/WidgetShared/MyRAMWidgetDeepLink.swift",
    "MyRAM/Sync/MyRAMSyncController.swift",
    "MyRAM/Mac/Sync/MacSyncBatchController.swift",
}


class ConfigurationError(RuntimeError):
    pass


def fail(message: str) -> None:
    raise ConfigurationError(message)


def run_git(root: Path, *args: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", "-C", str(root), *args],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if check and result.returncode != 0:
        fail(
            f"git {' '.join(args)} failed ({result.returncode}): "
            f"{result.stderr.strip()}"
        )
    return result.stdout.strip()


def debug_identities(identity):
    return {identity["debug_service"]} | {
        identity[platform][key].replace(".sandbox.verification", ".sandbox.debug.verification")
        for platform in ("ios", "macos")
        for key in ("app_bundle_identifier", "widget_bundle_identifier", "widget_app_group_identifier")
    }


def load_identity(root: Path, profile: str = "default") -> dict[str, Any]:
    if profile not in VERIFICATION_PROFILES:
        fail(f"Unknown Verification profile: {profile}")
    path = root / "Scripts" / VERIFICATION_PROFILES[profile]
    try:
        identity = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"Unable to load verification identity manifest: {error}")

    required = [
        "environment",
        "display_name",
        "storage_root_name",
        "swiftdata_store_name",
        "multipeer_service_type",
        "bonjour_service",
        "ios",
        "macos",
    ]
    missing = [key for key in required if not identity.get(key)]
    if missing:
        fail(f"Verification identity manifest missing: {', '.join(missing)}")
    if identity["environment"] != "verification":
        fail("Verification manifest environment must be exactly 'verification'.")

    service = identity["multipeer_service_type"]
    if len(service) > 15 or re.fullmatch(r"[a-z0-9-]+", service) is None:
        fail("Multipeer service type must be <=15 lowercase ASCII letters/digits/hyphens.")
    if identity["bonjour_service"] != f"_{service}._tcp":
        fail("Bonjour service must exactly match the Multipeer service type.")

    ios = identity["ios"]
    macos = identity["macos"]
    for platform, values in (("ios", ios), ("macos", macos)):
        for key in (
            "app_bundle_identifier",
            "widget_bundle_identifier",
            "widget_app_group_identifier",
            "url_scheme",
        ):
            if not values.get(key):
                fail(f"Verification manifest {platform}.{key} is required.")

    test_ids = {ios.get("test_bundle_identifier"), ios.get("ui_test_bundle_identifier"),
                macos.get("test_bundle_identifier")} - {None}
    if profile in ("myr227test", "automated", "myr371", "ram22sandbox") and len(test_ids) != 3:
        fail("Dedicated test profile requires distinct iOS test, UI test, and Mac test bundle IDs.")

    production_values = {
        *PRODUCTION["ios_test_bundle_ids"],
        *PRODUCTION["mac_test_bundle_ids"],
        *PRODUCTION["ios_app_bundle_ids"],
        *PRODUCTION["ios_widget_bundle_ids"],
        *PRODUCTION["ios_app_groups"],
        *PRODUCTION["mac_app_bundle_ids"],
        *PRODUCTION["mac_widget_bundle_ids"],
        *PRODUCTION["mac_app_groups"],
        PRODUCTION["storage_root_name"],
        PRODUCTION["swiftdata_store_name"],
        PRODUCTION["multipeer_service_type"],
        PRODUCTION["ios_url_scheme"],
        PRODUCTION["macos_url_scheme"],
    }
    verification_values = {
        ios["app_bundle_identifier"],
        ios["widget_bundle_identifier"],
        ios["widget_app_group_identifier"],
        macos["app_bundle_identifier"],
        macos["widget_bundle_identifier"],
        macos["widget_app_group_identifier"],
        identity["storage_root_name"],
        identity["swiftdata_store_name"],
        identity["multipeer_service_type"],
        ios["url_scheme"],
        macos["url_scheme"],
        *test_ids,
    }
    if profile == "ram22sandbox":
        if identity.get("debug_service") != "ram22-debug" or service != "ram22-sandbox":
            fail("RAM-22 requires separate registered Debug and Release services.")
        for platform in (ios, macos):
            app = platform["app_bundle_identifier"]
            if (not app.endswith(".ram22.sandbox.verification")
                    or platform["widget_bundle_identifier"] != app + ".widget"
                    or platform["widget_app_group_identifier"] != "group." + app + ".widget"):
                fail("Invalid RAM-22 app, widget or group identity.")
        verification_values.update(debug_identities(identity))
    elif "debug_service" in identity:
        fail("Unregistered Debug verification service.")
    overlap = production_values & verification_values
    if overlap:
        fail(f"Verification identities collide with Production: {sorted(overlap)}")

    # Reject cross-campaign identity reuse before transforming any source file.
    selected_values = verification_values | {
        identity["display_name"], identity["bonjour_service"],
        ios["export_type_identifier"], ios["export_filename_extension"], ios["export_mime_type"],
        *test_ids,
    }
    for other_profile, filename in VERIFICATION_PROFILES.items():
        if other_profile == profile:
            continue
        try:
            other = json.loads((root / "Scripts" / filename).read_text(encoding="utf-8"))
            other_ios, other_mac = other["ios"], other["macos"]
            other_values = {
                other["display_name"], other["storage_root_name"],
                other["swiftdata_store_name"], other["multipeer_service_type"],
                other["bonjour_service"],
                other_ios["app_bundle_identifier"], other_ios["widget_bundle_identifier"],
                other_ios["widget_app_group_identifier"], other_ios["url_scheme"],
                other_ios["export_type_identifier"], other_ios["export_filename_extension"],
                other_ios["export_mime_type"],
                other_mac["app_bundle_identifier"], other_mac["widget_bundle_identifier"],
                other_mac["widget_app_group_identifier"], other_mac["url_scheme"],
                other_ios.get("test_bundle_identifier"), other_ios.get("ui_test_bundle_identifier"),
                other_mac.get("test_bundle_identifier"),
            } - {None}
        except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
            fail(f"Invalid {other_profile} Verification profile: {error}")
        if other_profile == "ram22sandbox":
            other_values.update(debug_identities(other))
        collisions = selected_values & other_values
        if collisions:
            fail(f"Verification profiles {profile} and {other_profile} collide: {sorted(collisions)}")
    if ios["widget_app_group_identifier"] == macos["widget_app_group_identifier"]:
        fail("iOS and macOS Verification App Groups must remain platform-isolated.")

    return identity


def require_disposable_detached_worktree(root: Path) -> str:
    dot_git = root / ".git"
    if not dot_git.is_file():
        fail(
            "Refusing to mutate this checkout. Verification configuration may run "
            "only inside a disposable Git worktree whose .git entry is a file."
        )
    if run_git(root, "rev-parse", "--abbrev-ref", "HEAD") != "HEAD":
        fail("Verification worktree must be detached at an immutable source commit.")
    if run_git(root, "status", "--porcelain"):
        fail("Verification worktree must be clean before configuration.")
    return run_git(root, "rev-parse", "HEAD")


def replace_required(path: Path, old: str, new: str, *, minimum: int = 1) -> int:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count < minimum:
        fail(f"{path}: expected at least {minimum} occurrence(s) of {old!r}, found {count}.")
    path.write_text(text.replace(old, new), encoding="utf-8")
    return count


def load_fixture_identity(path: Path | None) -> dict[str, Any] | None:
    if path is None:
        return None
    try:
        data = path.read_bytes()
        manifest = json.loads(data)
        if manifest["schema"] != "myr233.seven-batch-restore-fixture.v1":
            fail("Unsupported Verification fixture manifest schema.")
        ids = manifest["captured_device_ids"]
        iphone = str(uuid.UUID(ids["iphone"])).upper()
        mac = str(uuid.UUID(ids["mac"])).upper()
        if iphone == mac:
            fail("Verification fixture peer identities must be distinct.")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        fail(f"Invalid Verification fixture identity manifest: {error}")
    return {"manifest_sha256": hashlib.sha256(data).hexdigest(), "iphone": iphone, "mac": mac}


def configure_project(root: Path, identity: dict[str, Any]) -> None:
    project = root / "MyRAM.xcodeproj" / "project.pbxproj"
    ios = identity["ios"]
    macos = identity["macos"]

    replacements = []
    replacements.extend(
        (
            f"PRODUCT_BUNDLE_IDENTIFIER = {old};",
            f"PRODUCT_BUNDLE_IDENTIFIER = {ios['app_bundle_identifier']};",
        )
        for old in PRODUCTION["ios_app_bundle_ids"]
    )
    replacements.extend(
        (
            f"PRODUCT_BUNDLE_IDENTIFIER = {old};",
            f"PRODUCT_BUNDLE_IDENTIFIER = {ios['widget_bundle_identifier']};",
        )
        for old in PRODUCTION["ios_widget_bundle_ids"]
    )
    replacements.extend(
        (
            f"MYRAM_WIDGET_APP_GROUP_IDENTIFIER = {old};",
            f"MYRAM_WIDGET_APP_GROUP_IDENTIFIER = {ios['widget_app_group_identifier']};",
        )
        for old in PRODUCTION["ios_app_groups"]
    )
    replacements.extend(
        (
            f"PRODUCT_BUNDLE_IDENTIFIER = {old};",
            f"PRODUCT_BUNDLE_IDENTIFIER = {macos['app_bundle_identifier']};",
        )
        for old in PRODUCTION["mac_app_bundle_ids"]
    )
    replacements.extend(
        (
            f"PRODUCT_BUNDLE_IDENTIFIER = {old};",
            f"PRODUCT_BUNDLE_IDENTIFIER = {macos['widget_bundle_identifier']};",
        )
        for old in PRODUCTION["mac_widget_bundle_ids"]
    )
    replacements.extend(
        (
            f"MYRAM_WIDGET_APP_GROUP_IDENTIFIER = {old};",
            f"MYRAM_WIDGET_APP_GROUP_IDENTIFIER = {macos['widget_app_group_identifier']};",
        )
        for old in PRODUCTION["mac_app_groups"]
    )

    if "test_bundle_identifier" in ios:
        replacements.extend([
            ("PRODUCT_BUNDLE_IDENTIFIER = com.northsignalstudio.myram.tests;",
             f"PRODUCT_BUNDLE_IDENTIFIER = {ios['test_bundle_identifier']};"),
            ("PRODUCT_BUNDLE_IDENTIFIER = com.northsignalstudio.myram.uitests;",
             f"PRODUCT_BUNDLE_IDENTIFIER = {ios['ui_test_bundle_identifier']};"),
            ("PRODUCT_BUNDLE_IDENTIFIER = com.northsignalstudio.myram.mac.tests;",
             f"PRODUCT_BUNDLE_IDENTIFIER = {macos['test_bundle_identifier']};"),
        ])

    for old, new in replacements:
        if "debug_service" in identity and ".dev" in old:
            new = new.replace(".sandbox.verification", ".sandbox.debug.verification")
        replace_required(project, old, new)

    if "debug_service" in identity:
        # Release hosted tests are compiled only into the dedicated isolated Mac app.
        mac_bundle = f"PRODUCT_BUNDLE_IDENTIFIER = {macos['app_bundle_identifier']};"
        replace_required(project, mac_bundle,
                         mac_bundle + '\n\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = "MYRAM_RAM22_SANDBOX_VERIFICATION $(inherited)";')
        for setting, service in (("dwarf", identity["debug_service"]),
                                 ('"dwarf-with-dsym"', identity["multipeer_service_type"])):
            key = f"DEBUG_INFORMATION_FORMAT = {setting};"
            replace_required(project, key, key + f"\n\t\t\t\tMYRAM_DISCOVERY = {service};")

    replace_required(
        project,
        "INFOPLIST_KEY_CFBundleDisplayName = MyRAM;",
        f'INFOPLIST_KEY_CFBundleDisplayName = "{identity["display_name"]}";',
    )
    replace_required(
        project,
        "INFOPLIST_KEY_CFBundleDisplayName = MyRAMMac;",
        f'INFOPLIST_KEY_CFBundleDisplayName = "{identity["display_name"]}";',
    )


def bonjour_registration(identity):
    return "_$(MYRAM_DISCOVERY)._tcp" if "debug_service" in identity else identity["bonjour_service"]


def configure_plists(root: Path, identity: dict[str, Any], fixture: dict[str, Any] | None = None, transport_only: bool = False, candidate: str | None = None) -> None:
    ios_path = root / "MyRAM" / "Info.plist"
    with ios_path.open("rb") as handle:
        ios_plist = plistlib.load(handle)
    if ios_plist.get("NSBonjourServices") != [PRODUCTION["bonjour_service"]]:
        fail("iOS Info.plist Production Bonjour identity drifted.")
    url_types = ios_plist.get("CFBundleURLTypes")
    if not isinstance(url_types, list) or not url_types:
        fail("iOS Info.plist URL registration is missing.")
    if url_types[0].get("CFBundleURLSchemes") != [PRODUCTION["ios_url_scheme"]]:
        fail("iOS Info.plist Production URL scheme drifted.")

    ios = identity["ios"]
    if fixture:
        ios_plist["MyRAMVerificationFixtureDeviceID"] = fixture["iphone"]
    if transport_only:
        ios_plist["MyRAMVerificationTransportOnly"] = True
    if candidate:
        ios_plist["MyRAMVerificationCandidateSHA"] = candidate
    ios_plist["CFBundleDisplayName"] = identity["display_name"]
    ios_plist["NSBonjourServices"] = [bonjour_registration(identity)]
    if re.fullmatch(r"com\.northsignalstudio\.myram\.automated\.verification\.s[0-9a-f]{8}", identity["ios"]["app_bundle_identifier"]):
        ios_plist["MyRAMVerificationOfflineRestore"] = True
    url_types[0]["CFBundleURLSchemes"] = [ios["url_scheme"]]

    exported = ios_plist.get("UTExportedTypeDeclarations")
    document_types = ios_plist.get("CFBundleDocumentTypes")
    if not isinstance(exported, list) or len(exported) != 1:
        fail("iOS export type declaration shape drifted.")
    if not isinstance(document_types, list) or not document_types:
        fail("iOS document type declaration shape drifted.")
    export = exported[0]
    export["UTTypeIdentifier"] = ios["export_type_identifier"]
    export["UTTypeDescription"] = "MyRAM Verification Export"
    tag_spec = export.get("UTTypeTagSpecification")
    if not isinstance(tag_spec, dict):
        fail("iOS export tag specification is missing.")
    tag_spec["public.filename-extension"] = [ios["export_filename_extension"]]
    tag_spec["public.mime-type"] = ios["export_mime_type"]

    document_types[0]["CFBundleTypeExtensions"] = [ios["export_filename_extension"]]
    document_types[0]["CFBundleTypeName"] = "MyRAM Verification Export"
    document_types[0]["LSItemContentTypes"] = [ios["export_type_identifier"]]

    with ios_path.open("wb") as handle:
        plistlib.dump(ios_plist, handle, fmt=plistlib.FMT_XML, sort_keys=False)

    mac_path = root / "MyRAM" / "Mac" / "Info.plist"
    with mac_path.open("rb") as handle:
        mac_plist = plistlib.load(handle)
    if mac_plist.get("NSBonjourServices") != [PRODUCTION["bonjour_service"]]:
        fail("macOS Info.plist Production Bonjour identity drifted.")
    mac_url_types = mac_plist.get("CFBundleURLTypes")
    if not isinstance(mac_url_types, list) or not mac_url_types:
        fail("macOS Info.plist URL registration is missing.")
    if mac_url_types[0].get("CFBundleURLSchemes") != [PRODUCTION["macos_url_scheme"]]:
        fail("macOS Info.plist Production URL scheme drifted.")

    macos = identity["macos"]
    if fixture:
        mac_plist["MyRAMVerificationFixtureDeviceID"] = fixture["mac"]
    if transport_only:
        mac_plist["MyRAMVerificationTransportOnly"] = True
    if candidate:
        mac_plist["MyRAMVerificationCandidateSHA"] = candidate
    mac_plist["CFBundleDisplayName"] = identity["display_name"]
    mac_plist["NSBonjourServices"] = [bonjour_registration(identity)]
    mac_url_types[0]["CFBundleURLSchemes"] = [macos["url_scheme"]]

    with mac_path.open("wb") as handle:
        plistlib.dump(mac_plist, handle, fmt=plistlib.FMT_XML, sort_keys=False)


def configure_storage_roots(root: Path, identity: dict[str, Any]) -> None:
    token = '.appendingPathComponent("MyRAM", isDirectory: true)'
    replacement = (
        f'.appendingPathComponent("{identity["storage_root_name"]}", isDirectory: true)'
    )
    found: set[str] = set()
    storage_sources = [path for name in ("MyRAM", "MyRAMTests", "MyRAMMacTests")
                       for path in (root / name).rglob("*.swift")]
    for path in sorted(storage_sources):
        text = path.read_text(encoding="utf-8")
        if token not in text:
            continue
        relative = path.relative_to(root).as_posix()
        found.add(relative)
        path.write_text(text.replace(token, replacement), encoding="utf-8")

    expected = EXPECTED_STORAGE_ROOT_FILES | EXPECTED_TEST_STORAGE_ROOT_FILES
    if found != expected:
        fail(
            "Application Support topology drifted. "
            f"Expected {sorted(expected)}, found {sorted(found)}."
        )


def configure_runtime_identities(root: Path, identity: dict[str, Any]) -> None:
    if "debug_service" in identity:
        # Rebind the existing physical test pair only in this isolated checkout.
        original = load_identity(root, "myr227test")
        for platform, relative in (("ios", "MyRAMUITests/MyRAMUITests.swift"),
                                   ("macos", "MyRAM/Mac/MyRAMMacRootView.swift")):
            replace_required(root / relative, original[platform]["app_bundle_identifier"],
                             identity[platform]["app_bundle_identifier"])
        replace_required(root / "MyRAM/Sync/MyRAMSyncRuntimeConfiguration.swift",
                         f'guard verificationServiceType == "{original["multipeer_service_type"]}"',
                         f'guard verificationServiceType == "{identity["multipeer_service_type"]}"')

    deep_link = root / "MyRAM" / "WidgetShared" / "MyRAMWidgetDeepLink.swift"
    replace_required(
        deep_link,
        'case .iOS: "myram"',
        f'case .iOS: "{identity["ios"]["url_scheme"]}"',
    )
    replace_required(
        deep_link,
        'case .macOS: "myram-mac"',
        f'case .macOS: "{identity["macos"]["url_scheme"]}"',
    )

    persistence = root / "MyRAM" / "PersistenceManager.swift"
    replace_required(
        persistence,
        '"MyRAM_Main"',
        f'"{identity["swiftdata_store_name"]}"',
    )


def audit(root: Path, identity: dict[str, Any], source_sha: str, fixture: dict[str, Any] | None = None, transport_only: bool = False, profile: str = "default") -> dict[str, Any]:
    project = root / "MyRAM.xcodeproj" / "project.pbxproj"
    project_text = project.read_text(encoding="utf-8")
    ios = identity["ios"]
    macos = identity["macos"]

    for old in (
        *PRODUCTION["ios_app_bundle_ids"],
        *PRODUCTION["ios_widget_bundle_ids"],
        *PRODUCTION["mac_app_bundle_ids"],
        *PRODUCTION["mac_widget_bundle_ids"],
    ):
        if f"PRODUCT_BUNDLE_IDENTIFIER = {old};" in project_text:
            fail(f"Generated project still contains Production bundle identity {old}.")
    for old in (*PRODUCTION["ios_app_groups"], *PRODUCTION["mac_app_groups"]):
        if f"MYRAM_WIDGET_APP_GROUP_IDENTIFIER = {old};" in project_text:
            fail(f"Generated project still contains Production App Group {old}.")

    for value in (
        ios["app_bundle_identifier"],
        ios["widget_bundle_identifier"],
        ios["widget_app_group_identifier"],
        macos["app_bundle_identifier"],
        macos["widget_bundle_identifier"],
        macos["widget_app_group_identifier"],
    ):
        if value not in project_text:
            fail(f"Generated project is missing Verification identity {value}.")

    if profile == "ram22sandbox":
        if project_text.count('SWIFT_ACTIVE_COMPILATION_CONDITIONS = "MYRAM_RAM22_SANDBOX_VERIFICATION $(inherited)";') != 1:
            fail("Missing unique RAM-22 isolated Release host compilation condition.")
        for value in debug_identities(identity):
            if f" = {value};" not in project_text:
                fail(f"Missing isolated Debug identity {value}.")

    if "test_bundle_identifier" in ios:
        for value in (ios["test_bundle_identifier"], ios["ui_test_bundle_identifier"],
                      macos["test_bundle_identifier"]):
            if f"PRODUCT_BUNDLE_IDENTIFIER = {value};" not in project_text:
                fail(f"Generated project missing test-only identity {value}.")
        for old in (*PRODUCTION["ios_test_bundle_ids"], *PRODUCTION["mac_test_bundle_ids"]):
            if f"PRODUCT_BUNDLE_IDENTIFIER = {old};" in project_text:
                fail(f"Generated project retains Production test identity {old}.")

    for relative in (
        "MyRAM/Sync/MyRAMSyncController.swift",
        "MyRAM/Mac/Sync/MacSyncBatchController.swift",
    ):
        text = (root / relative).read_text(encoding="utf-8")
        if ('private let serviceType = "myram-sync"' not in text
                or 'configuration.verificationServiceType ?? serviceType' not in text):
            fail(f"{relative}: Service must be selected by the registered Verification profile.")

    deep_link_text = (
        root / "MyRAM" / "WidgetShared" / "MyRAMWidgetDeepLink.swift"
    ).read_text(encoding="utf-8")
    if f'case .iOS: "{ios["url_scheme"]}"' not in deep_link_text:
        fail("Generated iOS deep-link identity is missing.")
    if f'case .macOS: "{macos["url_scheme"]}"' not in deep_link_text:
        fail("Generated macOS deep-link identity is missing.")
    if 'case .iOS: "myram"' in deep_link_text or 'case .macOS: "myram-mac"' in deep_link_text:
        fail("Generated deep-link source still contains a Production scheme.")

    persistence_text = (root / "MyRAM" / "PersistenceManager.swift").read_text(
        encoding="utf-8"
    )
    if f'"{identity["swiftdata_store_name"]}"' not in persistence_text:
        fail("Generated SwiftData store identity is missing.")
    if '"MyRAM_Main"' in persistence_text:
        fail("Generated persistence source still contains the Production store identity.")

    production_root_token = '.appendingPathComponent("MyRAM", isDirectory: true)'
    verification_root_token = (
        f'.appendingPathComponent("{identity["storage_root_name"]}", isDirectory: true)'
    )
    for relative in EXPECTED_STORAGE_ROOT_FILES | EXPECTED_TEST_STORAGE_ROOT_FILES:
        text = (root / relative).read_text(encoding="utf-8")
        if production_root_token in text:
            fail(f"{relative}: Production Application Support root remains.")
        if verification_root_token not in text:
            fail(f"{relative}: Verification Application Support root is missing.")

    with (root / "MyRAM" / "Info.plist").open("rb") as handle:
        ios_plist = plistlib.load(handle)
    if ios_plist.get("CFBundleDisplayName") != identity["display_name"]:
        fail("iOS Verification display name audit failed.")
    if ios_plist.get("NSBonjourServices") != [bonjour_registration(identity)]:
        fail("iOS Verification Bonjour namespace audit failed.")
    if ios_plist["CFBundleURLTypes"][0]["CFBundleURLSchemes"] != [ios["url_scheme"]]:
        fail("iOS Verification URL scheme audit failed.")

    with (root / "MyRAM" / "Mac" / "Info.plist").open("rb") as handle:
        mac_plist = plistlib.load(handle)
    if mac_plist.get("CFBundleDisplayName") != identity["display_name"]:
        fail("macOS Verification display name audit failed.")
    if mac_plist.get("NSBonjourServices") != [bonjour_registration(identity)]:
        fail("macOS Verification Bonjour namespace audit failed.")
    if mac_plist["CFBundleURLTypes"][0]["CFBundleURLSchemes"] != [macos["url_scheme"]]:
        fail("macOS Verification URL scheme audit failed.")

    for platform, values in (("iphone", ios_plist), ("mac", mac_plist)):
        if values.get("MyRAMVerificationTransportOnly", False) is not transport_only:
            fail(f"{platform}: Verification transport mode audit failed.")
        expected_candidate = source_sha if profile in ("myr227test", "ram22sandbox") else None
        if values.get("MyRAMVerificationCandidateSHA") != expected_candidate:
            fail(f"{platform}: Verification candidate identity audit failed.")
        expected_fixture_id = fixture[platform] if fixture else None
        if values.get("MyRAMVerificationFixtureDeviceID") != expected_fixture_id:
            fail(f"{platform}: Verification fixture device identity audit failed.")

    changed_files = {
        line
        for line in run_git(root, "diff", "--name-only").splitlines()
        if line.strip()
    }
    expected_changed_files = (FIXED_CHANGED_FILES | EXPECTED_STORAGE_ROOT_FILES
                              | EXPECTED_TEST_STORAGE_ROOT_FILES)
    if profile == "automated" and re.fullmatch(r"com\.northsignalstudio\.myram\.automated\.verification\.s[0-9a-f]{8}", ios["app_bundle_identifier"]):
        runtime = "MyRAM/Sync/MyRAMSyncRuntimeConfiguration.swift"
        expected_changed_files = expected_changed_files | {runtime}
        registration = f'"{ios["app_bundle_identifier"]}": "{identity["multipeer_service_type"]}",'
        if (root / runtime).read_text().count(registration) != 1 or ios_plist.get("MyRAMVerificationOfflineRestore") is not True:
            fail("Scoped simulator registration or offline guard is missing.")
    if profile == "ram22sandbox":
        expected_changed_files |= {"MyRAM/Mac/MyRAMMacRootView.swift",
                                   "MyRAM/Sync/MyRAMSyncRuntimeConfiguration.swift",
                                   "MyRAMUITests/MyRAMUITests.swift"}
    if changed_files != expected_changed_files:
        fail(
            "Generated change surface drifted. "
            f"Expected {sorted(expected_changed_files)}, got {sorted(changed_files)}."
        )

    if run_git(root, "diff", "--check"):
        fail("Generated Verification diff failed git diff --check.")

    return {
        "source_candidate_sha": source_sha,
        "profile": profile,
        "transport_mode": "transportOnly" if transport_only else "application",
        "fixture_identity": fixture,
        "environment": identity["environment"],
        "display_name": identity["display_name"],
        "application_identifiers": {
            "production_ios": PRODUCTION["ios_app_bundle_ids"],
            "verification_ios": ios["app_bundle_identifier"],
            "production_macos": PRODUCTION["mac_app_bundle_ids"],
            "verification_macos": macos["app_bundle_identifier"],
        },
        "app_groups": {
            "production_ios": PRODUCTION["ios_app_groups"],
            "verification_ios": ios["widget_app_group_identifier"],
            "production_macos": PRODUCTION["mac_app_groups"],
            "verification_macos": macos["widget_app_group_identifier"],
        },
        "storage": {
            "production_root": PRODUCTION["storage_root_name"],
            "verification_root": identity["storage_root_name"],
            "production_swiftdata_store": PRODUCTION["swiftdata_store_name"],
            "verification_swiftdata_store": identity["swiftdata_store_name"],
        },
        "multipeer": {
            "production_service_type": PRODUCTION["multipeer_service_type"],
            "verification_service_type": identity["multipeer_service_type"],
            "verification_bonjour_service": identity["bonjour_service"],
        },
        "deep_links": {
            "production_ios": PRODUCTION["ios_url_scheme"],
            "verification_ios": ios["url_scheme"],
            "production_macos": PRODUCTION["macos_url_scheme"],
            "verification_macos": macos["url_scheme"],
        },
        "generated_changed_files": sorted(changed_files),
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description=(
            "Convert a clean detached MyRAM worktree into the isolated "
            "MyRAM Verification environment. Refuses to modify a primary checkout."
        )
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path.cwd(),
        help="Root of the disposable detached MyRAM worktree.",
    )
    parser.add_argument(
        "--manifest-output",
        type=Path,
        help="Optional path for the generated isolation audit JSON.",
    )
    parser.add_argument("--fixture-manifest", type=Path, help="Approved fixture manifest; binds peer identities only inside Verification apps.")
    parser.add_argument("--transport-only", action="store_true", help="Disable application sync inside the existing isolated Verification MPC owners.")
    parser.add_argument("--profile", choices=sorted(VERIFICATION_PROFILES), default="default", help="Registered Verification profile.")
    parser.add_argument("--simulator-scope", help="Eight lowercase hexadecimal characters for an isolated automated simulator identity.")
    args = parser.parse_args()
    if args.simulator_scope is not None and (
        args.profile != "automated" or not re.fullmatch(r"[0-9a-f]{8}", args.simulator_scope)
    ):
        parser.error("--simulator-scope requires the automated profile and eight lowercase hexadecimal characters")
    if args.profile == "myr371" and not args.transport_only:
        parser.error("MYR371 physical acceptance profile requires --transport-only")
    root = args.root.resolve()

    try:
        source_sha = require_disposable_detached_worktree(root)
        identity = load_identity(root, args.profile)
        if args.simulator_scope is not None:
            scope = args.simulator_scope
            ios = identity["ios"]
            old_bundle = ios["app_bundle_identifier"]
            scoped_bundle = f"{old_bundle}.s{scope}"
            for field in ("app_bundle_identifier", "widget_bundle_identifier", "widget_app_group_identifier"):
                ios[field] = ios[field].replace(old_bundle, scoped_bundle, 1)
            for field in ("test_bundle_identifier", "ui_test_bundle_identifier", "url_scheme"):
                ios[field] = f"{ios[field]}-s{scope}"
            identity["multipeer_service_type"] = f"myram-{scope}"
            # Register the specific isolated pair only in this disposable build.
            replace_required(
                root / "MyRAM/Sync/MyRAMSyncRuntimeConfiguration.swift",
                f'"{old_bundle}": "myram-autotest",',
                f'"{scoped_bundle}": "myram-{scope}",',
            )
            identity["bonjour_service"] = f"_myram-{scope}._tcp"
        fixture = load_fixture_identity(args.fixture_manifest)
        configure_project(root, identity)
        configure_plists(root, identity, fixture, args.transport_only,
                         source_sha if args.profile in ("myr227test", "ram22sandbox") else None)
        configure_storage_roots(root, identity)
        configure_runtime_identities(root, identity)
        report = audit(root, identity, source_sha, fixture, args.transport_only, args.profile)
        rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
        if args.manifest_output:
            args.manifest_output.parent.mkdir(parents=True, exist_ok=True)
            args.manifest_output.write_text(rendered, encoding="utf-8")
        sys.stdout.write(rendered)
        return 0
    except ConfigurationError as error:
        print(f"MYR-221 Verification configuration failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
