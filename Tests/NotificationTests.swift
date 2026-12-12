import Foundation
import SQLite3

private actor TestInbox: NotificationInbox {
    private var ids = Set<Int64>(1...150)
    private var failMaximum = true
    private var failSeed = true
    private var failSecondPage = true

    func latestInboxID() throws -> Int64 {
        if failMaximum {
            failMaximum = false
            throw CocoaError(.fileReadUnknown)
        }
        return ids.max() ?? 0
    }

    func unread(after id: Int64, limit: Int) throws -> [MailMessageSummary] {
        if failSeed {
            failSeed = false
            // A real arrival between the maximum query and the seed query must not become history.
            ids.formUnion(151...230)
            throw CocoaError(.fileReadUnknown)
        }
        if id == 200 && failSecondPage {
            failSecondPage = false
            throw CocoaError(.fileReadUnknown)
        }
        return ids.sorted().filter { $0 > id }.prefix(limit).map { row in
            let fresh = row == 151 || row > 230
            return MailMessageSummary(id: row, messageIDHeader: nil, subject: "message",
                senderAddress: "", senderName: "", dateReceived: fresh ? Date() : .distantPast,
                isRead: false, isFlagged: false, mailboxID: 1, mailboxName: "Inbox")
        }
    }

    func add(_ rows: ClosedRange<Int64>) { ids.formUnion(rows) }
}

@MainActor
enum NotificationTests {
    /// Use the standalone runner's temporary Gmail fixture, never the user's Envelope Index.
    static func testDelayedLabels(fixtureURL: URL) async {
        let inbox = EnvelopeIndexReader(mailVersionURL: fixtureURL.deletingLastPathComponent(), databaseURL: fixtureURL)
        let coordinator = NotificationCoordinator()
        var delivered: [Int64] = []
        func scan() async {
            coordinator.check(inbox) { batch in delivered.append(contentsOf: batch.candidates.map(\.id)) }
            await coordinator.waitUntilIdle()
        }
        func change(_ sql: String) {
            var db: OpaquePointer?
            let status = sqlite3_open_v2(fixtureURL.path, &db, SQLITE_OPEN_READWRITE, nil)
            defer { sqlite3_close(db) }
            precondition(status == SQLITE_OK && sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        await scan()
        change("""
            INSERT INTO messages VALUES (101, 1000, 10, 20, 1700000000, 0, 0, 0, 2);
            INSERT INTO messages VALUES (102, 1001, 10, 20, 1700000000, 0, 0, 0, 2);
            INSERT INTO labels VALUES (102, 1);
            """)
        await scan()
        change("INSERT INTO labels VALUES (101, 1);")
        await scan()
        await scan()
        precondition(delivered == [102, 101], "Late Gmail label must be delivered exactly once")
    }

    static func run() async {
        let inbox = TestInbox()
        let coordinator = NotificationCoordinator(retryDelay: .milliseconds(1))
        var batches: [IncomingMailBatch] = []
        func check() {
            coordinator.check(inbox) { batch in batches.append(batch) }
        }
        check()
        await coordinator.waitUntilIdle()
        precondition(batches.count == 1 && batches[0].count == 80 && batches[0].latest?.id == 230,
                     "Retry seed and failed second page without skipping or duplicating the 80 arrivals")
        precondition(batches[0].candidates.map(\.id) == [151], "Fresh OTP before the last three survives grouping")

        for id in 231...235 { coordinator.suppressManualUnread(Int64(id)) }
        await inbox.add(231...235)
        check()
        await coordinator.waitUntilIdle()
        precondition(batches.count == 1, "Manual unread echoes must not trigger a new banner")

        await inbox.add(237...637)
        coordinator.check(inbox) { batch in
            batches.append(batch)
            await inbox.add(636...639)
            check()
            check()
        }
        // The delivery callback is reused for the coalesced pass.
        await coordinator.waitUntilIdle()
        precondition(batches.map(\.count) == [80, 401, 2], "Multiple full pages and overlapping checks")
        precondition(batches.last?.candidates.map(\.id) == [638, 639], "Small batches keep individual messages")
        await inbox.add(640...642)
        check()
        coordinator.reset()
        check()
        await coordinator.waitUntilIdle()
        precondition(batches.count == 3, "Reset discards pending checks and seeds existing mail silently")
        await inbox.add(630...643)
        check()
        await coordinator.waitUntilIdle()
        precondition(batches.last?.candidates.map(\.id) == [643], "New session still detects arrivals")
        print("Notification recovery and batching tests passed")
    }
}
