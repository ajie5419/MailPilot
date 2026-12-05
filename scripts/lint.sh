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

echo "[1/6] Checking forbidden SwiftUI patterns (@State macro, MenuBarExtra)..."
if grep -rnE '@State\b' Sources/MailPilotApp/*.swift >/dev/null 2>&1; then
  grep -rnE '@State\b' Sources/MailPilotApp/*.swift >&2
  fail "Bare swiftc lacks SwiftUIMacros plugin; use @StateObject with an ObservableObject holder instead of @State."
fi
if grep -rnE '\bMenuBarExtra\s*\(' Sources/MailPilotApp/*.swift >/dev/null 2>&1; then
  grep -rnE '\bMenuBarExtra\s*\(' Sources/MailPilotApp/*.swift >&2
  fail "MenuBarExtra causes AppGraph infinite recursion on macOS 27; use AppKit NSStatusItem in MailPilotAppDelegate."
fi

echo "[2/6] Checking strictly read-only SQLite access for Apple Mail Envelope Index..."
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

echo "[3/6] Checking the OAuth listener's local endpoint..."
# ChatGPTTests checks the serialized store flag; here check the bind itself.
if ! grep -Eq '^[[:space:]]*parameters\.requiredLocalEndpoint[[:space:]]*=[[:space:]]*\.hostPort\(host:[[:space:]]*\.ipv4\(\.loopback\),[[:space:]]*port:[[:space:]]*\.any\)' Sources/MailPilotCore/ChatGPTCallbackServer.swift; then
  fail "The ChatGPT callback listener must bind to IPv4 loopback."
fi

echo "[4/6] Checking all SF Symbol literals against macOS catalog..."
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

echo "[5/6] Typechecking app sources with -warnings-as-errors..."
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

echo "[6/6] Typechecking test runner with -warnings-as-errors..."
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

echo "ALL 6 LINT CHECKS PASSED"
