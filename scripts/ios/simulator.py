"""Exercise the same production app through two disposable iOS 27 simulators."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from verify import ROOT, require


def captured(*args):
    return subprocess.check_output(args, text=True).strip()


def device_type(devices, family):
    preferred = {"iPhone": "iPhone 17", "iPad": "iPad Pro 13-inch"}
    for runtime, entries in sorted(devices.items(), reverse=True):
        if ".iOS-27-" not in runtime:
            continue
        choices = [d for d in entries if d["name"].startswith(family + " ")
                   and d["isAvailable"] and "Duo" not in d["name"]]
        if choices:
            device = max(choices, key=lambda d: (d["name"] == preferred[family],
                                                 d["name"].startswith(preferred[family])))
            print(f"Using {runtime}, {device['name']}", flush=True)
            return device["deviceTypeIdentifier"], runtime
    raise RuntimeError(f"No iOS 27 {family} runtime available on this runner")


def check_results(nodes):
    def cases(items):
        for item in items:
            if item.get("nodeType") == "Test Case":
                yield item
            yield from cases(item.get("children", []))

    results = list(cases(nodes))
    passed = [case["nodeIdentifier"] for case in results if case["result"] == "Passed"]
    require(len(passed) == len(results), "A test failed or was skipped")
    for expected in ("testConnectedJourney", "testSSHOpenCode"):
        require(any(expected in name for name in passed), f"Missing required test: {expected}")
    print(f"{len(passed)} tests passed, including both connected tests", flush=True)


def test_commands(common, device, result):
    # Compile before booting a fresh device. A cold simulator and the Swift
    # compiler competing for memory can exhaust the first SSH deadline.
    return [
        [*common, "-jobs", "2", "build-for-testing"],
        ["xcrun", "simctl", "bootstatus", device, "-b"],
        [*common, "-resultBundlePath", result, "test-without-building"],
    ]


def test_family(base, snapshot, devices, family):
    kind, runtime = device_type(devices, family)
    device = captured("xcrun", "simctl", "create", "Lagoon " + family, kind, runtime)
    try:
        source = snapshot / "ios"
        result = snapshot / (family + ".xcresult")
        command = [
            sys.executable, ROOT / "scripts/ios/loopback.py",
            "--unit", source / "LagoonTests/Loopback.json",
            "--ui", source / "LagoonUITests/Loopback.json",
            "--simulator", device, result, "--",
            "xcodebuild", "-project", source / "Lagoon.xcodeproj",
            "-scheme", "Lagoon", "-configuration", "Debug",
            "-destination", "platform=iOS Simulator,id=" + device,
            "-derivedDataPath", snapshot / "DerivedData",
            "-clonedSourcePackagesDirPath", base / "SourcePackages",
            "-onlyUsePackageVersionsFromResolvedFile", "-parallel-testing-enabled", "NO",
            "LAGOON_SSH_ROOT=" + os.environ.get("LAGOON_SSH_ROOT", str(base / "ssh")),
        ]
        subprocess.run(command, check=True, timeout=1380)
        results = captured("xcrun", "xcresulttool", "get", "test-results", "tests",
                           "--format", "json", "--path", result)
        check_results(json.loads(results)["testNodes"])
    finally:
        # This UUID was created above. Never reset or remove an existing developer simulator.
        subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)
        subprocess.run(["xcrun", "simctl", "delete", device], check=True)


def main(base):
    devices = json.loads(captured("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
    # Only test bundles see Loopback.json. No credentials or derived data are
    # written into the source tree or the checkout used for Release archives.
    with tempfile.TemporaryDirectory(prefix="tests-", dir=base) as folder:
        copy = Path(folder)
        shutil.copytree(ROOT / "ios", copy / "ios", ignore=shutil.ignore_patterns(
            ".build", ".swiftpm", "DerivedData", "xcuserdata", "Loopback.json"))
        resources = Path("app/src/test/resources")
        shutil.copytree(ROOT / resources, copy / resources)
        (copy / "docs").mkdir()
        shutil.copyfile(ROOT / "docs/task-event-contract.json", copy / "docs/task-event-contract.json")
        for family in ("iPhone", "iPad"):
            test_family(base, copy, devices, family)


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
