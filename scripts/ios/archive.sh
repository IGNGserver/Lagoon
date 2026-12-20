#!/usr/bin/env bash
# No provisioning profiles, signing identities, export options or publication steps.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PYTHONDONTWRITEBYTECODE=1
base="${RUNNER_TEMP:-${BUILD_SCRATCH_ROOT:-$HOME/.build}}/Lagoon/iOS"
mkdir -p "$base"
python3 scripts/ios/archive.py "$base" "$@"
