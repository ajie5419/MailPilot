import Foundation

enum ComposeMode: String {
    case new = "写新邮件"
    case reply = "回复邮件"
    case replyAll = "全部回复"
    case forward = "转发邮件"
}

enum ComposeRecipientField: Hashable {
    case to
    case cc
    case bcc
}

enum ComposeAttachmentStatus: Equatable {
    case preparing(progress: Double, detail: String)
    case ready(sizeBytes: Int64)
    case attaching
    case attached
    case failed(reason: String)

    var isPreparing: Bool {
        if case .preparing = self { return true }
        return false
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var isAttaching: Bool {
        if case .attaching = self { return true }
        return false
    }

    var isAttached: Bool {
        if case .attached = self { return true }
        return false
    }

    var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

struct ComposeAttachmentItem: Identifiable, Equatable {
    let id: UUID
    let url: URL
    var filename: String
    var status: ComposeAttachmentStatus
    var sizeBytes: Int64?

    init(
        id: UUID = UUID(),
        url: URL,
        filename: String? = nil,
        status: ComposeAttachmentStatus = .preparing(progress: 0.05, detail: "准备中…"),
        sizeBytes: Int64? = nil
    ) {
        self.id = id
        self.url = url
        self.filename = filename ?? url.lastPathComponent
        self.status = status
        self.sizeBytes = sizeBytes
    }

    var fileExtension: String {
        url.pathExtension.lowercased()
    }

    var formattedSize: String? {
        guard let bytes = sizeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct ComposeFeedbackBanner: Equatable {
    enum Kind: Equatable {
        case progress(Double?)
        case success
        case warning
        case error
        case info
    }

    let id: UUID
    let kind: Kind
    let message: String
    let detail: String?

    init(id: UUID = UUID(), kind: Kind, message: String, detail: String? = nil) {
        self.id = id
        self.kind = kind
        self.message = message
        self.detail = detail
    }
}

struct ComposeDraftState {
    static let recommendedMaxTotalBytes: Int64 = 25 * 1024 * 1024

    var id: UUID = UUID()
    var revision: Int = 0
    var mode: ComposeMode = .new
    var fromEmail: String = ""
    var toText: String = ""
    var ccText: String = ""
    var bccText: String = ""
    var showBCCField: Bool = false
    var subject: String = ""
    var body: String = ""
    var appliedSignature: String? = nil
    var initialToText: String = ""
    var initialCCText: String = ""
    var initialSubject: String = ""
    var initialBody: String = ""
    var attachments: [ComposeAttachmentItem] = []
    var isSending: Bool = false
    var sendPhaseLabel: String? = nil
    var isAIPolishing: Bool = false
    var pendingAIPolish: String? = nil
    var polishBaseRevision: Int? = nil
    var missingOriginAccountWarning: String? = nil
    var feedbackBanner: ComposeFeedbackBanner? = nil
    var showDiscardConfirmation: Bool = false

    var hasUnsavedChanges: Bool {
        if !attachments.isEmpty { return true }
        if !bccText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if toText != initialToText || ccText != initialCCText || subject != initialSubject { return true }
        if body != initialBody { return true }
        return false
    }

    var isPreparingAttachments: Bool {
        attachments.contains { $0.status.isPreparing }
    }

    var failedAttachmentsCount: Int {
        attachments.filter { $0.status.failureReason != nil }.count
    }

    var readyAttachmentsCount: Int {
        attachments.filter { $0.status.isReady || $0.status.isAttaching || $0.status.isAttached }.count
    }

    var totalAttachmentBytes: Int64 {
        attachments.reduce(0) { sum, item in
            if item.status.failureReason != nil { return sum }
            return sum + (item.sizeBytes ?? 0)
        }
    }

    var formattedTotalAttachmentSize: String {
        ByteCountFormatter.string(fromByteCount: totalAttachmentBytes, countStyle: .file)
    }

    var exceedsRecommendedAttachmentLimit: Bool {
        totalAttachmentBytes > Self.recommendedMaxTotalBytes
    }

    subscript(_ field: ComposeRecipientField) -> String {
        get {
            switch field {
            case .to: return toText
            case .cc: return ccText
            case .bcc: return bccText
            }
        }
        set {
            switch field {
            case .to: toText = newValue
            case .cc: ccText = newValue
            case .bcc: bccText = newValue
            }
        }
    }
}
