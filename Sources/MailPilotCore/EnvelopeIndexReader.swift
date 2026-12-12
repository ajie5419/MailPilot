import Darwin
import Foundation
import SQLite3

/// Strictly read-only reader for Apple Mail's `Envelope Index` SQLite database.
/// Never writes to SQLite directly to avoid corrupting Mail.app's sync state.
public final class EnvelopeIndexReader: @unchecked Sendable {
    public struct ChangeSignature: Equatable, Sendable {
        public let maxRowID: Int64
        public let messageCount: Int64
        public let unreadCount: Int64
        public let flaggedCount: Int64
        public let mailboxChecksum: Int64
        public let labelsCount: Int64
        public let labelsChecksum: Int64
        // SQLite data_version is only comparable within the same connection.
        fileprivate let connectionID: UUID
        fileprivate let dataVersion: Int64
    }

    public struct PageCursor: Sendable {
        fileprivate let timestamp: Double?
        fileprivate let rowID: Int64
        fileprivate let bodyMatches: BodyMatches?
    }

    /// A cursor owns the lookup for its own result set. Array equality is constant time
    /// when the FTS cache returns the same copy-on-write storage, and checks content otherwise.
    fileprivate final class BodyMatches: Sendable {
        let source: [Int64]
        let ids: Set<Int64>

        init(_ source: [Int64]) {
            self.source = source
            ids = Set(source)
        }

        /// The reader lock covers registration, both date passes and removal. SQLite
        /// releases the retained context on removal, connection close or registration failure.
        func install(on db: OpaquePointer) throws {
            let flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_DIRECTONLY
            let status = sqlite3_create_function_v2(
                db, "mailpilot_body_hit", 1, flags, Unmanaged.passRetained(self).toOpaque(),
                { context, _, values in
                    guard let raw = sqlite3_user_data(context), let value = values?[0] else {
                        sqlite3_result_int(context, 0)
                        return
                    }
                    let matches = Unmanaged<BodyMatches>.fromOpaque(raw).takeUnretainedValue()
                    sqlite3_result_int(context, matches.ids.contains(sqlite3_value_int64(value)) ? 1 : 0)
                }, nil, nil,
                { raw in
                    if let raw { Unmanaged<BodyMatches>.fromOpaque(raw).release() }
                }
            )
            guard status == SQLITE_OK else {
                throw MailAccessError.queryFailed(message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public struct MessagePage: Sendable {
        public let messages: [MailMessageSummary]
        public let hasMore: Bool

        public let nextCursor: PageCursor?

        public init(messages: [MailMessageSummary], hasMore: Bool, nextCursor: PageCursor? = nil) {
            self.nextCursor = nextCursor
            self.messages = messages
            self.hasMore = hasMore
        }
    }

    private struct LabelTableInfo {
        let tableName: String
        let messageColumn: String
        let mailboxColumn: String
    }

    private struct MessageQuerySchema {
        let hasDeleted: Bool
        let dateCol: String
        let msgIDExpr: String
    }

    public let mailVersionURL: URL
    public let databaseURL: URL

    private let dbLock = NSLock()
    private var pooledDB: OpaquePointer?
    private var connectionID = UUID()
    private var pooledInode: UInt64?

    private let schemaLock = NSLock()
    private var cachedTableColumns: [String: Set<String>] = [:]
    private var cachedLabelTableResolved = false
    private var cachedLabelTable: LabelTableInfo?
    private var cachedAttachmentTableResolved = false
    private var cachedAttachmentMessageCol: String?
    private var mailboxMetaCache: [String: (displayName: String, accountID: String)] = [:]

    public init(mailVersionURL: URL, databaseURL: URL) {
        self.mailVersionURL = mailVersionURL
        self.databaseURL = databaseURL
    }

    deinit {
        if let db = pooledDB {
            sqlite3_close(db)
            pooledDB = nil
        }
    }

    /// Discovers the highest `~/Library/Mail/V*` directory containing `MailData/Envelope Index`.
    public static func discoverDefault() throws -> EnvelopeIndexReader {
        let baseURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mail", isDirectory: true)

        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: baseURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && (nsError.code == NSFileReadNoPermissionError || nsError.code == 257) {
                throw MailAccessError.fullDiskAccessRequired(path: baseURL.path)
            }
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPERM) {
                throw MailAccessError.fullDiskAccessRequired(path: baseURL.path)
            }
            throw MailAccessError.mailDirectoryNotFound
        }

        let versionDirs = contents
            .filter { $0.lastPathComponent.hasPrefix("V") }
            .compactMap { url -> (Int, URL)? in
                guard let num = Int(url.lastPathComponent.dropFirst()) else { return nil }
                return (num, url)
            }
            .sorted { $0.0 > $1.0 }

        for (_, versionURL) in versionDirs {
            let dbURL = versionURL
                .appendingPathComponent("MailData", isDirectory: true)
                .appendingPathComponent("Envelope Index", isDirectory: false)
            if FileManager.default.fileExists(atPath: dbURL.path) {
                return EnvelopeIndexReader(mailVersionURL: versionURL, databaseURL: dbURL)
            }
        }

        throw MailAccessError.mailDirectoryNotFound
    }

    /// Detect external commits even when messages exchange read or flagged states
    /// and all aggregate counts stay equal. No-op watcher events still compare equal.
    public func fetchChangeSignature() throws -> ChangeSignature {
        try withReadOnlyDB { db in
            // Sample before the aggregates: a concurrent commit can trigger a follow-up
            // refresh, but is never attributed to an older snapshot.
            let version = try prepareStatement("PRAGMA data_version;", on: db)
            defer { sqlite3_finalize(version) }
            guard try nextIndexRow(version, db) else {
                throw MailAccessError.queryFailed(message: "未能读取邮件数据库版本")
            }
            let dataVersion = sqlite3_column_int64(version, 0)
            let cols = inspectColumns(db: db, table: "messages")
            let labelTable = inspectLabelTable(db: db)
            let deletedWhere = cols.contains("deleted") ? "WHERE COALESCE(deleted, 0) = 0" : ""
            // Weight each mailbox assignment by (ROWID & 65535) + 1 so moving a read, unflagged message
            // between folders—or swapping two messages across folders—invalidates the signature.
            let mailboxChecksumExpr = cols.contains("mailbox")
                ? "COALESCE(SUM(COALESCE(mailbox, 0) * ((ROWID & 65535) + 1)), 0)"
                : "0"
            let sql = """
            SELECT COALESCE(MAX(ROWID), 0),
                   COUNT(*),
                   COALESCE(SUM(CASE WHEN COALESCE(read, 0) = 0 THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN COALESCE(flagged, 0) != 0 THEN 1 ELSE 0 END), 0),
                   \(mailboxChecksumExpr)
            FROM messages
            \(deletedWhere);
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            guard try nextIndexRow(stmt, db) else {
                throw MailAccessError.queryFailed(message: "未能读取邮件变更信息")
            }
            let maxRowID = sqlite3_column_int64(stmt, 0)
            let messageCount = sqlite3_column_int64(stmt, 1)
            let unreadCount = sqlite3_column_int64(stmt, 2)
            let flaggedCount = sqlite3_column_int64(stmt, 3)
            let mailboxChecksum = sqlite3_column_int64(stmt, 4)

            var labelsCount: Int64 = 0
            var labelsChecksum: Int64 = 0
            if let labelTable {
                let labelSQL = """
                SELECT COUNT(*),
                       COALESCE(SUM(COALESCE(\(labelTable.mailboxColumn), 0) * ((\(labelTable.messageColumn) & 65535) + 1)), 0)
                FROM \(labelTable.tableName);
                """
                let labelStmt = try prepareStatement(labelSQL, on: db)
                defer { sqlite3_finalize(labelStmt) }
                guard try nextIndexRow(labelStmt, db) else {
                    throw MailAccessError.queryFailed(message: "未能读取邮件标签变更信息")
                }
                labelsCount = sqlite3_column_int64(labelStmt, 0)
                labelsChecksum = sqlite3_column_int64(labelStmt, 1)
            }

            return ChangeSignature(
                maxRowID: maxRowID,
                messageCount: messageCount,
                unreadCount: unreadCount,
                flaggedCount: flaggedCount,
                mailboxChecksum: mailboxChecksum,
                labelsCount: labelsCount,
                labelsChecksum: labelsChecksum,
                connectionID: connectionID,
                dataVersion: dataVersion
            )
        }
    }

    public func fetchMailboxes() throws -> [MailboxInfo] {
        try withReadOnlyDB { db in
            let sql: String
            if let labelTable = inspectLabelTable(db: db) {
                // Gmail/IMAP multi-label messages may live in `[Gmail]/All Mail` as their primary `m.mailbox`
                // while referencing `INBOX` / `Starred` / custom folders via the `labels` join table.
                sql = """
                SELECT mb.ROWID,
                       COALESCE(mb.url, ''),
                       COALESCE(u.cnt, 0) AS unread_count
                FROM mailboxes mb
                LEFT JOIN (
                    SELECT mailbox_id, COUNT(DISTINCT msg_id) AS cnt
                    FROM (
                        SELECT m.mailbox AS mailbox_id, m.ROWID AS msg_id
                        FROM messages m
                        WHERE COALESCE(m.read, 0) = 0 AND COALESCE(m.deleted, 0) = 0
                        UNION ALL
                        SELECT l.\(labelTable.mailboxColumn) AS mailbox_id, m.ROWID AS msg_id
                        FROM \(labelTable.tableName) l
                        JOIN messages m ON m.ROWID = l.\(labelTable.messageColumn)
                        WHERE COALESCE(m.read, 0) = 0 AND COALESCE(m.deleted, 0) = 0
                    )
                    GROUP BY mailbox_id
                ) u ON u.mailbox_id = mb.ROWID
                ORDER BY unread_count DESC, mb.ROWID ASC;
                """
            } else {
                sql = """
                SELECT mb.ROWID,
                       COALESCE(mb.url, ''),
                       COALESCE(SUM(CASE WHEN m.ROWID IS NOT NULL AND COALESCE(m.read, 0) = 0 AND COALESCE(m.deleted, 0) = 0 THEN 1 ELSE 0 END), 0) AS unread_count
                FROM mailboxes mb
                LEFT JOIN messages m ON m.mailbox = mb.ROWID
                GROUP BY mb.ROWID
                ORDER BY unread_count DESC, mb.ROWID ASC;
                """
            }

            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }

            var results: [MailboxInfo] = []
            while try nextIndexRow(stmt, db) {
                let id = sqlite3_column_int64(stmt, 0)
                let url = columnText(stmt, 1)
                let unread = Int(sqlite3_column_int64(stmt, 2))
                let meta = cachedMailboxMeta(for: url)
                if !meta.displayName.isEmpty && !Self.isInternalUUIDFolder(meta.displayName) {
                    results.append(
                        MailboxInfo(
                            id: id,
                            url: url,
                            accountID: meta.accountID,
                            displayName: meta.displayName,
                            unreadCount: unread,
                            sortOrder: Self.mailboxSortOrder(displayName: meta.displayName)
                        )
                    )
                }
            }
            return results
        }
    }

    public func fetchMessages(
        mailboxID: Int64? = nil,
        onlyInbox: Bool = false,
        onlyUnread: Bool = false,
        onlyFlagged: Bool = false,
        onlyWithAttachments: Bool = false,
        sinceDate: Date? = nil,
        searchQuery: String = "",
        limit: Int = 150,
        offset: Int = 0
    ) throws -> [MailMessageSummary] {
        guard limit > 0 else { return [] }
        return try fetchMessagePage(
            mailboxID: mailboxID, onlyInbox: onlyInbox, onlyUnread: onlyUnread, onlyFlagged: onlyFlagged,
            onlyWithAttachments: onlyWithAttachments, sinceDate: sinceDate, searchQuery: searchQuery,
            limit: limit, offset: offset
        ).messages
    }

    /// Fetches a paginated window of messages, seamlessly merging optional FTS5 body-search hits with SQL
    /// subject/sender hits in chronological order so pagination (`hasMore`) works consistently.
    public func fetchMessagePage(
        mailboxID: Int64? = nil,
        onlyInbox: Bool = false,
        onlyUnread: Bool = false,
        onlyFlagged: Bool = false,
        onlyWithAttachments: Bool = false,
        sinceDate: Date? = nil,
        searchQuery: String = "",
        bodyHitIDs: [Int64] = [],
        fallbackAttachmentRowIDs: Set<Int64>? = nil,
        limit: Int = 200,
        after: PageCursor? = nil,
        offset: Int = 0,
        predicate: ((MailMessageSummary) -> Bool)? = nil
    ) throws -> MessagePage {
        let pageSize = min(max(1, limit), Int(Int32.max) - 1)
        try Task.checkCancellation()
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: BodyMatches?
        if trimmedSearch.isEmpty || bodyHitIDs.isEmpty {
            matches = nil
        } else if let cached = after?.bodyMatches, cached.source == bodyHitIDs {
            matches = cached
        } else {
            matches = BodyMatches(bodyHitIDs)
        }
        try Task.checkCancellation()
        return try withReadOnlyDB { db in
            try matches?.install(on: db)
            defer {
                if matches != nil {
                    sqlite3_create_function_v2(db, "mailpilot_body_hit", 1, SQLITE_UTF8, nil, nil, nil, nil, nil)
                }
            }
            let schema = messageSchema(db: db)
            let labelTable = inspectLabelTable(db: db)
            let attachmentMsgCol = onlyWithAttachments ? inspectAttachmentMessageColumn(db: db) : nil
            sqlite3_progress_handler(db, 2000, { _ in Task.isCancelled ? 1 : 0 }, nil)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }

            var conditions: [String] = []
            if schema.hasDeleted {
                conditions.append("COALESCE(m.deleted, 0) = 0")
            }
            var bindMailboxTwice = false
            if mailboxID != nil {
                if let labelTable {
                    conditions.append("(m.mailbox = ? OR EXISTS (SELECT 1 FROM \(labelTable.tableName) l WHERE l.\(labelTable.messageColumn) = m.ROWID AND l.\(labelTable.mailboxColumn) = ?))")
                    bindMailboxTwice = true
                } else {
                    conditions.append("m.mailbox = ?")
                }
            } else if onlyInbox {
                conditions.append(Self.inboxClause(labelTable: labelTable))
            } else if !onlyFlagged {
                Self.appendNonTrashConditions(to: &conditions)
            }
            if onlyUnread {
                conditions.append("COALESCE(m.read, 0) = 0")
            }
            if onlyFlagged {
                conditions.append("COALESCE(m.flagged, 0) != 0")
            }
            if onlyWithAttachments, let attachmentMsgCol {
                conditions.append("EXISTS (SELECT 1 FROM attachments att WHERE att.\(attachmentMsgCol) = m.ROWID)")
            }
            if sinceDate != nil {
                conditions.append("COALESCE(\(schema.dateCol), 0) >= ?")
            }

            if !trimmedSearch.isEmpty {
                let bodyClause = matches == nil ? "" : "mailpilot_body_hit(m.ROWID) OR "
                conditions.append("(\(bodyClause)COALESCE(s.subject, '') LIKE ? ESCAPE '!' OR COALESCE(a.address, '') LIKE ? ESCAPE '!' OR COALESCE(a.comment, '') LIKE ? ESCAPE '!')")
            }
            let fallback = onlyWithAttachments && attachmentMsgCol == nil ? fallbackAttachmentRowIDs : nil
            if fallback != nil {
                conditions.append("m.ROWID IN (SELECT value FROM json_each(?))")
            }
            var items: [MailMessageSummary] = []
            items.reserveCapacity(min(pageSize, 256))
            var cursor: PageCursor?
            // A disjunction with IS NULL makes SQLite scan the date index from the
            // beginning. Seek first, then read undated rows only if the page needs them.
            let passes = after?.timestamp == nil ? [false] : [false, true]
            for nullTail in passes {
                var conditions = conditions
                if nullTail {
                    conditions.append("\(schema.dateCol) IS NULL")
                } else if let after {
                    conditions.append(after.timestamp == nil
                        ? "(\(schema.dateCol) IS NULL AND m.ROWID < ?)"
                        : "(\(schema.dateCol), m.ROWID) < (?, ?)")
                }
                let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
                let sql = """
                \(Self.messageSelectFrom(schema: schema))
                \(whereClause)
                ORDER BY \(schema.dateCol) DESC, m.ROWID DESC
                LIMIT ? OFFSET ?;
                """

                let stmt = try prepareStatement(sql, on: db)
                defer { sqlite3_finalize(stmt) }

                var bindIdx: Int32 = 1
                if let mailboxID {
                    sqlite3_bind_int64(stmt, bindIdx, mailboxID)
                    bindIdx += 1
                    if bindMailboxTwice {
                        sqlite3_bind_int64(stmt, bindIdx, mailboxID)
                        bindIdx += 1
                    }
                }
                if let sinceDate {
                    sqlite3_bind_double(stmt, bindIdx, sinceDate.timeIntervalSince1970)
                    bindIdx += 1
                }
                if !trimmedSearch.isEmpty {
                    let pattern = literalContainsPattern(trimmedSearch)
                    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    for _ in 0..<3 {
                        sqlite3_bind_text(stmt, bindIdx, pattern, -1, transient)
                        bindIdx += 1
                    }
                }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                if let fallback {
                    let json = String(decoding: try JSONEncoder().encode(fallback), as: UTF8.self)
                    try checkBinding(sqlite3_bind_text(stmt, bindIdx, json, -1, transient), db)
                    bindIdx += 1
                }
                if let after, !nullTail {
                    if let timestamp = after.timestamp {
                        try checkBinding(sqlite3_bind_double(stmt, bindIdx, timestamp), db)
                        bindIdx += 1
                    }
                    try checkBinding(sqlite3_bind_int64(stmt, bindIdx, after.rowID), db)
                    bindIdx += 1
                }
                // Swift-only tag rules must be evaluated before the page boundary.
                sqlite3_bind_int(stmt, bindIdx, predicate == nil ? Int32(pageSize + 1 - items.count) : -1)
                sqlite3_bind_int(stmt, bindIdx + 1, nullTail ? 0 : Int32(clamping: max(0, offset)))
                while try nextIndexRow(stmt, db) {
                    try Task.checkCancellation()
                    let message = hydrateMessageSummary(from: stmt)
                    guard predicate?(message) ?? true else { continue }
                    if items.count == pageSize {
                        return MessagePage(messages: items, hasMore: true, nextCursor: cursor)
                    }
                    items.append(message)
                    let timestamp = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5)
                    cursor = PageCursor(timestamp: timestamp, rowID: message.id, bodyMatches: matches)
                }
            }
            return MessagePage(messages: items, hasMore: false)
        }
    }

    /// Fetches message summaries for an explicit set of `ROWID`s (used to hydrate FTS5 body search hits),
    /// applying the exact same mailbox / Gmail `labels` / inbox / unread / flagged predicates in SQL.
    public func fetchMessages(
        byRowIDs rowIDs: [Int64],
        mailboxID: Int64? = nil,
        onlyInbox: Bool = false,
        onlyUnread: Bool = false,
        onlyFlagged: Bool = false,
        onlyWithAttachments: Bool = false,
        sinceDate: Date? = nil,
        maxCount: Int? = nil
    ) throws -> [MailMessageSummary] {
        guard !rowIDs.isEmpty else { return [] }
        return try withReadOnlyDB { db in
            let schema = messageSchema(db: db)
            let labelTable = inspectLabelTable(db: db)
            let attachmentMsgCol = onlyWithAttachments ? inspectAttachmentMessageColumn(db: db) : nil

            var items: [MailMessageSummary] = []
            var seenIDs: Set<Int64> = []
            let chunkSize = 500
            var start = 0
            while start < rowIDs.count {
                if Task.isCancelled { break }
                let end = min(start + chunkSize, rowIDs.count)
                let chunk = Array(rowIDs[start..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")

                var conditions: [String] = ["m.ROWID IN (\(placeholders))"]
                if schema.hasDeleted {
                    conditions.append("COALESCE(m.deleted, 0) = 0")
                }
                var bindMailboxTwice = false
                if mailboxID != nil {
                    if let labelTable {
                        conditions.append("(m.mailbox = ? OR EXISTS (SELECT 1 FROM \(labelTable.tableName) l WHERE l.\(labelTable.messageColumn) = m.ROWID AND l.\(labelTable.mailboxColumn) = ?))")
                        bindMailboxTwice = true
                    } else {
                        conditions.append("m.mailbox = ?")
                    }
                } else if onlyInbox {
                    conditions.append(Self.inboxClause(labelTable: labelTable))
                }
                if onlyUnread {
                    conditions.append("COALESCE(m.read, 0) = 0")
                }
                if onlyFlagged {
                    conditions.append("COALESCE(m.flagged, 0) != 0")
                }
                if onlyWithAttachments, let attachmentMsgCol {
                    conditions.append("EXISTS (SELECT 1 FROM attachments att WHERE att.\(attachmentMsgCol) = m.ROWID)")
                }
                if sinceDate != nil {
                    conditions.append("COALESCE(\(schema.dateCol), 0) >= ?")
                }

                var cutoffDate: Double?
                var cutoffID: Int64?
                if let maxCount, items.count >= maxCount {
                    let last = items[maxCount - 1]
                    cutoffDate = last.dateReceived.timeIntervalSince1970
                    cutoffID = last.id
                    conditions.append("(COALESCE(\(schema.dateCol), 0) > ? OR (COALESCE(\(schema.dateCol), 0) = ? AND m.ROWID > ?))")
                }

                let orderAndLimit = maxCount != nil ? "ORDER BY \(schema.dateCol) DESC, m.ROWID DESC LIMIT ?" : ""
                let sql = """
                \(Self.messageSelectFrom(schema: schema))
                WHERE \(conditions.joined(separator: " AND "))
                \(orderAndLimit);
                """

                let stmt = try prepareStatement(sql, on: db)
                defer { sqlite3_finalize(stmt) }

                var bindIdx: Int32 = 1
                for id in chunk {
                    sqlite3_bind_int64(stmt, bindIdx, id)
                    bindIdx += 1
                }
                if let mailboxID {
                    sqlite3_bind_int64(stmt, bindIdx, mailboxID)
                    bindIdx += 1
                    if bindMailboxTwice {
                        sqlite3_bind_int64(stmt, bindIdx, mailboxID)
                        bindIdx += 1
                    }
                }
                if let sinceDate {
                    sqlite3_bind_double(stmt, bindIdx, sinceDate.timeIntervalSince1970)
                    bindIdx += 1
                }
                if let cutoffDate, let cutoffID {
                    sqlite3_bind_double(stmt, bindIdx, cutoffDate)
                    bindIdx += 1
                    sqlite3_bind_double(stmt, bindIdx, cutoffDate)
                    bindIdx += 1
                    sqlite3_bind_int64(stmt, bindIdx, cutoffID)
                    bindIdx += 1
                }
                if let maxCount {
                    sqlite3_bind_int(stmt, bindIdx, Int32(maxCount))
                }

                var addedInChunk = false
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = sqlite3_column_int64(stmt, 0)
                    guard seenIDs.insert(id).inserted else { continue }
                    items.append(hydrateMessageSummary(from: stmt))
                    addedInChunk = true
                }

                if addedInChunk, let maxCount {
                    Self.sortMessagesDescending(&items)
                    if items.count > maxCount {
                        items.removeSubrange(maxCount...)
                    }
                }
                start = end
            }
            Self.sortMessagesDescending(&items)
            return items
        }
    }

    public func existingRowIDs(in candidates: [Int64]) throws -> Set<Int64> {
        guard !candidates.isEmpty else { return [] }
        return try withReadOnlyDB { db in
            let messageColumns = inspectColumns(db: db, table: "messages")
            let deletedCond = messageColumns.contains("deleted") ? " AND COALESCE(deleted, 0) = 0" : ""

            var present: Set<Int64> = []
            let chunkSize = 500
            var start = 0
            while start < candidates.count {
                let end = min(start + chunkSize, candidates.count)
                let chunk = Array(candidates[start..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "SELECT ROWID FROM messages WHERE ROWID IN (\(placeholders))\(deletedCond);"
                let stmt = try prepareStatement(sql, on: db)
                defer { sqlite3_finalize(stmt) }
                for (idx, id) in chunk.enumerated() {
                    try checkBinding(sqlite3_bind_int64(stmt, Int32(idx + 1), id), db)
                }
                while try nextIndexRow(stmt, db) {
                    present.insert(sqlite3_column_int64(stmt, 0))
                }
                start = end
            }
            return present
        }
    }

    /// Pages through all non-deleted, non-junk/trash messages using O(log N) primary-key cursor pagination.
    // A partial result must never authorize cache pruning or advance a sweep cursor.
    private func nextIndexRow(_ stmt: OpaquePointer, _ db: OpaquePointer) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw MailAccessError.queryFailed(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    private func checkBinding(_ code: Int32, _ db: OpaquePointer) throws {
        guard code == SQLITE_OK else {
            throw MailAccessError.queryFailed(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Historical pages descend from beforeRowID. New arrivals advance from afterRowID
    /// in ascending order so large imports cannot jump past an unprocessed page.
    public func fetchIndexableMessages(
        beforeRowID: Int64? = nil, afterRowID: Int64? = nil,
        matching ids: [Int64]? = nil, limit: Int = 200
    ) throws -> [MailMessageSummary] {
        if ids?.isEmpty == true { return [] }
        return try withReadOnlyDB { db in
            let schema = messageSchema(db: db)
            var conditions: [String] = []
            if schema.hasDeleted {
                conditions.append("COALESCE(m.deleted, 0) = 0")
            }
            Self.appendNonTrashConditions(to: &conditions)
            if beforeRowID != nil {
                conditions.append("m.ROWID < ?")
            }

            if afterRowID != nil { conditions.append("m.ROWID > ?") }
            if let ids {
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                conditions.append("m.ROWID IN (\(placeholders))")
            }
            let order = afterRowID == nil ? "DESC" : "ASC"
            let sql = """
            \(Self.messageSelectFrom(schema: schema))
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY m.ROWID \(order)
            LIMIT ?;
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }

            var bindIdx: Int32 = 1
            if let beforeRowID {
                try checkBinding(sqlite3_bind_int64(stmt, bindIdx, beforeRowID), db)
                bindIdx += 1
            }
            if let afterRowID {
                try checkBinding(sqlite3_bind_int64(stmt, bindIdx, afterRowID), db)
                bindIdx += 1
            }
            for id in ids ?? [] {
                try checkBinding(sqlite3_bind_int64(stmt, bindIdx, id), db)
                bindIdx += 1
            }
            try checkBinding(sqlite3_bind_int(stmt, bindIdx, Int32(clamping: max(1, limit))), db)

            var items: [MailMessageSummary] = []
            while try nextIndexRow(stmt, db) {
                items.append(hydrateMessageSummary(from: stmt))
            }
            return items
        }
    }

    public func fetchIndexableMessages(limit: Int = 200, offset: Int = 0) throws -> [MailMessageSummary] {
        try fetchMessages(
            mailboxID: nil,
            onlyInbox: false,
            onlyUnread: false,
            onlyFlagged: false,
            searchQuery: "",
            limit: limit,
            offset: offset
        )
    }

    /// Returns the maximum `ROWID` across all inbox messages (including Gmail `labels`-linked inbox messages).
    public func fetchMaxInboxRowID() throws -> Int64 {
        try withReadOnlyDB { db in
            let messageColumns = inspectColumns(db: db, table: "messages")
            let labelTable = inspectLabelTable(db: db)
            let deletedCond = messageColumns.contains("deleted") ? "COALESCE(m.deleted, 0) = 0 AND " : ""
            let inboxCond = Self.inboxClause(labelTable: labelTable)

            let sql = """
            SELECT COALESCE(MAX(m.ROWID), 0)
            FROM messages m
            LEFT JOIN mailboxes mb ON m.mailbox = mb.ROWID
            WHERE \(deletedCond)\(inboxCond);
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            guard try nextIndexRow(stmt, db) else {
                throw MailAccessError.queryFailed(message: "无法读取收件箱最新邮件编号")
            }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    /// Queries newly arrived unread inbox messages strictly with `m.ROWID > afterRowID` (ordered ascending by ROWID).
    public func fetchUnreadInboxMessages(afterRowID: Int64, limit: Int = 100) throws -> [MailMessageSummary] {
        try withReadOnlyDB { db in
            let schema = messageSchema(db: db)
            let labelTable = inspectLabelTable(db: db)

            var conditions = [
                "m.ROWID > ?",
                "COALESCE(m.read, 0) = 0"
            ]
            if schema.hasDeleted {
                conditions.append("COALESCE(m.deleted, 0) = 0")
            }
            conditions.append(Self.inboxClause(labelTable: labelTable))

            let sql = """
            \(Self.messageSelectFrom(schema: schema))
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY m.ROWID ASC
            LIMIT ?;
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try checkBinding(sqlite3_bind_int64(stmt, 1, afterRowID), db)
            try checkBinding(sqlite3_bind_int(stmt, 2, Int32(clamping: max(0, limit))), db)

            var items: [MailMessageSummary] = []
            while try nextIndexRow(stmt, db) {
                items.append(hydrateMessageSummary(from: stmt))
            }
            return items
        }
    }

    /// Reads To and CC recipients for a single message from Apple Mail's `recipients` + `addresses` tables.
    public func fetchRecipients(for messageID: Int64) throws -> [MailRecipientInfo] {
        try withReadOnlyDB { db in
            let recipientCols = inspectColumns(db: db, table: "recipients")
            guard !recipientCols.isEmpty else { return [] }

            let msgCol = recipientCols.contains("message") ? "message" : (recipientCols.contains("message_id") ? "message_id" : nil)
            let addrCol = recipientCols.contains("address") ? "address" : (recipientCols.contains("address_id") ? "address_id" : nil)
            guard let msgCol, let addrCol else { return [] }

            let typeExpr = recipientCols.contains("type") ? "COALESCE(r.type, 0)" : "0"
            let orderClause = recipientCols.contains("position")
                ? "ORDER BY \(typeExpr) ASC, COALESCE(r.position, 0) ASC, r.ROWID ASC"
                : "ORDER BY \(typeExpr) ASC, r.ROWID ASC"

            let sql = """
            SELECT COALESCE(a.address, ''), COALESCE(a.comment, ''), \(typeExpr)
            FROM recipients r
            JOIN addresses a ON r.\(addrCol) = a.ROWID
            WHERE r.\(msgCol) = ?
            \(orderClause);
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, messageID)

            var seen: Set<String> = []
            var results: [MailRecipientInfo] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let address = columnText(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty else { continue }
                let name = columnText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawType = sqlite3_column_int(stmt, 2)
                // Apple Mail convention: 0 = To, 1 = CC, 2 = BCC
                if rawType == 2 { continue }
                let isCC = (rawType == 1)
                let dedupKey = "\(isCC ? "cc" : "to"):\(address.lowercased())"
                if seen.insert(dedupKey).inserted {
                    results.append(MailRecipientInfo(address: address, name: name, isCC: isCC))
                }
            }
            return results
        }
    }

    /// Searches local known contacts in Apple Mail's `addresses` table for fast, private compose autocomplete.
    public func searchContacts(query: String, limit: Int = 8) throws -> [MailContactSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }

        return try withReadOnlyDB { db in
            let addressCols = inspectColumns(db: db, table: "addresses")
            guard addressCols.contains("address") else { return [] }
            let commentExpr = addressCols.contains("comment") ? "COALESCE(a.comment, '')" : "''"

            let sql = """
            SELECT a.address,
                   MAX(\(commentExpr)) AS display_name,
                   COUNT(*) AS freq,
                   MAX(a.ROWID) AS latest_id
            FROM addresses a
            WHERE a.address LIKE '%@%'
              AND (LOWER(a.address) LIKE ? OR LOWER(\(commentExpr)) LIKE ?)
            GROUP BY LOWER(a.address)
            ORDER BY
                CASE
                    WHEN LOWER(a.address) LIKE ? THEN 0
                    WHEN LOWER(MAX(\(commentExpr))) LIKE ? THEN 1
                    ELSE 2
                END ASC,
                freq DESC,
                latest_id DESC
            LIMIT ?;
            """
            let stmt = try prepareStatement(sql, on: db)
            defer { sqlite3_finalize(stmt) }

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let containsPattern = "%\(trimmed)%"
            let prefixPattern = "\(trimmed)%"
            sqlite3_bind_text(stmt, 1, containsPattern, -1, transient)
            sqlite3_bind_text(stmt, 2, containsPattern, -1, transient)
            sqlite3_bind_text(stmt, 3, prefixPattern, -1, transient)
            sqlite3_bind_text(stmt, 4, prefixPattern, -1, transient)
            sqlite3_bind_int(stmt, 5, Int32(max(1, min(limit, 25))))

            var results: [MailContactSuggestion] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let address = columnText(stmt, 0).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty, address.contains("@") else { continue }
                let name = columnText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                let freq = Int(sqlite3_column_int(stmt, 2))
                results.append(MailContactSuggestion(address: address, name: name, frequency: max(1, freq)))
            }
            return results
        }
    }

    // MARK: - Pooled Read-Only Connection & Schema Helpers

    /// Reuses a single lock-guarded read-only SQLite connection so SQLite's page cache and WAL index
    /// stay warm across refreshes, automatically reopening if Mail.app replaces the underlying inode.
    private func withReadOnlyDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        dbLock.lock()
        defer { dbLock.unlock() }

        let currentInode = Self.fileInode(atPath: databaseURL.path)
        if let existing = pooledDB, pooledInode != currentInode {
            sqlite3_close(existing)
            pooledDB = nil
            pooledInode = nil
            resetSchemaCaches()
        }

        let db: OpaquePointer
        if let existing = pooledDB {
            db = existing
        } else {
            let opened = try openReadOnly()
            pooledDB = opened
            pooledInode = currentInode
            db = opened
        }

        do {
            return try body(db)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Reopen once on transient SQLite schema/file-swap errors after Mail.app rebuilds.
            if let existing = pooledDB {
                sqlite3_close(existing)
                pooledDB = nil
                pooledInode = nil
            }
            resetSchemaCaches()
            let reopened = try openReadOnly()
            pooledDB = reopened
            pooledInode = Self.fileInode(atPath: databaseURL.path)
            do {
                return try body(reopened)
            } catch {
                // The retry may have cached an empty schema during a Mail database rebuild.
                resetSchemaCaches()
                throw error
            }
        }
    }

    private func openReadOnly() throws -> OpaquePointer {
        var db: OpaquePointer?
        let escapedPath = databaseURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? databaseURL.path
        let uri = "file://\(escapedPath)?mode=ro"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX

        let rc = sqlite3_open_v2(uri, &db, flags, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            if let db { sqlite3_close(db) }
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM {
                throw MailAccessError.fullDiskAccessRequired(path: databaseURL.path)
            }
            throw MailAccessError.databaseOpenFailed(code: rc, message: msg)
        }
        connectionID = UUID()
        sqlite3_busy_timeout(handle, 1500)
        return handle
    }

    private func prepareStatement(_ sql: String, on db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MailAccessError.queryFailed(message: String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func resetSchemaCaches() {
        schemaLock.lock()
        cachedTableColumns.removeAll()
        cachedLabelTableResolved = false
        cachedLabelTable = nil
        cachedAttachmentTableResolved = false
        cachedAttachmentMessageCol = nil
        schemaLock.unlock()
    }

    private static func fileInode(atPath path: String) -> UInt64? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    private func messageSchema(db: OpaquePointer) -> MessageQuerySchema {
        let cols = inspectColumns(db: db, table: "messages")
        return MessageQuerySchema(
            hasDeleted: cols.contains("deleted"),
            dateCol: cols.contains("date_received") ? "m.date_received" : "m.date_sent",
            msgIDExpr: cols.contains("message_id") ? "CAST(m.message_id AS TEXT)" : "NULL"
        )
    }

    private static func messageSelectFrom(schema: MessageQuerySchema) -> String {
        """
        SELECT m.ROWID,
               \(schema.msgIDExpr),
               COALESCE(s.subject, '(无主题)'),
               COALESCE(a.address, ''),
               COALESCE(a.comment, ''),
               \(schema.dateCol),
               COALESCE(m.read, 0),
               COALESCE(m.flagged, 0),
               COALESCE(m.mailbox, 0),
               COALESCE(mb.url, '')
        FROM messages m
        LEFT JOIN subjects s ON m.subject = s.ROWID
        LEFT JOIN addresses a ON m.sender = a.ROWID
        LEFT JOIN mailboxes mb ON m.mailbox = mb.ROWID
        """
    }

    private static func inboxClause(labelTable: LabelTableInfo?) -> String {
        let directInbox = inboxURLCondition(alias: "mb")
        guard let labelTable else { return directInbox }
        let labeledInbox = inboxURLCondition(alias: "lmb")
        return "(\(directInbox) OR EXISTS (SELECT 1 FROM \(labelTable.tableName) l JOIN mailboxes lmb ON lmb.ROWID = l.\(labelTable.mailboxColumn) WHERE l.\(labelTable.messageColumn) = m.ROWID AND \(labeledInbox)))"
    }

    private static func appendNonTrashConditions(to conditions: inout [String]) {
        conditions.append("LOWER(COALESCE(mb.url, '')) NOT LIKE '%/junk%'")
        conditions.append("LOWER(COALESCE(mb.url, '')) NOT LIKE '%/spam%'")
        conditions.append("LOWER(COALESCE(mb.url, '')) NOT LIKE '%/trash%'")
        conditions.append("LOWER(COALESCE(mb.url, '')) NOT LIKE '%deleted%20messages%'")
        conditions.append("LOWER(COALESCE(mb.url, '')) NOT LIKE '%deleted messages%'")
    }

    private static func sortMessagesDescending(_ items: inout [MailMessageSummary]) {
        items.sort {
            if $0.dateReceived != $1.dateReceived {
                return $0.dateReceived > $1.dateReceived
            }
            return $0.id > $1.id
        }
    }

    private func hydrateMessageSummary(from stmt: OpaquePointer?) -> MailMessageSummary {
        let id = sqlite3_column_int64(stmt, 0)
        let msgIDHeader = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : columnText(stmt, 1)
        let subject = columnText(stmt, 2)
        let senderAddress = columnText(stmt, 3)
        let senderName = columnText(stmt, 4)
        let timestamp = sqlite3_column_double(stmt, 5)
        let isRead = sqlite3_column_int64(stmt, 6) != 0
        let isFlagged = sqlite3_column_int64(stmt, 7) != 0
        let mbID = sqlite3_column_int64(stmt, 8)
        let mbURL = columnText(stmt, 9)
        let meta = cachedMailboxMeta(for: mbURL)

        return MailMessageSummary(
            id: id,
            messageIDHeader: msgIDHeader,
            subject: subject,
            senderAddress: senderAddress,
            senderName: senderName,
            dateReceived: Date(timeIntervalSince1970: timestamp),
            isRead: isRead,
            isFlagged: isFlagged,
            mailboxID: mbID,
            mailboxName: meta.displayName,
            accountID: meta.accountID
        )
    }

    private func cachedMailboxMeta(for urlString: String) -> (displayName: String, accountID: String) {
        schemaLock.lock()
        if let hit = mailboxMetaCache[urlString] {
            schemaLock.unlock()
            return hit
        }
        schemaLock.unlock()

        let computed = (
            displayName: Self.humanizeMailboxURL(urlString),
            accountID: Self.extractAccountID(from: urlString)
        )
        schemaLock.lock()
        if mailboxMetaCache.count >= 512 {
            mailboxMetaCache.removeAll(keepingCapacity: true)
        }
        mailboxMetaCache[urlString] = computed
        schemaLock.unlock()
        return computed
    }

    private func inspectColumns(db: OpaquePointer, table: String) -> Set<String> {
        schemaLock.lock()
        if let cached = cachedTableColumns[table] {
            schemaLock.unlock()
            return cached
        }
        schemaLock.unlock()

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var cols: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            cols.insert(columnText(stmt, 1).lowercased())
        }
        schemaLock.lock()
        cachedTableColumns[table] = cols
        schemaLock.unlock()
        return cols
    }

    private func inspectLabelTable(db: OpaquePointer) -> LabelTableInfo? {
        schemaLock.lock()
        if cachedLabelTableResolved {
            let result = cachedLabelTable
            schemaLock.unlock()
            return result
        }
        schemaLock.unlock()

        var found: LabelTableInfo?
        for candidate in ["labels", "imap_labels"] {
            let cols = inspectColumns(db: db, table: candidate)
            if cols.isEmpty { continue }
            let msgCol = cols.contains("message_id") ? "message_id" : (cols.contains("message") ? "message" : nil)
            let mbCol = cols.contains("mailbox_id") ? "mailbox_id" : (cols.contains("mailbox") ? "mailbox" : nil)
            if let msgCol, let mbCol {
                found = LabelTableInfo(tableName: candidate, messageColumn: msgCol, mailboxColumn: mbCol)
                break
            }
        }

        schemaLock.lock()
        cachedLabelTable = found
        cachedLabelTableResolved = true
        schemaLock.unlock()
        return found
    }

    private func inspectAttachmentMessageColumn(db: OpaquePointer) -> String? {
        schemaLock.lock()
        if cachedAttachmentTableResolved {
            let result = cachedAttachmentMessageCol
            schemaLock.unlock()
            return result
        }
        schemaLock.unlock()

        let cols = inspectColumns(db: db, table: "attachments")
        let found = cols.contains("message") ? "message" : (cols.contains("message_id") ? "message_id" : nil)

        schemaLock.lock()
        cachedAttachmentMessageCol = found
        cachedAttachmentTableResolved = true
        schemaLock.unlock()
        return found
    }

    private static func inboxURLCondition(alias: String) -> String {
        "(LOWER(RTRIM(COALESCE(\(alias).url, ''), '/')) LIKE '%/inbox' OR COALESCE(\(alias).url, '') LIKE '%/%E6%94%B6%E4%BB%B6%E7%AE%B1%' OR COALESCE(\(alias).url, '') LIKE '%/收件箱%')"
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    static func isInternalUUIDFolder(_ name: String) -> Bool {
        let pattern = #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    public static func extractAccountID(from urlString: String) -> String {
        guard let comps = URLComponents(string: urlString) else { return "local" }
        let scheme = (comps.scheme ?? "").lowercased()
        if scheme == "local" || scheme.isEmpty {
            return "local"
        }
        if let host = comps.host, !host.isEmpty {
            return host.uppercased()
        }
        return "local"
    }

    static func mailboxSortOrder(displayName: String) -> Int {
        switch displayName {
        case "收件箱": return 0
        case "已加星标", "Starred": return 1
        case "重要", "Important": return 2
        case "已发送", "已发邮件": return 3
        case "草稿", "草稿箱": return 4
        case "归档", "所有邮件": return 5
        case "垃圾邮件": return 6
        case "废纸篓", "已删除邮件": return 7
        default: return 10
        }
    }

    static func humanizeMailboxURL(_ urlString: String) -> String {
        guard !urlString.isEmpty else { return "" }
        let decoded = urlString.removingPercentEncoding ?? urlString
        guard let lastComponent = decoded.split(separator: "/").last else { return decoded }
        let name = String(lastComponent)
        switch name.uppercased() {
        case "INBOX": return "收件箱"
        case "SENT MESSAGES", "SENT", "SENT MAIL": return "已发送"
        case "DRAFTS": return "草稿"
        case "DELETED MESSAGES", "TRASH": return "废纸篓"
        case "JUNK", "SPAM": return "垃圾邮件"
        case "ARCHIVE": return "归档"
        case "ALL MAIL": return "所有邮件"
        default: return name
        }
    }
}
