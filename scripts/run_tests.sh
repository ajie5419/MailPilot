#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODULE_CACHE="${TMPDIR:-/tmp}/mailpilot-clang-module-cache"
# Concurrent worktrees must never execute another checkout's test binary.
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mailpilot-core-tests.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
TEST_BIN="$TEST_DIR/runner"

mkdir -p "$MODULE_CACHE"
cd "$ROOT_DIR"

swiftc \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -module-cache-path "$MODULE_CACHE" \
  -lsqlite3 \
  -framework AppKit \
  -framework CoreServices \
  -framework Security \
  -framework Network \
  -framework PDFKit \
  -framework Vision \
  -o "$TEST_BIN" \
  Sources/MailPilotCore/*.swift \
  Sources/MailPilotApp/ComposeDraftState.swift \
  Sources/MailPilotApp/ComposeCoordinator.swift \
  Sources/MailPilotApp/BoundedLRUCache.swift \
  Sources/MailPilotApp/AIResultCache.swift \
  Sources/MailPilotApp/AIContentProcessor.swift \
  Sources/MailPilotApp/MessageSnippetStore.swift \
  Sources/MailPilotApp/MailListQuery.swift \
  Tests/StandaloneTestRunner.swift \
  Tests/ChatGPTTests.swift

"$TEST_BIN"
