import Foundation
import CryptoKit

public enum AttachmentStore {
    public static func destination(for attachment: MailAttachment, messageID: Int64, root: URL? = nil) -> URL {
        if let local = attachment.localFileURL { return local }
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let identity = SHA256.hash(data: Data(attachment.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = attachment.filename.replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent("MailPilot/Attachments/\(messageID)/\(identity)", isDirectory: true)
            .appendingPathComponent(["", ".", ".."].contains(name) ? "attachment" : name)
    }

    public static func materialize(_ attachment: MailAttachment, messageID: Int64, root: URL? = nil) throws -> URL {
        let url = destination(for: attachment, messageID: messageID, root: root)
        if attachment.localFileURL != nil {
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw CocoaError(.fileReadNoSuchFile) }
            return url
        }
        guard let data = EmlxParser.decodeAttachmentData(attachment) else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }
}
