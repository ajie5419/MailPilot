import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif

enum SidebarSelection: Hashable, Sendable {
    case allInbox
    case unread
    case flagged
    case smartTag(MailSmartTag)
    case mailbox(Int64)
}

/// Immutable snapshot of one sidebar/filter selection, evaluated off the main actor.
struct MailListQuery: Sendable {
    let selection: SidebarSelection
    let query: String
    let unreadOnly: Bool
    let attachmentsOnly: Bool
    let since: Date?
    let tags: MailTagSettings

    func fetch(
        reader: EnvelopeIndexReader, limit: Int, after cursor: EnvelopeIndexReader.PageCursor?,
        bodyHitIDs: [Int64], fallbackAttachmentRowIDs: Set<Int64>?, pinnedIDToInclude: Int64?
    ) throws -> (EnvelopeIndexReader.MessagePage, [Int64: [MailSmartTag]], MailMessageSummary?) {
        let mailboxID: Int64?
        let onlyInbox: Bool
        let onlyUnread: Bool
        let onlyFlagged: Bool
        let filterTag: MailSmartTag?

        switch selection {
        case .allInbox:
            mailboxID = nil
            onlyInbox = true
            onlyUnread = false
            onlyFlagged = false
            filterTag = nil
        case .unread:
            mailboxID = nil
            onlyInbox = true
            onlyUnread = true
            onlyFlagged = false
            filterTag = nil
        case .flagged:
            mailboxID = nil
            onlyInbox = false
            onlyUnread = false
            onlyFlagged = true
            filterTag = nil
        case .smartTag(let tag):
            mailboxID = nil
            onlyInbox = true
            onlyUnread = false
            onlyFlagged = false
            filterTag = tag
        case .mailbox(let id):
            mailboxID = id
            onlyInbox = false
            onlyUnread = false
            onlyFlagged = false
            filterTag = nil
        }

        try Task.checkCancellation()
        let preparedRules = MailTagClassifier.PreparedRules(settings: tags)
        let tagPredicate: ((MailMessageSummary) -> Bool)? = filterTag.map { tag in
            { MailTagClassifier.classify($0, prepared: preparedRules).contains(tag) }
        }
        let result = try reader.fetchMessagePage(
            mailboxID: mailboxID,
            onlyInbox: onlyInbox,
            onlyUnread: onlyUnread || unreadOnly,
            onlyFlagged: onlyFlagged,
            onlyWithAttachments: attachmentsOnly,
            sinceDate: since,
            searchQuery: query,
            bodyHitIDs: bodyHitIDs,
            fallbackAttachmentRowIDs: fallbackAttachmentRowIDs,
            limit: limit,
            after: cursor,
            predicate: tagPredicate
        )
        try Task.checkCancellation()
        var pinnedMsg: MailMessageSummary?
        if cursor == nil, let pinnedIDToInclude, !result.messages.contains(where: { $0.id == pinnedIDToInclude }) {
            pinnedMsg = try? reader.fetchMessages(byRowIDs: [pinnedIDToInclude], onlyInbox: onlyInbox).first
        }
        try Task.checkCancellation()
        var tagMap: [Int64: [MailSmartTag]] = [:]
        tagMap.reserveCapacity(result.messages.count + (pinnedMsg == nil ? 0 : 1))
        for msg in result.messages {
            tagMap[msg.id] = MailTagClassifier.classify(msg, prepared: preparedRules)
        }
        if let pinnedMsg {
            tagMap[pinnedMsg.id] = MailTagClassifier.classify(pinnedMsg, prepared: preparedRules)
        }
        return (result, tagMap, pinnedMsg)
    }
}
