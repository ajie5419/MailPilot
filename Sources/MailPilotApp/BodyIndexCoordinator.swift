import Combine
import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif

/// Coordinates background full-text `.emlx` body indexing, resumable keyset sweeps,
/// stale-row pruning, and retryable error reporting without invalidating unrelated views.
@MainActor
final class BodyIndexCoordinator: ObservableObject {
    @Published private(set) var indexedBodyCount: Int = 0
    @Published private(set) var errorMessage: String?

    var onIndexedRowIDsUpdated: (([Int64]) -> Void)?
    var onIndexCleared: (() -> Void)?
    var onRowIDsDeleted: (([Int64]) -> Void)?

    /// Bounded fast retries supplement a rotating scan of every historical row.
    private struct Progress: Sendable {
        var newest: Int64 = 0
        var historyBefore: Int64?
        var pruneBefore: Int64?
        var missing: [Int64] = []

        mutating func record(_ ids: [Int64], unavailable: [Int64]) {
            if !missing.isEmpty {
                let checked = Set(ids)
                missing.removeAll { checked.contains($0) }
            }
            missing.append(contentsOf: unavailable.prefix(512 - missing.count))
        }
    }

    private var progress = Progress()
    private var maintenanceTask: Task<Void, Never>?
    private var revision: UInt64 = 0
    private let maintenanceInterval: Duration
    private let index: BodySearchIndex
    private var indexingTask: Task<Void, Never>?
    private var isClearingOrRebuilding = false
    private var deletedRowIDsInFlight: Set<Int64> = []
    private var hasCompletedFullSweep = false
    private var hasPrunedStale = false
    private var resumeCursorRowID: Int64?

    init(index: BodySearchIndex = BodySearchIndex(), maintenanceInterval: Duration = .seconds(60)) {
        self.index = index
        self.maintenanceInterval = maintenanceInterval
    }

    deinit { maintenanceTask?.cancel() }

    private func resetProgress() {
        revision &+= 1
        maintenanceTask?.cancel()
        maintenanceTask = nil
        progress = Progress()
        hasCompletedFullSweep = false
        hasPrunedStale = false
        resumeCursorRowID = nil
    }

    func disconnect() {
        indexingTask?.cancel()
        isClearingOrRebuilding = false
        resetProgress()
    }

    func connect(reader: EnvelopeIndexReader, parser: EmlxParser) {
        disconnect()
        scheduleIndexing(visiblePriority: [], reader: reader, parser: parser)
    }

    private func startMaintenance(reader: EnvelopeIndexReader, parser: EmlxParser) {
        guard maintenanceTask == nil else { return }
        let interval = maintenanceInterval
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                let current = self?.revision
                await self?.waitForCurrentSweep()
                guard !Task.isCancelled, let self else { return }
                // Never cancel a newer foreground request while waiting for the previous sweep.
                guard current == self.revision else { continue }
                self.scheduleIndexing(visiblePriority: [], reader: reader, parser: parser, maintenance: true)
            }
        }
    }

    var needsFullSweep: Bool {
        !hasCompletedFullSweep
    }

    /// Wait for the currently scheduled sweep, including its main-actor state updates.
    func waitForCurrentSweep() async {
        await indexingTask?.value
    }

    func searchRowIDs(query: String, limit: Int? = nil) async -> [Int64] {
        await index.searchRowIDs(query: query, limit: limit)
    }

    func fetchRowIDsWithAttachments() async -> Set<Int64> {
        await index.fetchRowIDsWithAttachments()
    }

    func fetchSnippets(for rowIDs: [Int64], maxChars: Int = 600) async -> [Int64: String] {
        await index.fetchSnippets(for: rowIDs, maxChars: maxChars)
    }

    @discardableResult
    func refreshIndexedCount() async -> Int {
        let count = await index.totalIndexedCount()
        if indexedBodyCount != count {
            indexedBodyCount = count
        }
        return count
    }

    func restoreRowID(_ rowID: Int64) {
        deletedRowIDsInFlight.remove(rowID)
    }

    func deleteRowIDs(_ rowIDs: [Int64]) async {
        guard !rowIDs.isEmpty else { return }
        for id in rowIDs {
            deletedRowIDsInFlight.insert(id)
        }
        do {
            try await index.deleteRowIDs(rowIDs)
            indexedBodyCount = await index.totalIndexedCount()
            onRowIDsDeleted?(rowIDs)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rebuild(
        visiblePriority: [MailMessageSummary],
        reader: EnvelopeIndexReader?,
        parser: EmlxParser?,
        onToast: @escaping (String) -> Void
    ) {
        guard !isClearingOrRebuilding else { return }
        isClearingOrRebuilding = true
        let previousTask = indexingTask
        indexingTask?.cancel()
        indexingTask = nil
        resetProgress()
        let operation = revision
        errorMessage = nil
        let ftsIndex = index
        Task { [weak self] in
            await previousTask?.value
            guard let self, self.revision == operation else { return }
            do {
                try await ftsIndex.clearAll()
                guard self.revision == operation else { return }
                self.deletedRowIDsInFlight.removeAll()
                self.indexedBodyCount = 0
                self.errorMessage = nil
                self.onIndexCleared?()
                onToast("已清空正文索引，正在后台重建...")
                self.isClearingOrRebuilding = false
                self.scheduleIndexing(
                    visiblePriority: visiblePriority,
                    reader: reader,
                    parser: parser,
                    forceFullSweep: true
                )
            } catch {
                guard self.revision == operation else { return }
                self.isClearingOrRebuilding = false
                self.errorMessage = error.localizedDescription
                onToast("清空正文索引失败：\(error.localizedDescription)")
            }
        }
    }

    func retry(
        visiblePriority: [MailMessageSummary],
        reader: EnvelopeIndexReader?,
        parser: EmlxParser?,
        onToast: @escaping (String) -> Void
    ) {
        guard !isClearingOrRebuilding else { return }
        errorMessage = nil
        onToast("正在重试本地正文索引...")
        scheduleIndexing(
            visiblePriority: visiblePriority,
            reader: reader,
            parser: parser,
            maintenance: true
        )
    }

    func clear(onToast: @escaping (String) -> Void) {
        guard !isClearingOrRebuilding else { return }
        isClearingOrRebuilding = true
        let previousTask = indexingTask
        indexingTask?.cancel()
        indexingTask = nil
        resetProgress()
        let operation = revision
        errorMessage = nil
        let ftsIndex = index
        Task { [weak self] in
            await previousTask?.value
            guard let self, self.revision == operation else { return }
            defer { if self.revision == operation { self.isClearingOrRebuilding = false } }
            do {
                try await ftsIndex.clearAll()
                guard self.revision == operation else { return }
                self.deletedRowIDsInFlight.removeAll()
                self.indexedBodyCount = 0
                self.errorMessage = nil
                self.onIndexCleared?()
                onToast("已清空本地正文全文搜索缓存")
            } catch {
                guard self.revision == operation else { return }
                self.errorMessage = error.localizedDescription
                onToast("清空本地正文缓存失败：\(error.localizedDescription)")
            }
        }
    }

    /// Indexes `.emlx` plain-text bodies into local FTS5 cache with low peak memory & resumable progress:
    /// 1. Uses `loadPlainTextForIndexing(for:cachedMTime:)` to check `stat()` mtime BEFORE reading `.emlx` files
    /// 2. Always checks visible `visiblePriority` incrementally
    /// 3. Pages historical emails with O(log N) `ROWID < cursor` keyset pagination (resuming from saved cursor if interrupted)
    func scheduleIndexing(
        visiblePriority: [MailMessageSummary],
        reader: EnvelopeIndexReader?,
        parser: EmlxParser?,
        forceFullSweep: Bool = false,
        maintenance: Bool = false
    ) {
        guard !isClearingOrRebuilding, let parser else { return }
        let ftsIndex = index
        if let reader { startMaintenance(reader: reader, parser: parser) }
        revision &+= 1
        let snapshot = progress
        let shouldRunFullSweep = forceFullSweep || !hasCompletedFullSweep
        let shouldPruneStale = shouldRunFullSweep && !hasPrunedStale
        let initialCursor = forceFullSweep ? nil : resumeCursorRowID
        let previousTask = indexingTask
        indexingTask?.cancel()
        indexingTask = Task.detached(priority: .background) { [weak self] in
            await previousTask?.value
            if Task.isCancelled { return }
            var next = snapshot
            var processedIDs: Set<Int64> = []
            var anyChanges = false

            do {
                let incremental = maintenance && !shouldRunFullSweep
                let pageSize = 200
                if (shouldPruneStale || incremental), let reader {
                    let cached: [Int64]
                    if incremental {
                        cached = try await ftsIndex.indexedRowIDs(before: next.pruneBefore, limit: pageSize)
                        next.pruneBefore = cached.count == pageSize ? cached.last : nil
                    } else {
                        cached = try await ftsIndex.allIndexedRowIDs()
                    }
                    if !Task.isCancelled, !cached.isEmpty {
                        let liveIDs = try reader.existingRowIDs(in: cached)
                        let staleIDs = cached.filter { !liveIDs.contains($0) }
                        if !Task.isCancelled, !staleIDs.isEmpty {
                            processedIDs.formUnion(staleIDs)
                            try await ftsIndex.deleteRowIDs(staleIDs)
                            anyChanges = true
                            let count = await ftsIndex.totalIndexedCount()
                            await MainActor.run { [weak self] in
                                self?.indexedBodyCount = count
                                self?.onRowIDsDeleted?(staleIDs)
                            }
                        }
                    }
                    if !Task.isCancelled {
                        await MainActor.run { [weak self] in
                            guard !Task.isCancelled else { return }
                            self?.hasPrunedStale = true
                        }
                    }
                }

                func indexChunk(_ chunk: [MailMessageSummary]) async throws {
                    let unique = chunk.filter { processedIDs.insert($0.id).inserted }
                    guard !unique.isEmpty else { return }
                    let storedVersions = try await ftsIndex.indexedVersions(in: unique.map(\.id))
                    var batch: [(rowID: Int64, subject: String, sender: String, body: String, fileMTime: Double, hasAttachments: Bool)] = []
                    func flushBatch() async throws {
                        guard !batch.isEmpty else { return }
                        let deletedSnapshot = await MainActor.run { [weak self] () -> Set<Int64> in
                            self?.deletedRowIDsInFlight ?? []
                        }
                        let liveBatch = deletedSnapshot.isEmpty
                            ? batch
                            : batch.filter { !deletedSnapshot.contains($0.rowID) }
                        batch.removeAll(keepingCapacity: true)
                        guard !Task.isCancelled, !liveBatch.isEmpty else { return }
                        try await ftsIndex.upsertBatchWithMetadata(liveBatch)
                        var committedIDs = liveBatch.map(\.rowID)
                        let postUpsertDeleted = await MainActor.run { [weak self] () -> Set<Int64> in
                            self?.deletedRowIDsInFlight ?? []
                        }
                        let racedDeleted = committedIDs.filter { postUpsertDeleted.contains($0) }
                        if !racedDeleted.isEmpty {
                            try await ftsIndex.deleteRowIDs(racedDeleted)
                            let racedSet = Set(racedDeleted)
                            committedIDs.removeAll { racedSet.contains($0) }
                        }
                        let finalCommittedIDs = committedIDs
                        anyChanges = true
                        let total = await ftsIndex.totalIndexedCount()
                        await MainActor.run { [weak self] in
                            self?.indexedBodyCount = total
                            self?.errorMessage = nil
                            if !finalCommittedIDs.isEmpty {
                                self?.onIndexedRowIDsUpdated?(finalCommittedIDs)
                            }
                        }
                    }

                    var unavailable: [Int64] = []
                    for msg in unique {
                        if Task.isCancelled { break }
                        let result = await parser.loadPlainTextForIndexing(for: msg.id, cachedMTime: storedVersions[msg.id])
                        switch result {
                        case .unavailable: unavailable.append(msg.id)
                        case .unchanged:
                            if let version = storedVersions[msg.id], version < 0 { unavailable.append(msg.id) }
                        case .parsed(_, _, let version):
                            if version < 0 { unavailable.append(msg.id) }
                        }
                        guard case let .parsed(plainText, attachmentNames, mtime) = result else { continue }
                        if Task.isCancelled { break }
                        let indexedBody: String
                        if attachmentNames.isEmpty {
                            indexedBody = plainText
                        } else {
                            indexedBody = "\(plainText)\n\u{001E}[附件] \(attachmentNames.joined(separator: " "))"
                        }
                        batch.append((
                            rowID: msg.id,
                            subject: msg.subject,
                            sender: "\(msg.senderName) \(msg.senderAddress)",
                            body: indexedBody,
                            fileMTime: mtime,
                            hasAttachments: !attachmentNames.isEmpty
                        ))
                        if batch.count >= 25 {
                            try await flushBatch()
                        }
                    }
                    try Task.checkCancellation()
                    try await flushBatch()
                    next.record(unique.map(\.id), unavailable: unavailable)
                }

                // 2. Prioritize currently visible messages first
                try await indexChunk(visiblePriority)

                if incremental, let reader {
                    // Revalidate missing IDs against Mail before touching files that may have been deleted.
                    let retry = Array(next.missing.prefix(32))
                    next.missing.removeFirst(retry.count)
                    let arrivals = try reader.fetchIndexableMessages(afterRowID: next.newest, limit: pageSize)
                    try await indexChunk(arrivals)
                    if let latest = arrivals.last { next.newest = latest.id }
                    try await indexChunk(reader.fetchIndexableMessages(matching: retry))
                    let history = try reader.fetchIndexableMessages(beforeRowID: next.historyBefore, limit: pageSize)
                    try await indexChunk(history)
                    next.historyBefore = history.count == pageSize ? history.last?.id : nil
                }

                // 3. Page through historical emails using O(log N) ROWID keyset pagination, saving resume progress per page
                if shouldRunFullSweep, let reader {
                    var cursorRowID: Int64? = initialCursor
                    while !Task.isCancelled {
                        let page = try reader.fetchIndexableMessages(beforeRowID: cursorRowID, limit: pageSize)
                        guard !page.isEmpty else {
                            break
                        }
                        try await indexChunk(page)
                        if Task.isCancelled { break }
                        if let lastID = page.last?.id {
                            if cursorRowID == nil { next.newest = page[0].id }
                            cursorRowID = lastID
                            let checkpoint = next
                            await MainActor.run { [weak self] in
                                guard !Task.isCancelled else { return }
                                self?.progress = checkpoint
                                self?.resumeCursorRowID = lastID
                            }
                        }
                        if page.count < pageSize {
                            break
                        }
                        await Task.yield()
                    }
                    if !Task.isCancelled {
                        let total = anyChanges ? await ftsIndex.totalIndexedCount() : nil
                        await ftsIndex.releaseMemory()
                        await MainActor.run { [weak self] in
                            guard !Task.isCancelled else { return }
                            self?.hasCompletedFullSweep = true
                            self?.resumeCursorRowID = nil
                            self?.errorMessage = nil
                            if let total {
                                self?.indexedBodyCount = total
                            }
                        }
                    }
                } else {
                    if anyChanges { await ftsIndex.releaseMemory() }
                    let checkpoint = next
                    await MainActor.run { [weak self] in
                        guard !Task.isCancelled else { return }
                        self?.progress = checkpoint
                        if incremental { self?.errorMessage = nil }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled else { return }
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }
}
