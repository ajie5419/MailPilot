#!/usr/bin/env bash
# Sourced from the project root by build, test, and lint (macOS Bash 3.2).
MAILPILOT_ARCH="$(uname -m)"
case "$MAILPILOT_ARCH" in
  arm64|x86_64) ;;
  *) echo "Unsupported Mac architecture: $MAILPILOT_ARCH" >&2; exit 1 ;;
esac
SWIFT_TARGET="${MAILPILOT_ARCH}-apple-macosx14.0"
MODULE_CACHE="${TMPDIR:-/tmp}/mailpilot-clang-module-cache"
mkdir -p "$MODULE_CACHE"
COMMON_FLAGS=(
  -parse-as-library -target "$SWIFT_TARGET" -module-cache-path "$MODULE_CACHE"
  -lsqlite3 -framework AppKit -framework CoreServices -framework Security
  -framework Network -framework PDFKit -framework Vision
)
APP_FLAGS=("${COMMON_FLAGS[@]}" -framework SwiftUI -framework WebKit
           -framework UserNotifications -framework ServiceManagement)
APP_SOURCES=(Sources/MailPilotCore/*.swift Sources/MailPilotApp/*.swift)
TEST_SOURCES=(
  Sources/MailPilotCore/*.swift
  Sources/MailPilotApp/ComposeDraftState.swift
  Sources/MailPilotApp/ComposeCoordinator.swift
  Sources/MailPilotApp/BoundedLRUCache.swift
  Sources/MailPilotApp/AIResultCache.swift
  Sources/MailPilotApp/AIContentProcessor.swift
  Sources/MailPilotApp/DefaultsStore.swift
  Sources/MailPilotApp/PerformanceSpan.swift
  Sources/MailPilotApp/AIAssistantController.swift
  Sources/MailPilotApp/MessageSnippetStore.swift
  Sources/MailPilotApp/MailListQuery.swift
  Sources/MailPilotApp/BodyIndexCoordinator.swift
  Sources/MailPilotApp/NotificationCoordinator.swift
  Sources/MailPilotApp/MailSyncCoordinator.swift
  Tests/MailSyncTests.swift
  Tests/NotificationTests.swift
  Tests/StandaloneTestRunner.swift
  Tests/ChatGPTTests.swift
  Tests/PerformanceTests.swift
)
