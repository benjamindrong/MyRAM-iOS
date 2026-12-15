"""Prevent missing permissions and cross-build migration resources."""
from pathlib import Path
import plistlib
import unittest
from test_release_privacy_manifests import project_objects, field, references

ROOT = Path(__file__).resolve().parents[2]


class SandboxConfigurationTests(unittest.TestCase):
    def test_mac_sandbox_permissions_are_minimal(self):
        values = plistlib.loads((ROOT / "MyRAMMac.entitlements").read_bytes())
        self.assertEqual(values, {
            "com.apple.security.application-groups": ["$(MYRAM_WIDGET_APP_GROUP_IDENTIFIER)"],
            "com.apple.security.app-sandbox": True,
            "com.apple.security.network.client": True,
            "com.apple.security.network.server": True,
            "com.apple.security.files.user-selected.read-write": True,
        })

    def test_bundle_scoped_migration_manifest(self):
        manifest = ROOT / "MyRAM/Mac/container-migration.plist"
        self.assertEqual(plistlib.loads(manifest.read_bytes()), {"Move": [[
            "${ApplicationSupport}/${BundleId}/MyRAMMigration", "${ApplicationSupport}/MyRAMMigration"
        ]]})
        project_text = (ROOT / "MyRAM.xcodeproj/project.pbxproj").read_text()
        self.assertNotIn("MYRAM_RAM22_SANDBOX_VERIFICATION", project_text)
        objects = project_objects(project_text)
        membership = []
        targets = [obj for obj in objects.values() if field(obj, "isa") == "PBXNativeTarget"]
        for target in targets:
            for key in references(target, "buildPhases"):
                phase = objects[key]
                if field(phase, "isa") != "PBXResourcesBuildPhase":
                    continue
                for file in references(phase, "files"):
                    ref = field(objects[file], "fileRef")
                    path = field(objects[ref], "path") if ref else None
                    if path and Path(path).name == "container-migration.plist":
                        self.assertEqual(path, "MyRAM/Mac/container-migration.plist")
                        self.assertEqual(field(objects[ref], "sourceTree"), "SOURCE_ROOT")
                        membership.append(field(target, "name"))
        self.assertEqual(membership, ["MyRAMMac"])
        target = next(t for t in targets if field(t, "name") == "MyRAMMac")
        configs = objects[field(target, "buildConfigurationList")]
        ids = references(configs, "buildConfigurations")
        self.assertEqual({field(objects[i], "name") for i in ids}, {"Debug", "Release"})
        groups = set()
        bundles = set()
        for i in ids:
            config = objects[i]
            self.assertEqual(field(config, "ENABLE_APP_SANDBOX"), "YES")
            self.assertEqual(field(config, "CODE_SIGN_ENTITLEMENTS"), "MyRAMMac.entitlements")
            groups.add(field(config, "MYRAM_WIDGET_APP_GROUP_IDENTIFIER"))
            bundles.add(field(config, "PRODUCT_BUNDLE_IDENTIFIER"))
        self.assertEqual(groups, {"group.com.northsignalstudio.myram.mac.dev.widget", "group.com.northsignalstudio.myram.mac.widget"})
        self.assertEqual(bundles, {"com.northsignalstudio.myram.mac.dev", "com.northsignalstudio.myram.mac"})
