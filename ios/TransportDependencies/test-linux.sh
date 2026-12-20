#!/usr/bin/env bash
# Linux integration path for the production transport and all platform-independent suites.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ $(uname -sm) != "Linux x86_64" || $# -ne 1 || "$1" != /* || "$1" == '/' || "$1" == *[[:space:]]* ]]; then
  echo 'Usage on Linux x86_64: bash ios/TransportDependencies/test-linux.sh /absolute/scratch/path' >&2
  exit 2
fi
mkdir -p "$1"
root=$(cd "$1" && pwd -P)
if [[ "$root" == "$PWD" || "$root" == "$PWD/"* || "$root" == /tmp/* ]]; then
  echo 'Choose a local scratch directory outside the repository and /tmp.' >&2
  exit 2
fi
df -h "$root"
if (( $(df -Pk "$root" | awk 'NR==2 {print $4}') < 20 * 1024 * 1024 )); then
  echo 'Insufficient local build space' >&2
  exit 2
fi
export BUILD_SCRATCH_ROOT="$root" TMPDIR="$root/tmp" PYTHONDONTWRITEBYTECODE=1 PIP_CACHE_DIR="$root/pip"
mkdir -p "$TMPDIR"
dep=ios/TransportDependencies
version=$(sha256sum "$dep/prepare.sh" | cut -d ' ' -f 1)
if [[ ! -f "$root/linux/lib/libssh2.a" || ! -f "$root/linux/lib/libcrypto.a" || ! -f "$root/linux/include/module.modulemap" ||
      ! -f "$root/linux/.version" || $(cat "$root/linux/.version") != "$version" ]]; then
  bash "$dep/prepare.sh" "$root"
  printf '%s\n' "$version" > "$root/linux/.version"
fi
python3 -m venv "$root/fixture-venv"
python="$root/fixture-venv/bin/python"
"$python" -m pip install --disable-pip-version-check --only-binary=:all: \
  --require-hashes -r scripts/ios/requirements.txt

# Keep the real paths relative to #filePath, including shared Android contract fixtures.
copy=$(mktemp -d "$root/test-sources.XXXXXXXX")
mkdir -p "$copy"/{app/src/test,docs,ios/Lagoon,ios/LagoonTests}
cp -R app/src/test/resources "$copy/app/src/test/"
cp docs/task-event-contract.json "$copy/docs/"
cp -R ios/Lagoon/{Adapters,Domain,Native,Runtime} "$copy/ios/Lagoon/"
mkdir -p "$copy/ios/Lagoon/Transport"
cp ios/Lagoon/Transport/*.swift "$copy/ios/Lagoon/Transport/"
cp -R ios/LagoonTests/{Adapters,Contracts,Transport} "$copy/ios/LagoonTests/"
cp -R "$root/linux/include" "$copy/ios/CLibSSH2"
cp "$dep/LinuxPackage.swift" "$copy/ios/Package.swift"
cp ios/Lagoon.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved "$copy/ios/"
export LAGOON_LOOPBACK_PATH="$copy/Loopback.json"

"$python" scripts/ios/loopback.py --unit "$LAGOON_LOOPBACK_PATH" -- \
  swift test --package-path "$copy/ios" --scratch-path "$root/portable-build" \
    --cache-path "$root/cache" --config-path "$root/config" --security-path "$root/security" \
    --disable-automatic-resolution -j 3 -Xlinker "-L$root/linux/lib"
