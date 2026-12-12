#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Concurrent worktrees must never execute another checkout's test binary.
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mailpilot-core-tests.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
TEST_BIN="$TEST_DIR/runner"

cd "$ROOT_DIR"
./scripts/lint.sh --static
source scripts/swift_config.sh
swiftc "${COMMON_FLAGS[@]}" -o "$TEST_BIN" "${TEST_SOURCES[@]}"
"$TEST_BIN"
