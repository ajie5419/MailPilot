#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODULE_CACHE="${TMPDIR:-/tmp}/mailpilot-clang-module-cache"
mkdir -p "$MODULE_CACHE"
cd "$ROOT_DIR"

fail() {
  printf 'LINT FAIL: %s\n' "$1" >&2
  exit 1
}

echo "[1/7] Checking forbidden SwiftUI patterns (@State macro, MenuBarExtra)..."
if grep -rnE '@State\b' Sources/MailPilotApp/*.swift >/dev/null 2>&1; then
  grep -rnE '@State\b' Sources/MailPilotApp/*.swift >&2
  fail "Bare swiftc lacks SwiftUIMacros plugin; use @StateObject with an ObservableObject holder instead of @State."
fi
if grep -rnE '\bMenuBarExtra\s*\(' Sources/MailPilotApp/*.swift >/dev/null 2>&1; then
  grep -rnE '\bMenuBarExtra\s*\(' Sources/MailPilotApp/*.swift >&2
  fail "MenuBarExtra causes AppGraph infinite recursion on macOS 27; use AppKit NSStatusItem in MailPilotAppDelegate."
fi

echo "[2/7] Checking strictly read-only SQLite access for Apple Mail Envelope Index..."
if ! grep -q 'SQLITE_OPEN_READONLY' Sources/MailPilotCore/EnvelopeIndexReader.swift; then
  fail "EnvelopeIndexReader.swift must open Envelope Index with SQLITE_OPEN_READONLY."
fi
if grep -nE 'SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE|\bsqlite3_open\s*\(' Sources/MailPilotCore/EnvelopeIndexReader.swift >/dev/null 2>&1; then
  grep -nE 'SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE|\bsqlite3_open\s*\(' Sources/MailPilotCore/EnvelopeIndexReader.swift >&2
  fail "EnvelopeIndexReader.swift must never open Apple Mail's Envelope Index in read-write mode."
fi
OTHER_RW="$(grep -rnE 'SQLITE_OPEN_READWRITE|\bsqlite3_open\s*\(' Sources/MailPilotCore/*.swift Sources/MailPilotApp/*.swift | grep -v 'Sources/MailPilotCore/BodySearchIndex.swift' || true)"
if [[ -n "$OTHER_RW" ]]; then
  printf '%s\n' "$OTHER_RW" >&2
  fail "Only BodySearchIndex.swift may open a read-write SQLite database in Sources/."
fi

echo "[3/7] Checking ChatGPT protocol safety (no store: true, loopback OAuth callback)..."
if grep -rnE 'store\s*[:=]\s*true' Sources/MailPilotCore/ChatGPT*.swift >/dev/null 2>&1; then
  grep -rnE 'store\s*[:=]\s*true' Sources/MailPilotCore/ChatGPT*.swift >&2
  fail "ChatGPT subscription requests must keep store: false."
fi
if ! grep -q '127.0.0.1' Sources/MailPilotCore/ChatGPTCallbackServer.swift; then
  fail "ChatGPTCallbackServer.swift must bind strictly to loopback 127.0.0.1."
fi

echo "[4/7] Checking all SF Symbol literals against macOS catalog..."
swift -e '
import AppKit
import Foundation

let fm = FileManager.default
let dir = CommandLine.arguments[1]
let regex = try! NSRegularExpression(pattern: #"(?:systemName|systemImage):\s*"([A-Za-z0-9._-]+)""#)
var checked = 0
var invalid: [(String, String)] = []
for file in try! fm.contentsOfDirectory(atPath: dir).sorted() where file.hasSuffix(".swift") {
    let text = try! String(contentsOfFile: "\(dir)/\(file)", encoding: .utf8)
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    for m in regex.matches(in: text, range: range) {
        guard let r = Range(m.range(at: 1), in: text) else { continue }
        let sym = String(text[r])
        checked += 1
        if NSImage(systemSymbolName: sym, accessibilityDescription: nil) == nil {
            invalid.append((file, sym))
        }
    }
}
if !invalid.isEmpty {
    for (f, s) in invalid {
        FileHandle.standardError.write(Data("INVALID SF SYMBOL: \(f): \(s)\n".utf8))
    }
    exit(1)
}
print("Verified \(checked) SF Symbol literals.")
' "$ROOT_DIR/Sources/MailPilotApp"

echo "[5/7] Checking auto_sync.sh rejects unignored in-repo MAILPILOT_SYNC_LOG..."
TMP_SYNC_REPO="$(mktemp -d "${TMPDIR:-/tmp}/mailpilot-lint-sync.XXXXXX")"
trap 'rm -rf "$TMP_SYNC_REPO"' EXIT
git -C "$TMP_SYNC_REPO" init -q
if MAILPILOT_REPO_DIR="$TMP_SYNC_REPO" MAILPILOT_SYNC_LOG="$TMP_SYNC_REPO/unignored.log" ./scripts/auto_sync.sh >/dev/null 2>&1; then
  fail "auto_sync.sh must reject an unignored MAILPILOT_SYNC_LOG inside the repository."
fi
if [[ -e "$TMP_SYNC_REPO/unignored.log" ]]; then
  fail "auto_sync.sh created unignored.log inside the repository before rejecting it."
fi
rm -rf "$TMP_SYNC_REPO"
trap - EXIT

echo "[6/7] Typechecking app sources with -warnings-as-errors..."
swiftc \
  -typecheck \
  -warnings-as-errors \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -module-cache-path "$MODULE_CACHE" \
  -lsqlite3 \
  -framework SwiftUI \
  -framework AppKit \
  -framework CoreServices \
  -framework Security \
  -framework Network \
  -framework WebKit \
  -framework UserNotifications \
  -framework PDFKit \
  -framework Vision \
  -framework ServiceManagement \
  Sources/MailPilotCore/*.swift \
  Sources/MailPilotApp/*.swift

echo "[7/7] Typechecking test runner with -warnings-as-errors..."
swiftc \
  -typecheck \
  -warnings-as-errors \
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
  Sources/MailPilotCore/*.swift \
  Tests/StandaloneTestRunner.swift \
  Tests/ChatGPTTests.swift

echo "ALL 7 LINT CHECKS PASSED"
