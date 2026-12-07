#!/usr/bin/env bash
#
# Builds and runs the Maccy and core unit tests as a standalone macOS CLI binary.
#

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SOURCES=(
    "$ROOT_DIR/boringNotch/models/MaccyModels.swift"
    "$ROOT_DIR/boringNotch/models/OrviosModels.swift"
    "$ROOT_DIR/boringNotch/managers/MaccySQLiteReader.swift"
    "$ROOT_DIR/boringNotch/managers/OmniaVerificationCodes.swift"
    "$ROOT_DIR/boringNotchTests/MaccyAndCoreTests.swift"
)

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: Maccy and core tests need macOS (Foundation and SQLite3)." >&2
    exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found. Install Xcode or Xcode Command Line Tools." >&2
    exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maccy-core-tests.XXXXXX")"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

BINARY="$WORK_DIR/maccy-core-tests"

echo "Compiling Maccy and core tests..."
swiftc \
    -swift-version 5 \
    -parse-as-library \
    -lsqlite3 \
    -module-name MaccyAndCoreCLITests \
    -module-cache-path "$WORK_DIR/module-cache" \
    "${SOURCES[@]}" \
    -o "$BINARY"

echo "Running Maccy and core tests..."
"$BINARY"
