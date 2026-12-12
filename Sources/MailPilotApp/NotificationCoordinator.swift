import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif

protocol NotificationInbox: Sendable {
    func latestInboxID() async throws -> Int64
    func unread(after id: Int64, limit: Int) async throws -> [MailMessageSummary]
}

extension EnvelopeIndexReader: NotificationInbox {
    func latestInboxID() async throws -> Int64 {
        try await Task.detached(priority: .utility) { try self.fetchMaxInboxRowID() }.value
    }

    func unread(after id: Int64, limit: Int) async throws -> [MailMessageSummary] {
        try await Task.detached(priority: .utility) {
            try self.fetchUnreadInboxMessages(afterRowID: id, limit: limit)
        }.value
    }
}

/// Keep one desktop summary per sync, without retaining an entire historical import.
struct IncomingMailBatch {
    private(set) var count = 0
    private(set) var latest: MailMessageSummary?
    private(set) var candidates: [MailMessageSummary] = []
    private let freshSince = Date().addingTimeInterval(-180)

    mutating func append(_ message: MailMessageSummary) {
        count += 1
        latest = message
        if count == 4 {
            candidates.removeAll { [freshSince] in $0.dateReceived < freshSince }
        }
        if count <= 3 || message.dateReceived >= freshSince { candidates.append(message) }
    }
}

@MainActor
final class NotificationCoordinator {
    private let lookback: Int64 = 150
    private let pageSize = 200
    private var baseline: Int64?
    private var watermark: Int64?
    private var seen = Set<Int64>()
    private var worker: Task<Void, Never>?
    private var followUp = false
    private(set) var generation: UInt64 = 0
    private let retryDelay: Duration

    init(retryDelay: Duration = .seconds(1)) {
        self.retryDelay = retryDelay
    }

    func reset() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        followUp = false
        baseline = nil
        watermark = nil
        seen.removeAll()
    }

    func suppressManualUnread(_ id: Int64) {
        if id > (watermark ?? 0) - lookback { seen.insert(id) }
    }

    func check(_ inbox: any NotificationInbox,
               deliver: @escaping @MainActor (IncomingMailBatch) async -> Void) {
        guard worker == nil else {
            followUp = true
            return
        }
        worker = Task { [weak self] in
            var backoff = 1
            while !Task.isCancelled {
                guard let self else { return }
                self.followUp = false
                do {
                    let batch = try await self.scan(inbox)
                    guard !Task.isCancelled else { return }
                    if batch.count > 0 { await deliver(batch) }
                    guard !Task.isCancelled else { return }
                    if !self.followUp {
                        self.worker = nil
                        return
                    }
                    backoff = 1
                } catch {
                    // A failed read may be the last WAL event. Retry even if the signature stays unchanged.
                    do { try await Task.sleep(for: self.retryDelay * backoff) } catch { return }
                    backoff = min(30, backoff * 2)
                }
            }
        }
    }

    func waitUntilIdle() async { await worker?.value }

    private func scan(_ inbox: any NotificationInbox) async throws -> IncomingMailBatch {
        if baseline == nil {
            let initial = try await inbox.latestInboxID()
            try Task.checkCancellation()
            baseline = initial
        }
        if watermark == nil, let baseline {
            // Preserve the original boundary across retries. Rows arriving during seeding are new.
            let existing = try await inbox.unread(after: max(0, baseline - lookback), limit: pageSize)
            try Task.checkCancellation()
            seen.formUnion(existing.lazy.map(\.id).filter { $0 <= baseline })
            watermark = baseline
        }

        var high = watermark ?? 0
        var cursor = max(0, high - lookback)
        var batch = IncomingMailBatch()
        var recent = Set<Int64>()
        var upperBound: Int64?
        while true {
            let page = try await inbox.unread(after: cursor, limit: pageSize)
            try Task.checkCancellation()
            for message in page {
                if let upperBound, message.id > upperBound { break }
                high = max(high, message.id)
                recent.insert(message.id)
                if !seen.contains(message.id) { batch.append(message) }
            }
            recent = recent.filter { $0 > high - lookback }
            guard page.count == pageSize, let last = page.last else { break }
            cursor = last.id
            // Bound a long scan even if Mail keeps importing while we page.
            if upperBound == nil {
                let maximum = try await inbox.latestInboxID()
                try Task.checkCancellation()
                upperBound = maximum
            }
            if let upperBound, cursor >= upperBound { break }
        }
        // Commit only after every page succeeded. A failed pass can safely replay from the old cursor.
        watermark = high
        seen.formUnion(recent)
        seen = seen.filter { $0 > high - lookback }
        return batch
    }
}
