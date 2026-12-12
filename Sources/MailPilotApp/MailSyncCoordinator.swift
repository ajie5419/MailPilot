import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif

/// Propagate cancellation to SQLite work running outside the main actor.
func runCancellableMailRead<T: Sendable>(
    priority: TaskPriority = .userInitiated,
    operation: @escaping @Sendable () throws -> T
) async throws -> T {
    let task = Task.detached(priority: priority) {
        try Task.checkCancellation()
        return try operation()
    }
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

/// Owns the current Mail connection and serializes automatic and explicit refresh requests.
@MainActor
final class MailSyncCoordinator {
    struct Connection {
        let reader: EnvelopeIndexReader
        let indexingReader: EnvelopeIndexReader
        let parser: EmlxParser

        init(_ reader: EnvelopeIndexReader) {
            self.reader = reader
            // Index sweeps must not hold the foreground connection lock.
            indexingReader = EnvelopeIndexReader(mailVersionURL: reader.mailVersionURL, databaseURL: reader.databaseURL)
            parser = EmlxParser(mailRootURL: reader.mailVersionURL)
        }
    }

    enum Refresh { case automatic, forced }
    typealias Signature = EnvelopeIndexReader.ChangeSignature
    typealias Snapshot = (signature: Signature, mailboxes: [MailboxInfo])
    typealias Load = @Sendable (EnvelopeIndexReader, Signature?) async throws -> Snapshot?
    typealias Watch = (URL, @escaping @Sendable () -> Void) -> MailDirectoryWatcher?

    private(set) var connection: Connection?
    var onConnectionChanged: ((Connection?) -> Void)?
    var onMailboxes: (([MailboxInfo]) -> Void)?
    var onFailure: ((MailAccessError) -> Void)?
    var canSkipUnchanged: () -> Bool = { true }
    var onFetchFeedback: ((String) -> Void)?

    private let discover: () throws -> EnvelopeIndexReader
    private let watch: Watch
    private let load: Load
    private let fetch: @Sendable () async throws -> Void
    private var watcher: MailDirectoryWatcher?
    private var refreshTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var pending: Refresh?
    private var signature: Signature?
    private var generation: UInt64 = 0

    init(
        discover: @escaping () throws -> EnvelopeIndexReader = { try EnvelopeIndexReader.discoverDefault() },
        watch: @escaping Watch = { MailDirectoryWatcher(directoryURL: $0, onChange: $1) },
        fetch: @escaping @Sendable () async throws -> Void = { try await MailAppleScriptBridge.triggerCheckForNewMail() },
        load: @escaping Load = { reader, previous in
            try await runCancellableMailRead {
                let current = try reader.fetchChangeSignature()
                try Task.checkCancellation()
                guard current != previous else { return nil }
                return (current, try reader.fetchMailboxes())
            }
        }
    ) {
        self.discover = discover
        self.watch = watch
        self.fetch = fetch
        self.load = load
    }

    deinit {
        refreshTask?.cancel()
        wakeTask?.cancel()
        watcher?.stop()
    }

    func connect() {
        generation &+= 1
        let session = generation
        watcher?.stop()
        watcher = nil
        refreshTask?.cancel()
        refreshTask = nil
        wakeTask?.cancel()
        wakeTask = nil
        pending = nil
        signature = nil
        do {
            let reader = try discover()
            connection = Connection(reader)
            watcher = watch(reader.databaseURL.deletingLastPathComponent()) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == session else { return }
                    self.refresh(.automatic)
                }
            }
            onConnectionChanged?(connection)
            refresh()
        } catch {
            connection = nil
            onConnectionChanged?(nil)
            onFailure?(Self.accessError(error))
        }
    }

    func refresh(_ request: Refresh = .forced) {
        guard let reader = connection?.reader else { connect(); return }
        guard refreshTask == nil else {
            // A filesystem event must never downgrade an already queued manual refresh.
            if pending != .forced { pending = request }
            return
        }
        let session = generation
        let previous = request == .automatic && canSkipUnchanged() ? signature : nil
        refreshTask = Task { [weak self, load] in
            defer {
                if let self, self.generation == session {
                    self.refreshTask = nil
                    if let next = self.pending {
                        self.pending = nil
                        self.refresh(next)
                    }
                }
            }
            do {
                let snapshot = try await load(reader, previous)
                guard let self, self.generation == session, !Task.isCancelled, let snapshot else { return }
                self.signature = snapshot.signature
                self.onMailboxes?(snapshot.mailboxes)
            } catch {
                guard let self, self.generation == session, !Task.isCancelled else { return }
                self.signature = nil
                self.onFailure?(Self.accessError(error))
            }
        }
    }

    func waitUntilIdle() async {
        while let task = refreshTask { await task.value }
    }

    func handleWake() {
        wakeTask?.cancel()
        wakeTask = Task { [weak self, fetch] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            try? await fetch()
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func fetchNewMail() {
        Task { [weak self, fetch] in
            do {
                try await fetch()
                self?.onFetchFeedback?("已通知系统 Mail.app 立即收信")
            } catch {
                self?.onFetchFeedback?(error.localizedDescription)
            }
        }
    }

    private static func accessError(_ error: Error) -> MailAccessError {
        error as? MailAccessError ?? .queryFailed(message: error.localizedDescription)
    }
}
