import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif

/// Cache ownership stays on the main actor. Parsing and rendering run off it.
@MainActor
final class MessageBodyLoader {
    struct Rendered: Sendable {
        let body: ParsedMailBody
        let attributedPlain: AttributedString
        let hasRemoteResources: Bool
    }

    private var cache = BoundedLRUCache<Int64, Rendered>(capacity: 8)
    private var generation: UInt64 = 0

    func invalidate(_ ids: [Int64]) {
        generation &+= 1
        for id in ids { cache.remove(id) }
    }

    func load(id: Int64, parser: EmlxParser) async -> Rendered? {
        if let hit = cache.get(id) { return hit }
        let start = generation
        guard let result = await Self.render(id: id, parser: parser), !Task.isCancelled else { return nil }
        if start == generation, result.cacheable {
            cache.set(result.value, forKey: id)
        }
        return result.value
    }

    private nonisolated static func render(id: Int64, parser: EmlxParser) async -> (value: Rendered, cacheable: Bool)? {
        guard !Task.isCancelled else { return nil }
        let body = await parser.loadBody(for: id)
        guard !Task.isCancelled else { return nil }
        let text = MailBodyPresentationHelper.linkify(body.plainText)
        let remote = body.rawHTML.map { MailBodyPresentationHelper.containsRemoteResourceURL($0) } ?? false
        let bytes = body.plainText.utf8.count + (body.rawHTML?.utf8.count ?? 0)
            + body.attachments.reduce(0) { $0 + ($1.inlineData?.count ?? 0) }
        return (Rendered(body: body, attributedPlain: text, hasRemoteResources: remote),
                body.loadStatus == .ready && bytes <= 2 * 1024 * 1024)
    }
}
