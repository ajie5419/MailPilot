import Foundation

/// One owner serializes lazy loading, LRU updates and atomic writes. Translations
/// are memory-only; only successful summaries are included in the snapshot.
actor AIResultCache {
    struct Summary: Codable, Sendable {
        let text: String
        let attachmentNames: [String]
    }

    struct Translation: Sendable {
        let text: String
        let notice: String?
    }

    private struct Snapshot: Codable {
        let order: [String]
        let summaries: [String: Summary]
    }

    private let customURL: URL?
    private var loaded = false
    private var summaries: BoundedLRUCache<String, Summary>
    private var translations: BoundedLRUCache<String, Translation>

    init(fileURL: URL? = nil, summaryLimit: Int = 300, translationLimit: Int = 80) {
        customURL = fileURL
        summaries = BoundedLRUCache(capacity: summaryLimit)
        translations = BoundedLRUCache(capacity: translationLimit)
    }

    private var fileURL: URL {
        if let customURL { return customURL }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MailPilot/summary-cache-v3.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        // Legacy unscoped keys cannot identify the model that produced a result.
        summaries.replace(values: snapshot.summaries, order: snapshot.order.filter { !$0.contains("|") })
    }

    func summary(_ key: String) -> Summary? {
        loadIfNeeded()
        return summaries.get(key)
    }

    func storeSummary(_ text: String, attachmentNames: [String], forKey key: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("总结失败：") else { return }
        loadIfNeeded()
        summaries.set(Summary(text: trimmed, attachmentNames: attachmentNames), forKey: key)
        let snapshot = Snapshot(order: summaries.order, summaries: summaries.values)
        let url = fileURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        } catch {
            // A cache miss after relaunch is preferable to losing a successful AI response.
            NSLog("MailPilot: 无法写入摘要缓存 (%ld)", (error as NSError).code)
        }
    }

    func translation(_ key: String) -> Translation? {
        translations.get(key)
    }

    func storeTranslation(_ text: String, notice: String?, forKey key: String) {
        guard !text.isEmpty else { return }
        translations.set(Translation(text: text, notice: notice), forKey: key)
    }
}
