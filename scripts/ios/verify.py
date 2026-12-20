"""Check the Xcode project before building, and inspect the actual unsigned ZIP afterwards."""
import argparse
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import struct
import subprocess
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "ios"
PROJECT = IOS / "Lagoon.xcodeproj"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_project():
    doc = json.loads(subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", "--", PROJECT / "project.pbxproj"]))
    objects = doc["objects"]
    project = objects[doc["rootObject"]]
    targets = {objects[k]["name"]: objects[k] for k in project["targets"]}
    shared = (IOS / "Config/Project.xcconfig").read_text()
    for k, v in {"IPHONEOS_DEPLOYMENT_TARGET": "17.0", "SWIFT_VERSION": "6.0",
                 "SWIFT_STRICT_CONCURRENCY": "complete", "TARGETED_DEVICE_FAMILY": "1,2"}.items():
        require(f"{k} = {v}" in shared, f"Unexpected {k}")
    for app, live in (("Lagoon", True), ("LagoonCore", False)):
        scheme = ET.parse(PROJECT / f"xcshareddata/xcschemes/{app}.xcscheme")
        primary = scheme.find(".//BuildActionEntry/BuildableReference")
        require(objects[primary.get("BlueprintIdentifier")] == targets[app], "Scheme target mismatch")
        if live:
            tests = {e.find("BuildableReference").get("BlueprintName")
                     for e in scheme.findall(".//TestableReference[@skipped='NO']")}
            require(tests == {"LagoonTests", "LagoonUITests"}, "Missing test bundle")
        phases = [objects[k] for k in targets[app]["buildPhases"]]
        embedded = [objects[objects[k]["fileRef"]]["path"] for phase in phases
                    if phase.get("dstSubfolderSpec") == "13" for k in phase["files"]]
        require(embedded == (["LagoonActivity.appex"] if live else []), f"Incorrect {app} extension")
        configs = objects[targets[app]["buildConfigurationList"]]["buildConfigurations"]
        for config in configs:
            settings = objects[config]["buildSettings"]
            require(("LAGOON_LIVE" in settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")) == live
                    and ("INFOPLIST_KEY_NSSupportsLiveActivities" in settings) == live, "Wrong Live flag")
            require("CODE_SIGN_ENTITLEMENTS" not in settings, "Unexpected signing capability")
    for target, expected in {
        "Lagoon": {"Lagoon", "Resources", "ActivityShared"},
        "LagoonCore": {"Lagoon", "Resources"},
        "LagoonActivity": {"LagoonActivity", "ActivityShared", "ActivityResources"},
        "LagoonTests": {"LagoonTests"}, "LagoonUITests": {"LagoonUITests"},
    }.items():
        sources = {objects[k]["path"] for k in targets[target]["fileSystemSynchronizedGroups"]}
        require(sources == expected, f"{target} has unexpected sources or fixture exposure")
    require(not targets["LagoonActivity"]["packageProductDependencies"], "Extension imports SSH dependencies")
    package = objects[project["packageReferences"][0]]
    lock = json.loads((PROJECT / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved").read_bytes())
    require(all(re.fullmatch(r"[a-f0-9]{40}", pin["state"]["revision"]) for pin in lock["pins"]),
            "Unpinned Swift dependency")
    nio = next(p for p in lock["pins"] if p["identity"] == "swift-nio")
    require(package["requirement"] == {"kind": "exactVersion", "version": nio["state"]["version"]}
            and package["repositoryURL"] == nio["location"], "Check SwiftNIO pins")
    for path in ("Resources", "ActivityResources"):
        privacy = plistlib.loads((IOS / path / "PrivacyInfo.xcprivacy").read_bytes())
        require(privacy["NSPrivacyTracking"] is False and not privacy["NSPrivacyTrackingDomains"],
                "Unexpected tracking")
    app = plistlib.loads((IOS / "Config/App.plist").read_bytes())
    require("NSAppTransportSecurity" not in app and app["UIBackgroundModes"] == ["fetch"],
            "Unexpected transport exception or background mode")
    require(app["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"], "Missing window support")
    require(app["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == ["lagoon"], "Missing Lagoon routes")
    for locale in ("en", "zh-Hans"):
        strings = (IOS / "Resources" / f"{locale}.lproj/InfoPlist.strings").read_text()
        for key in ("NSLocalNetworkUsageDescription", "NSFaceIDUsageDescription"):
            require(app[key] and key in strings, f"Missing {key} for {locale}")
    icon = (IOS / "Resources/Assets.xcassets/AppIcon.appiconset/Lagoon.png").read_bytes()
    require(icon[:8] == b"\x89PNG\r\n\x1a\n" and struct.unpack(">IIBB", icon[16:26]) == (1024, 1024, 8, 2),
            "App icon must be a 1024px opaque RGB PNG")
    print("Project, schemes, target isolation, Swift pins and resources verified")


def check_ipa(file, variant, version, build):
    live = variant == "Live"
    root = "Payload/Lagoon.app/"
    plugin = root + "PlugIns/LagoonActivity.appex/"
    with zipfile.ZipFile(file) as ipa:
        require(ipa.testzip() is None, "Invalid ZIP checksum")
        names = ipa.namelist()
        require(len(set(names)) == len(names), "Duplicate archive entries")
        for name in names:
            path = PurePosixPath(name)
            require(not stat.S_ISLNK(ipa.getinfo(name).external_attr >> 16), "Unexpected symbolic link")
            require((name == "Payload/" or name.startswith(root)) and ".." not in path.parts,
                    "Unexpected archive path")
            require(not any(p in {"_CodeSignature", "Loopback.json", "embedded.mobileprovision"}
                            or p.endswith((".xctest", ".entitlements", "-contract.json", ".p12", ".pem"))
                            for p in path.parts), "Signing material or test data in app")
            if name.startswith(root + "PlugIns/"):
                require(live and (name == root + "PlugIns/" or name.startswith(plugin)), "Unexpected plug-in")
        require([n for n in names if n.endswith(".appex/Info.plist")] == ([plugin + "Info.plist"] if live else []),
                "Unexpected extension count")

        def bundle(directory):
            info = plistlib.loads(ipa.read(directory + "Info.plist"))
            require(info["CFBundleShortVersionString"] == version.split("-")[0]
                    and info["CFBundleVersion"] == build and info["LagoonVersion"] == version,
                    "Incorrect version in archive")
            require(info.get("DTPlatformName") == "iphoneos" and info.get("MinimumOSVersion") == "17.0"
                    and set(info["UIDeviceFamily"]) == {1, 2},
                    "Expected universal iOS device build")
            require("aps-environment" not in info and "remote-notification" not in info.get("UIBackgroundModes", []),
                    "Unexpected APNs dependency")
            require(info["CFBundleExecutable"] == PurePosixPath(info["CFBundleExecutable"]).name,
                    "Executable must be inside its bundle")
            executable = ipa.getinfo(directory + info["CFBundleExecutable"])
            require((executable.external_attr >> 16) & stat.S_IXUSR and executable.file_size > 0, "Bad executable")
            require(directory + "PrivacyInfo.xcprivacy" in names, "Privacy manifest missing")
            return info

        app = bundle(root)
        require(app.get("BGTaskSchedulerPermittedIdentifiers") == [app["CFBundleIdentifier"] + ".refresh"],
                "Mismatched refresh identifier")
        require(root + "ThirdPartyNotices.txt" in names, "Missing transport notices")
        if live:
            require(app.get("NSSupportsLiveActivities") is True, "Missing Live support flag")
            widget = bundle(plugin)
            require(widget["CFBundleIdentifier"] == app["CFBundleIdentifier"] + ".activity"
                    and widget["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.widgetkit-extension",
                    "Invalid WidgetKit bundle")
        else:
            require("NSSupportsLiveActivities" not in app, "Core must be installable without WidgetKit")
    print(f"Verified unsigned {variant} package {file.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ipa", type=Path)
    parser.add_argument("--variant", choices=["Live", "Core"])
    parser.add_argument("--version")
    parser.add_argument("--build")
    args = parser.parse_args()
    if args.ipa:
        check_ipa(args.ipa, args.variant, args.version, args.build)
    else:
        check_project()
