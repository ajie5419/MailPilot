import Foundation
import OSLog

/// Opt-in local timings. The API deliberately accepts no message or query text.
struct PerformanceSpan: Sendable {
    enum Operation: String, Sendable {
        case firstList, reload, nextPage, search, body, translationPreparation
    }

    private static let enabled = ProcessInfo.processInfo.environment["MAILPILOT_PERF"] == "1"
    private static let logger = Logger(subsystem: "MailPilot", category: "Performance")
    private let operation: Operation
    private let start: ContinuousClock.Instant

    init?(_ operation: Operation) {
        guard Self.enabled else { return nil }
        self.operation = operation
        start = .now
    }

    func finish() {
        let elapsed = start.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        Self.logger.info("\(operation.rawValue, privacy: .public) ms=\(milliseconds, privacy: .public)")
    }
}
