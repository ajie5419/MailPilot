import Foundation
import CryptoKit

public enum AttachmentStore {
    /// Stage beside the destination so rename commits the complete file in one operation.
    public static func saveCopy(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown)
        }
        if resolved == destination.resolvingSymlinksInPath() { return }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".mailpilot-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("attachment")
        try manager.copyItem(at: resolved, to: copy)
        guard rename(copy.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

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
