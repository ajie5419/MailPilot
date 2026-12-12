import Foundation

/// Only visible mail needs previews. An index update supersedes any pending
/// read for the same IDs, while cancelled batches keep their pending IDs.
@MainActor
final class MessageSnippetStore {
    typealias Fetch = @MainActor ([Int64]) async -> [Int64: String]
    private let fetch: Fetch
    private let changed: () -> Void
    private var visible: Set<Int64> = []
    private var pending: Set<Int64> = []
    private var values: [Int64: String] = [:]
    private var task: Task<Void, Never>?

    init(fetch: @escaping Fetch, changed: @escaping () -> Void) {
        self.fetch = fetch
        self.changed = changed
    }

    subscript(id: Int64) -> String? { values[id] }

    func waitForCurrentFetch() async {
        await task?.value
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func clear() {
        cancel()
        pending.removeAll()
        if !values.isEmpty {
            values.removeAll()
            changed()
        }
    }

    func show(_ ids: [Int64]) {
        cancel()
        visible = Set(ids)
        pending.formIntersection(visible)
        values = values.filter { visible.contains($0.key) }
        pending.formUnion(ids.filter { values[$0] == nil })
        fetchPending()
    }

    func indexed(_ ids: [Int64]) {
        let updates = ids.filter { visible.contains($0) }
        guard !updates.isEmpty else { return }
        pending.formUnion(updates)
        fetchPending()
    }

    func remove(_ ids: [Int64]) {
        cancel()
        visible.subtract(ids)
        pending.subtract(ids)
        let count = values.count
        for id in ids { values.removeValue(forKey: id) }
        if count != values.count { changed() }
        fetchPending()
    }

    private func fetchPending() {
        guard !pending.isEmpty else { return }
        cancel()
        let ids = Array(pending)
        let fetch = fetch
        task = Task { [weak self] in
            let raw = await fetch(ids)
            guard !Task.isCancelled, let self else { return }
            self.pending.subtract(ids)
            var dirty = false
            for (id, snippet) in raw where self.visible.contains(id) {
                let cleaned = Self.cleanListSnippet(snippet)
                if self.values[id] != cleaned {
                    self.values[id] = cleaned
                    dirty = true
                }
            }
            if dirty { self.changed() }
        }
    }

    private nonisolated static func cleanListSnippet(_ raw: String) -> String? {
        var text = raw
        // BodyIndexCoordinator appends attachment filenames using the unambiguous record separator "\n\u{001E}[附件] ".
        if let range = text.range(of: "\n\u{001E}[附件] ") {
            text = String(text[..<range.lowerBound])
        } else if let range = text.range(of: "\u{001E}[附件] ") {
            text = String(text[..<range.lowerBound])
        }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= 120 {
            return collapsed
        }
        return String(collapsed.prefix(120)) + "…"
    }
}
