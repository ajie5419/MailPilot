import Foundation
import SQLite3

/// Synthetic data only. Durations are diagnostics, while counts and results are
/// deterministic regression gates even on a busy shared CI host.
enum PerformanceTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func execute(_ sql: String, at url: URL) throws {
        var db: OpaquePointer?
        let status = sqlite3_open(url.path, &db)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure("Fixture SQL failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private static let schema = """
    CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
    CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
    CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
    CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER,
        sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
    CREATE INDEX received ON messages(date_received);
    INSERT INTO mailboxes VALUES (1, 'imap://BENCH/INBOX');
    INSERT INTO subjects VALUES (1, 'Synthetic');
    INSERT INTO addresses VALUES (1, 'bench@example.invalid', 'Test');
    """

    private static func elapsed(_ start: ContinuousClock.Instant) -> String {
        let d = start.duration(to: .now).components
        return String(format: "%.2f", Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
    }

    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("envelope.sqlite")
        try execute(schema + """
        WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<10000)
        INSERT INTO messages SELECT i,i,1,1,1700000000+i/4,0,0,0,1 FROM ids;
        """, at: url)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: url)
        let start = ContinuousClock.now
        var cursor: EnvelopeIndexReader.PageCursor?
        var visits = 0
        for page in 0..<50 {
            let result = try reader.fetchMessagePage(onlyInbox: true, limit: 200, after: cursor) { _ in
                visits += 1
                return true
            }
            let newest = Int64(10000 - page * 200)
            guard result.messages.map(\.id) == (0..<200).map({ newest - Int64($0) }),
                  result.hasMore == (page < 49) else { throw Failure("Unexpected page \(page)") }
            cursor = result.nextCursor
        }
        guard visits == 10049 else { throw Failure("Paging revisited candidates: \(visits)") }
        let pagination = elapsed(start)

        let fts = BodySearchIndex(databaseURL: root.appendingPathComponent("fts.sqlite"))
        let rows = (1...2000).map { (rowID: Int64($0), subject: "Test", sender: "Test", body: "keyword \($0)") }
        try await fts.upsertBatch(rows)
        let cold = ContinuousClock.now
        let ids = await fts.searchRowIDs(query: "keyword")
        let firstSearch = elapsed(cold)
        let warm = ContinuousClock.now
        for _ in 0..<20 {
            let hits = await fts.searchRowIDs(query: "keyword", limit: 200)
            guard hits == Array(ids.prefix(200)), hits.count == 200 else { throw Failure("Cached hit mismatch") }
        }
        let cachedSearch = elapsed(warm)
        try await concurrentReads(reader: reader, index: fts)
        try await indexRecovery(root: root)

        let report = """
        ### MailPilot synthetic performance (ms)
        | Workload | Elapsed |
        | --- | ---: |
        | 50 pages / 10,000 messages | \(pagination) |
        | First FTS query / 2,000 hits | \(firstSearch) |
        | 20 cached queries / 200 hits each | \(cachedSearch) |

        """
        print(report)
        if let path = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"],
           let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(report.utf8))
        }
    }

    private static func concurrentReads(reader: EnvelopeIndexReader, index: BodySearchIndex) async throws {
        let background = EnvelopeIndexReader(mailVersionURL: reader.mailVersionURL, databaseURL: reader.databaseURL)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask {
                    let batch = try background.fetchIndexableMessages(beforeRowID: Int64(10001 - i * 200), limit: 200)
                    guard batch.count == 200, batch.first?.id == Int64(10000 - i * 200) else {
                        throw Failure("Concurrent index page mismatch")
                    }
                }
                group.addTask {
                    let ids = await index.searchRowIDs(query: "keyword")
                    let page = try reader.fetchMessagePage(onlyInbox: true, searchQuery: "keyword",
                                                           bodyHitIDs: ids, limit: 200)
                    guard page.messages.count == 200, page.messages.first?.id == 2000 else {
                        throw Failure("Concurrent search crossed mailbox state")
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @MainActor
    private static func indexRecovery(root: URL) async throws {
        let url = root.appendingPathComponent("recover.sqlite")
        try execute("CREATE TABLE unrelated (id INTEGER);", at: url)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: url)
        let index = BodySearchIndex(databaseURL: root.appendingPathComponent("recover-fts.sqlite"))
        try await index.upsertBatch([(1, "Test", "Test", "kept"), (2, "Test", "Test", "stale")])
        let coordinator = BodyIndexCoordinator(index: index)
        let parser = EmlxParser(mailRootURL: root)
        coordinator.scheduleIndexing(visiblePriority: [], reader: reader, parser: parser)
        await coordinator.waitForCurrentSweep()
        let before = try await index.allIndexedRowIDs()
        guard coordinator.needsFullSweep, coordinator.errorMessage != nil, before.sorted() == [1, 2] else {
            throw Failure("Failed prune must preserve cache and report an incomplete sweep")
        }
        try execute(schema + "INSERT INTO messages VALUES (1,1,1,1,1700000000,0,0,0,1);", at: url)
        coordinator.retry(visiblePriority: [], reader: reader, parser: parser, onToast: { _ in })
        await coordinator.waitForCurrentSweep()
        let after = try await index.allIndexedRowIDs()
        guard !coordinator.needsFullSweep, coordinator.errorMessage == nil, after == [1] else {
            throw Failure("Retry must prune only confirmed stale rows and finish the sweep")
        }
    }
}
