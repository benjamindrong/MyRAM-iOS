"""RAM-22: audited first-party privacy declarations and Xcode resource membership."""
import plistlib
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
# UserDefaults / @AppStorage: app-owned preferences, identity and trusted peers,
# including first-party NearbySyncCore code linked into both executables.
DEFAULTS = "NSPrivacyAccessedAPICategoryUserDefaults"
# iOS controller's monotonic reconnect clock (ProcessInfo.systemUptime).
UPTIME = "NSPrivacyAccessedAPICategorySystemBootTime"
EXPECTED = {
    "MyRAM": {DEFAULTS: ["CA92.1"], UPTIME: ["35F9.1"]},
    "MyRAMMac": {DEFAULTS: ["CA92.1"]},
    "MyRAMWidgetExtension": {},
    "MyRAMMacWidgetExtension": {},
}


def project_objects(project):
    # Xcode's generated project uses one object per top-level entry. Strip
    # comments first so descriptive comments cannot satisfy a membership check.
    project = re.sub(r"/\*.*?\*/", "", project, flags=re.S)
    objects = {}
    for match in re.finditer(
        r"^[ \t]*([A-F0-9]{24})[ \t]*=[ \t]*\{([^\n]*?)\};[ \t]*$|"
        r"^[ \t]*([A-F0-9]{24})[ \t]*=[ \t]*\{[ \t]*\n(.*?)^\t\t\};[ \t]*$",
        project, flags=re.M | re.S,
    ):
        key = match.group(1) or match.group(3)
        if key in objects:
            raise ValueError(f"duplicate project object {key}")
        objects[key] = match.group(2) if match.group(1) else match.group(4)
    return objects


def field(obj, name):
    match = re.search(rf"\b{re.escape(name)}\s*=\s*([^;]+);", obj)
    return match.group(1).strip().strip('"') if match else None


def references(obj, name):
    match = re.search(rf"\b{re.escape(name)}\s*=\s*\((.*?)\);", obj, re.S)
    return re.findall(r"\b[A-F0-9]{24}\b", match.group(1)) if match else []


def resource_manifests(project, target_name):
    objects = project_objects(project)
    targets = [obj for obj in objects.values()
               if field(obj, "isa") == "PBXNativeTarget" and field(obj, "name") == target_name]
    if len(targets) != 1:
        raise ValueError(f"expected one native target {target_name}")
    resources = [objects[key] for key in references(targets[0], "buildPhases")
                 if field(objects[key], "isa") == "PBXResourcesBuildPhase"]
    if len(resources) != 1:
        raise ValueError(f"expected one resources phase for {target_name}")
    paths = []
    for key in references(resources[0], "files"):
        ref = field(objects[key], "fileRef")
        if ref:
            path = field(objects[ref], "path")
            if path and Path(path).name == "PrivacyInfo.xcprivacy":
                if field(objects[ref], "sourceTree") != "SOURCE_ROOT":
                    raise ValueError(f"unexpected manifest source tree: {target_name}")
                paths.append(path)
    return paths


class ReleasePrivacyManifestTests(unittest.TestCase):
    def test_audited_declarations(self):
        for target, reasons in EXPECTED.items():
            with self.subTest(target=target):
                path = ROOT / "PrivacyManifests" / target / "PrivacyInfo.xcprivacy"
                self.assertTrue(path.is_file(), f"missing privacy manifest: {target}")
                with path.open("rb") as stream:
                    content = plistlib.load(stream)
                expected = {
                    "NSPrivacyTracking": False,
                    "NSPrivacyTrackingDomains": [],
                    "NSPrivacyCollectedDataTypes": [],
                    "NSPrivacyAccessedAPITypes": [
                        {"NSPrivacyAccessedAPIType": category,
                         "NSPrivacyAccessedAPITypeReasons": values}
                        for category, values in reasons.items()
                    ],
                }
                self.assertEqual(content, expected)

    def test_exact_target_resource_membership(self):
        project = (ROOT / "MyRAM.xcodeproj/project.pbxproj").read_text()
        for target in EXPECTED:
            with self.subTest(target=target):
                self.assertEqual(resource_manifests(project, target),
                                 [f"PrivacyManifests/{target}/PrivacyInfo.xcprivacy"])


if __name__ == "__main__":
    unittest.main()
