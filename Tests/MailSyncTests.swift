import Foundation
import SQLite3

/// Pause a read until after a reconnect, as if SQLite were returning from a slow disk.
private actor SuspendedMailboxRead {
    private var release: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            release = continuation
            started?.resume()
            started = nil
        }
    }

    func waitForStart() async {
        if release != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func resume() {
        release?.resume()
        release = nil
    }
}

@MainActor
enum MailSyncTests {
    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("test.sqlite")
        var db: OpaquePointer?
        let status = sqlite3_open(file.path, &db)
        defer { sqlite3_close(db) }
        precondition(status == SQLITE_OK)
        func execute(_ sql: String) {
            let status = sqlite3_exec(db, sql, nil, nil, nil)
            precondition(status == SQLITE_OK, "Mail sync fixture SQL failed")
        }
        execute("""
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://TEST/INBOX');
            INSERT INTO messages VALUES (1,1,0,0,0);
            """)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: file)
        var available = true
        let sync = MailSyncCoordinator(discover: {
            guard available else { throw MailAccessError.mailDirectoryNotFound }
            return reader
        }, watch: { _, _ in nil })
        var counts: [Int] = []
        var failures = 0
        sync.onMailboxes = { counts.append($0.first?.unreadCount ?? -1) }
        sync.onFailure = { _ in failures += 1 }
        sync.connect()
        await sync.waitUntilIdle()
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(counts == [1], "unchanged WAL event should be skipped")

        sync.refresh(.automatic)
        for _ in 0..<10 { sync.refresh() }
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(counts == [1, 1], "only one forced follow-up, even when the last request was automatic")
        sync.canSkipUnchanged = { false }
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(counts.count == 3, "pending local edits require a reload")
        sync.canSkipUnchanged = { true }
        execute("UPDATE messages SET read=1")
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(counts == [1, 1, 1, 0], "changed signature refreshes unread counts")

        execute("""
            ALTER TABLE mailboxes RENAME TO original;
            CREATE VIEW mailboxes AS SELECT ROWID AS ROWID, ('x' LIKE 'x' ESCAPE 'xx') AS url FROM original;
            """)
        sync.refresh()
        await sync.waitUntilIdle()
        precondition(failures == 1 && counts.count == 4, "an interrupted mailbox read must not publish partial data")
        execute("DROP VIEW mailboxes; ALTER TABLE original RENAME TO mailboxes;")
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(counts.count == 5, "same signature retries after failed refresh")

        execute("""
            ALTER TABLE messages RENAME TO original_messages;
            CREATE VIEW messages AS SELECT ROWID AS ROWID, mailbox, ('x' LIKE 'x' ESCAPE 'xx') AS read,
                flagged, deleted FROM original_messages;
            """)
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(failures == 2 && counts.count == 5, "signature errors cannot masquerade as an empty database")
        execute("DROP VIEW messages; ALTER TABLE original_messages RENAME TO messages;")

        available = false
        sync.connect()
        precondition(sync.connection == nil && failures == 3, "failed discovery discards the old reader")
        available = true
        sync.refresh()
        await sync.waitUntilIdle()
        precondition(counts.count == 6 && sync.connection?.reader === reader, "manual refresh reconnects")
        try await stateSwaps(root: root)
        try await reconnectDuringRead(reader: reader)
    }

    /// Simulate Apple Mail committing both changes before the directory watcher fires.
    private static func stateSwaps(root: URL) async throws {
        let file = root.appendingPathComponent("swaps.sqlite")
        var db: OpaquePointer?
        let status = sqlite3_open(file.path, &db)
        defer { sqlite3_close(db) }
        precondition(status == SQLITE_OK)
        func execute(_ sql: String) {
            let status = sqlite3_exec(db, sql, nil, nil, nil)
            precondition(status == SQLITE_OK, "State swap SQL failed")
        }
        execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER);
            INSERT INTO mailboxes VALUES (1,'imap://TEST/INBOX'), (2,'imap://TEST/Archive');
            INSERT INTO messages VALUES (1,1,0,0,0), (65537,2,1,1,0);
            """)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: file)
        let sync = MailSyncCoordinator(discover: { reader }, watch: { _, _ in nil })
        var inboxCounts: [Int] = []
        sync.onMailboxes = { rows in
            inboxCounts.append(rows.first(where: { $0.id == 1 })?.unreadCount ?? -1)
        }
        sync.connect()
        await sync.waitUntilIdle()
        let initial = try reader.fetchChangeSignature()
        let independent = EnvelopeIndexReader(mailVersionURL: root, databaseURL: file)
        let otherSignature = try independent.fetchChangeSignature()
        precondition(initial != otherSignature, "Do not compare SQLite version counters across connections")
        execute("UPDATE messages SET read = 1 - read")
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        let readSwap = try reader.fetchChangeSignature()
        precondition(initial.unreadCount == readSwap.unreadCount && inboxCounts == [1, 0],
                     "Read swap must refresh the inbox even when total unread is unchanged")
        execute("UPDATE messages SET flagged = 1 - flagged")
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        let flagSwap = try reader.fetchChangeSignature()
        precondition(readSwap.flaggedCount == flagSwap.flaggedCount && inboxCounts == [1, 0, 0],
                     "Flag swap must refresh the list even when total flagged is unchanged")
        sync.refresh(.automatic)
        await sync.waitUntilIdle()
        precondition(inboxCounts.count == 3, "Repeated watcher events without a commit still skip reload")
    }

    private static func reconnectDuringRead(reader: EnvelopeIndexReader) async throws {
        let gate = SuspendedMailboxRead()
        let replacement = EnvelopeIndexReader(mailVersionURL: reader.mailVersionURL, databaseURL: reader.databaseURL)
        var current = reader
        let signature = try reader.fetchChangeSignature()
        let sync = MailSyncCoordinator(discover: { current }, watch: { _, _ in nil }, load: { source, _ in
            if source === reader { await gate.pause() }
            let mailbox = MailboxInfo(id: source === reader ? 1 : 2, url: "", displayName: "Inbox", unreadCount: 0)
            return (signature, [mailbox])
        })
        var delivered: [Int64] = []
        sync.onMailboxes = { delivered.append(contentsOf: $0.map(\.id)) }
        sync.connect()
        sync.refresh()
        await gate.waitForStart()
        // waitUntilIdle first captures the old task. The new connection must proceed independently.
        let reconnect = Task { @MainActor in
            current = replacement
            sync.connect()
            await sync.waitUntilIdle()
            await gate.resume()
        }
        await sync.waitUntilIdle()
        await reconnect.value
        precondition(delivered == [2], "a superseded read and its queued follow-up cannot publish on reconnect")
        print("Mail sync coalescing, recovery and reconnect tests passed")
    }
}
