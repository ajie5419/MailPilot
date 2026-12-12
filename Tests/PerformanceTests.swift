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
        try await continuousIndexing(root: root)
        try await automaticIndexing(root: root)

        try await changingHits(root: root)
        let smallSearch = try await searchPages(root: root, size: 10_000)
        let largeSearch = try await searchPages(root: root, size: 100_000)
        let report = """
        ### MailPilot synthetic performance (ms)
        | Workload | Elapsed |
        | --- | ---: |
        | 50 pages / 10,000 messages | \(pagination) |
        | First FTS query / 2,000 hits | \(firstSearch) |
        | 20 cached queries / 200 hits each | \(cachedSearch) |
        \(smallSearch)
        \(largeSearch)

        """
        print(report)
        if let path = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"],
           let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(report.utf8))
        }
    }

    /// Time the actual list path: complete FTS results, inbox and metadata filtering,
    /// date/ROWID pagination and hydration. Only deterministic results gate CI.
    private static func searchPages(root: URL, size: Int) async throws -> String {
        let url = root.appendingPathComponent("search-\(size).sqlite")
        try execute(schema + """
        INSERT INTO mailboxes VALUES (2, 'imap://BENCH/Archive');
        INSERT INTO subjects VALUES (2, 'benchmarkword');
        WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<\(size))
        INSERT INTO messages
        SELECT i,i,CASE WHEN i%5=0 THEN 2 ELSE 1 END,1,1700000000+i/4,0,0,0,
               CASE WHEN i%7=0 THEN 2 ELSE 1 END FROM ids;
        """, at: url)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: url)
        let fts = BodySearchIndex(databaseURL: root.appendingPathComponent("search-fts-\(size).sqlite"))
        for start in stride(from: 1, through: size, by: 1000) {
            let rows = (start...min(size, start + 999)).map { i in
                (rowID: Int64(i), subject: "Test", sender: "a", body: i % 2 == 0 ? "benchmarkword" : "other")
            }
            try await fts.upsertBatch(rows)
        }
        var expected: [Int64] = []
        for id in stride(from: size, through: 1, by: -1) {
            if id % 7 != 0 && (id % 2 == 0 || id % 5 == 0) { expected.append(Int64(id)) }
        }
        let start = ContinuousClock.now
        var cursor: EnvelopeIndexReader.PageCursor?
        var firstPage = ""
        for pageNumber in 0..<20 {
            let hits = await fts.searchRowIDs(query: "benchmarkword")
            let page = try reader.fetchMessagePage(onlyInbox: true, searchQuery: "benchmarkword",
                                                   bodyHitIDs: hits, limit: 200, after: cursor)
            if pageNumber == 0 { firstPage = elapsed(start) }
            let offset = pageNumber * 200
            guard hits.count == size / 2, page.messages.map(\.id) == Array(expected[offset..<(offset + 200)]),
                  page.hasMore, let next = page.nextCursor else {
                throw Failure("Mixed subject/body inbox search mismatch at page \(pageNumber)")
            }
            cursor = next
        }
        return "| \(size) messages / first page | \(firstPage) |\n| \(size) messages / 20 pages total | \(elapsed(start)) |"
    }

    /// Reuse a cursor while the body index changes, including a replacement with the same hit count.
    private static func changingHits(root: URL) async throws {
        let url = root.appendingPathComponent("changing-hits.sqlite")
        try execute(schema + """
        WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<600)
        INSERT INTO messages SELECT i,i,1,1,CASE WHEN i>3 THEN 1700000000 END,0,0,0,1 FROM ids;
        """, at: url)
        let reader = EnvelopeIndexReader(mailVersionURL: root, databaseURL: url)
        let index = BodySearchIndex(databaseURL: root.appendingPathComponent("changing-fts.sqlite"))
        let rows = (1...600).map { i in
            (rowID: Int64(i), subject: "Test", sender: "a", body: i % 2 == 0 ? "matchword" : "other")
        }
        try await index.upsertBatch(rows)
        let original = await index.searchRowIDs(query: "matchword")
        let first = try reader.fetchMessagePage(searchQuery: "matchword", bodyHitIDs: original, limit: 298)
        guard first.messages.last?.id == 6, let cursor = first.nextCursor else {
            throw Failure("Expected dated search cursor above null tail")
        }
        try await index.upsertBatch([(4, "Test", "a", "other"), (5, "Test", "a", "matchword")])
        let changed = await index.searchRowIDs(query: "matchword")
        let page = try reader.fetchMessagePage(searchQuery: "matchword", bodyHitIDs: changed, after: cursor)
        let empty = try reader.fetchMessagePage(searchQuery: "matchword", bodyHitIDs: [], after: cursor)
        let replay = try reader.fetchMessagePage(searchQuery: "matchword", bodyHitIDs: original, after: cursor)
        let filtered = try reader.fetchMessagePage(
            mailboxID: 1, onlyUnread: true, onlyWithAttachments: true,
            sinceDate: Date(timeIntervalSince1970: 1699999999), searchQuery: "matchword",
            bodyHitIDs: changed, fallbackAttachmentRowIDs: [2, 4, 5, 8], after: cursor
        )
        guard filtered.messages.map(\.id) == [5] else {
            throw Failure("Attachment, mailbox and date filters must still bind around the search cursor")
        }
        guard original.count == changed.count, page.messages.map(\.id) == [5, 2],
              empty.messages.isEmpty, replay.messages.map(\.id) == [4, 2] else {
            throw Failure("A cursor must use the current hits across dated and undated passes")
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
                    let hits = Array(ids.dropFirst(i))
                    let page = try reader.fetchMessagePage(onlyInbox: true, searchQuery: "keyword",
                                                           bodyHitIDs: hits, limit: 200)
                    guard page.messages.count == 200, page.messages.first?.id == Int64(2000 - i) else {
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

    @MainActor
    private static func continuousIndexing(root: URL) async throws {
        let mail = root.appendingPathComponent("continuous")
        let folder = mail.appendingPathComponent("INBOX.mbox/Data/Messages")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = mail.appendingPathComponent("envelope.sqlite")
        let reader = EnvelopeIndexReader(mailVersionURL: mail, databaseURL: url)
        let parser = EmlxParser(mailRootURL: mail)
        let index = BodySearchIndex(databaseURL: mail.appendingPathComponent("index.sqlite"))
        let coordinator = BodyIndexCoordinator(index: index)
        func write(_ id: Int, _ text: String, partial: Bool = false, offset: Double = 0) throws {
            let file = folder.appendingPathComponent("\(id)" + (partial ? ".partial.emlx" : ".emlx"))
            let body = "Content-Type: text/plain; charset=utf-8\r\n\r\n" + text
            try Data("\(body.utf8.count)\n\(body)\n".utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1700000000 + offset)],
                                                  ofItemAtPath: file.path)
        }
        func maintain() async {
            coordinator.scheduleIndexing(visiblePriority: [], reader: reader, parser: parser, maintenance: true)
            await coordinator.waitForCurrentSweep()
        }
        try execute(schema + """
        WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<205)
        INSERT INTO messages SELECT i,i,1,1,1700000000,0,0,0,1 FROM ids;
        """, at: url)
        try write(205, "originalword")
        try write(204, "partialword", partial: true)
        try write(203, "removedword")
        try write(1, "oldestword")
        coordinator.connect(reader: reader, parser: parser)
        await coordinator.waitForCurrentSweep()
        guard coordinator.indexedBodyCount == 4, !coordinator.needsFullSweep else {
            throw Failure("Initial scan should skip missing bodies and retain partial text")
        }
        try write(202, "delayedword")
        try write(204, "completeword")
        try write(205, "updatedword", offset: 0.25)
        try write(1, "rotatedword", offset: 1)
        try write(206, "newarrival")
        try write(407, "lastarrival")
        try execute("""
        UPDATE messages SET deleted=1 WHERE ROWID=203;
        WITH RECURSIVE ids(i) AS (SELECT 206 UNION ALL SELECT i+1 FROM ids WHERE i<407)
        INSERT INTO messages SELECT i,i,1,1,1700000000,0,0,0,1 FROM ids;
        """, at: url)
        let first = try reader.fetchIndexableMessages(afterRowID: 205, limit: 200)
        guard first.first?.id == 206, first.last?.id == 405 else { throw Failure("Arrival cursor skipped a page") }
        await maintain()
        guard await index.searchRowIDs(query: "delayedword") == [202],
              await index.searchRowIDs(query: "completeword") == [204],
              await index.searchRowIDs(query: "newarrival") == [206],
              await index.searchRowIDs(query: "removedword").isEmpty else {
            throw Failure("First pass must retry missing and partial bodies outside the history page and prune deletions")
        }
        await maintain()
        await maintain()
        guard await index.searchRowIDs(query: "lastarrival") == [407],
              await index.searchRowIDs(query: "updatedword") == [205],
              await index.searchRowIDs(query: "rotatedword") == [1],
              await index.searchRowIDs(query: "originalword").isEmpty,
              coordinator.indexedBodyCount == 6 else { throw Failure("Rolling history and subsecond updates") }

        try execute("ALTER TABLE messages RENAME TO offline;", at: url)
        await maintain()
        guard coordinator.errorMessage != nil, try await index.allIndexedRowIDs().count == 6 else {
            throw Failure("A failed maintenance read must preserve indexed content")
        }
        try execute("ALTER TABLE offline RENAME TO messages; DELETE FROM messages WHERE ROWID=1;", at: url)
        await maintain()
        guard coordinator.errorMessage == nil, coordinator.indexedBodyCount == 5 else {
            throw Failure("Maintenance must recover and publish a prune-only count")
        }
    }

    @MainActor
    private static func automaticIndexing(root: URL) async throws {
        let mail = root.appendingPathComponent("automatic")
        let folder = mail.appendingPathComponent("INBOX.mbox/Data/Messages")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = mail.appendingPathComponent("envelope.sqlite")
        try execute(schema + "INSERT INTO messages VALUES (1,1,1,1,1700000000,0,0,0,1);", at: url)
        let reader = EnvelopeIndexReader(mailVersionURL: mail, databaseURL: url)
        let parser = EmlxParser(mailRootURL: mail)
        let index = BodySearchIndex(databaseURL: mail.appendingPathComponent("index.sqlite"))
        let coordinator = BodyIndexCoordinator(index: index, maintenanceInterval: .milliseconds(30))
        coordinator.connect(reader: reader, parser: parser)
        await coordinator.waitForCurrentSweep()
        guard !coordinator.needsFullSweep, coordinator.indexedBodyCount == 0 else {
            throw Failure("Initial sweep of undownloaded body")
        }
        let text = "Content-Type: text/plain; charset=utf-8\r\n\r\nautomaticword"
        try Data("\(text.utf8.count)\n\(text)\n".utf8).write(to: folder.appendingPathComponent("1.emlx"))
        for _ in 0..<200 {
            if coordinator.indexedBodyCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await index.searchRowIDs(query: "automaticword") == [1] else {
            throw Failure("Idle mailbox should index delayed body without a UI or WAL event")
        }
        // A queued rebuild from the old connection must not clear the replacement's index.
        var obsoleteFeedback = false
        coordinator.rebuild(visiblePriority: [], reader: reader, parser: parser) { _ in obsoleteFeedback = true }
        coordinator.connect(reader: reader, parser: parser)
        await coordinator.waitForCurrentSweep()
        guard !obsoleteFeedback, !coordinator.needsFullSweep, coordinator.indexedBodyCount == 1 else {
            throw Failure("A reconnect supersedes a pending rebuild")
        }
        await withCheckedContinuation { continuation in
            coordinator.clear { _ in continuation.resume() }
        }
        try await Task.sleep(for: .milliseconds(150))
        guard try await index.allIndexedRowIDs().isEmpty else {
            throw Failure("Clearing the cache must stop the old maintenance loop")
        }
    }
}
