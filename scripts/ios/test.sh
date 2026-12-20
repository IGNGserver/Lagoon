#!/usr/bin/env bash
# Run connected tests with fresh simulators, private test bundles and SSH endpoints.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PYTHONDONTWRITEBYTECODE=1
base="${RUNNER_TEMP:-${BUILD_SCRATCH_ROOT:-$HOME/.build}}/Lagoon/iOS"
mkdir -p "$base"
python3 -m venv "$base/fixture-venv"
python="$base/fixture-venv/bin/python"
"$python" -m pip install --disable-pip-version-check --only-binary=:all: \
  --require-hashes -r scripts/ios/requirements.txt
"$python" scripts/ios/simulator.py "$base"
