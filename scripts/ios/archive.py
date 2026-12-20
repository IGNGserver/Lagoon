"""Package unsigned Release IPAs from a review checkout or validated tag."""
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from verify import ROOT, PROJECT, check_ipa, require

sys.path.insert(0, str(ROOT / "scripts"))
from release_preflight import validate_notes, validate_tag


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def version_for(tag=None):
    if tag is None:
        return "0.1.0-dev." + git("rev-parse", "--short=12", "HEAD")
    require(validate_tag(tag), "Expected a Lagoon release tag")
    require(git("rev-parse", "refs/tags/" + tag + "^{commit}") == git("rev-parse", "HEAD"),
            "Release tag does not identify the checkout")
    validate_notes(tag, ROOT)
    return tag[1:]


def build_ipa(base, work, variant, version, build):
    scheme = "Lagoon" if variant == "Live" else "LagoonCore"
    archive = work / f"{scheme}.xcarchive"
    subprocess.run([
        "xcodebuild", "-quiet", "-project", PROJECT, "-scheme", scheme,
        "-configuration", "Release", "-destination", "generic/platform=iOS",
        "-archivePath", archive, "-derivedDataPath", work / "DerivedData",
        "-clonedSourcePackagesDirPath", base / "SourcePackages",
        "-onlyUsePackageVersionsFromResolvedFile",
        "LAGOON_SSH_ROOT=" + os.environ.get("LAGOON_SSH_ROOT", str(base / "ssh")),
        "MARKETING_VERSION=" + version.split("-")[0], "CURRENT_PROJECT_VERSION=" + build,
        "LAGOON_VERSION=" + version, "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
        "archive",
    ], check=True)
    payload = work / variant / "Payload"
    payload.mkdir(parents=True)
    app = payload / "Lagoon.app"
    subprocess.run(["ditto", archive / f"Products/Applications/{scheme}.app", app], check=True)
    for bundle in [app, *app.glob("PlugIns/*.appex")]:
        executable = plistlib.loads((bundle / "Info.plist").read_bytes())["CFBundleExecutable"]
        subprocess.run(["xcrun", "lipo", bundle / executable, "-verify_arch", "arm64"], check=True)
    ipa = work / f"Lagoon-iOS-{version}-{variant}.ipa"
    subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", payload, ipa], check=True)
    subprocess.run(["unzip", "-tq", ipa], check=True)
    check_ipa(ipa, variant, version, build)
    return ipa


def main(base, tag=None):
    build = os.environ.get("GITHUB_RUN_NUMBER", "1")
    require(re.fullmatch(r"[1-9][0-9]*", build), "Invalid build number")
    version = version_for(tag)
    output = base / "dist-ios"
    output.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="archive-", dir=base) as path:
        files = [build_ipa(base, Path(path), variant, version, build) for variant in ("Live", "Core")]
        sums = subprocess.check_output(["shasum", "-a", "256", *[p.name for p in files]], cwd=path)
        for file in files:
            file.replace(output / file.name)
        (output / "SHA256SUMS").write_bytes(sums)
    print(f"Unsigned IPAs and checksums: {output}")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(), *sys.argv[2:])
