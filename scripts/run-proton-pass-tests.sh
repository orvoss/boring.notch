#!/usr/bin/env bash
#
# Builds and runs the Proton Pass unit tests as a standalone macOS command-line
# program, without needing an Xcode test target.
#
# The test file is compiled with -DPROTONPASS_CLI_RUNNER together with the two
# production sources it exercises. SwiftUI, CryptoKit and Foundation are
# auto-linked from the default macOS SDK via the imports in those sources.
#
# Usage: scripts/run-proton-pass-tests.sh
# Exit status: 0 when every test passes, non-zero on failure or build error.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SOURCES=(
    "$ROOT_DIR/boringNotch/models/ProtonPassModels.swift"
    "$ROOT_DIR/boringNotch/managers/ProtonPassCLIService.swift"
    "$ROOT_DIR/boringNotchTests/ProtonPassTests.swift"
)

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: the Proton Pass tests need macOS (SwiftUI, CryptoKit and Darwin)." >&2
    exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found. Install Xcode or the Xcode Command Line Tools (xcode-select --install)." >&2
    exit 1
fi

for source in "${SOURCES[@]}"; do
    if [[ ! -f "$source" ]]; then
        echo "error: missing source file: $source" >&2
        exit 1
    fi
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/proton-pass-tests.XXXXXX")"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

BINARY="$WORK_DIR/proton-pass-tests"

echo "Compiling Proton Pass tests..."
swiftc \
    -swift-version 5 \
    -parse-as-library \
    -DPROTONPASS_CLI_RUNNER \
    -module-name ProtonPassCLITests \
    -module-cache-path "$WORK_DIR/module-cache" \
    "${SOURCES[@]}" \
    -o "$BINARY"

echo "Running Proton Pass tests..."
"$BINARY"
