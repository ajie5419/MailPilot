import Foundation
import SQLite3

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    guard actual == expected else {
        fputs("FAIL [\(label)]: expected '\(expected)', got '\(actual)'\n", stderr)
        exit(1)
    }
}

private func assertTrue(_ condition: Bool, _ label: String) {
    guard condition else {
        fputs("FAIL [\(label)]\n", stderr)
        exit(1)
    }
}

@main
struct StandaloneTestRunner {
    @MainActor
    static func testForwardAndUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let parts = [1, 2].map { value in
            MailAttachment(id: "inline-\(value)", filename: "invoice.pdf", mimeType: "application/pdf",
                           sizeBytes: 1, inlineData: Data([UInt8(value)]))
        }
        let files = try parts.map { try AttachmentStore.materialize($0, messageID: 42, root: root) }
        assertTrue(files[0] != files[1], "same filename has independent storage")
        assertEqual(try files.map { try Data(contentsOf: $0) }, [Data([1]), Data([2])], "both contents retained")
        let destination = root.appendingPathComponent("saved.pdf")
        try AttachmentStore.saveCopy(from: files[0], to: destination)
        try AttachmentStore.saveCopy(from: destination, to: destination)
        assertEqual(try Data(contentsOf: destination), Data([1]), "same path remains intact")
        do {
            try AttachmentStore.saveCopy(from: root.appendingPathComponent("missing"), to: destination)
            assertTrue(false, "missing source must fail")
        } catch {}
        assertEqual(try Data(contentsOf: destination), Data([1]), "failed copy preserves original")
        try AttachmentStore.saveCopy(from: files[1], to: destination)
        assertEqual(try Data(contentsOf: destination), Data([2]), "overwrite publishes complete copy")
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try AttachmentStore.saveCopy(from: files[0], to: folder)
            assertTrue(false, "cannot replace a directory")
        } catch {}
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        assertTrue(remaining.contains("folder") && !remaining.contains(where: { $0.hasPrefix(".mailpilot-") }),
                   "failed rename preserves directory and cleans staging")
        let copy = MailAttachment(filename: "invoice.pdf", mimeType: "application/pdf", sizeBytes: 1, localFileURL: files[0])
        assertEqual(EmlxParser.mergeAttachments(external: [copy], inline: parts), [copy, parts[1]], "only identical copy merged")

        let target = MailMessageSummary(id: 42, messageIDHeader: nil, subject: "test", senderAddress: "",
            senderName: "", dateReceived: Date(), isRead: true, isFlagged: false, mailboxID: 1, mailboxName: "Work")
        let compose = ComposeCoordinator()
        compose.onMaterializeAttachment = { attachment, _ in attachment.localFileURL }
        compose.openForward(for: target, verifiedBody: "test", originalAttachments: [copy, parts[1]])
        assertTrue(compose.draft.isPreparingAttachments, "forward blocks immediately")
        compose.saveDraft()
        assertTrue(!compose.draft.isSending, "cannot save before import")
        for _ in 0..<200 where compose.draft.isPreparingAttachments {
            try await Task.sleep(for: .milliseconds(10))
        }
        assertEqual(compose.draft.readyAttachmentsCount, 1, "successful attachment retained")
        assertEqual(compose.draft.failedAttachmentsCount, 1, "partial failure stays visible")
        compose.draft.toText = "test@example.invalid"
        compose.sendMail()
        assertTrue(!compose.draft.isSending, "failed import blocks sending")
        compose.removeAttachment(compose.draft.attachments[1].id)
        assertEqual(compose.draft.failedAttachmentsCount, 0, "explicit removal clears failure")
        compose.forceClose()

        let receipt = try MailAppleScriptBridge.MoveReceipt(rowID: 42,
            output: ["OK", "account-A", "Work", "Project \"A\"", "END"].joined(separator: "\u{1F}"))
        assertEqual(receipt.path, ["Work", "Project \"A\""], "nested mailbox path retained")
        assertEqual(receipt.accountID, "account-A", "restore scoped to original account")
        for source in [MailAppleScriptBridge.moveScript(rowID: 42, isDelete: true),
                       MailAppleScriptBridge.moveScript(rowID: 42, isDelete: false),
                       MailAppleScriptBridge.restoreScript(receipt)] {
            var error: NSDictionary?
            let compiled = NSAppleScript(source: source)?.compileAndReturnError(&error)
            assertTrue(compiled == true, "compile Mail automation without executing: \(String(describing: error))")
        }
    }

    @MainActor
    static func testSnippetLifetime() async {
        var revision = 1
        let store = MessageSnippetStore(fetch: { ids in
            Dictionary(uniqueKeysWithValues: ids.map { ($0, "  row \($0) v\(revision)\n\u{001E}[附件] report.pdf") })
        }, changed: {})
        store.show([1])
        store.show([2])
        await store.waitForCurrentFetch()
        assertTrue(store[1] == nil, "cancelled list cannot repopulate previews")
        assertEqual(store[2], "row 2 v1", "preview excludes attachment metadata")
        revision = 2
        store.indexed([2])
        await store.waitForCurrentFetch()
        assertEqual(store[2], "row 2 v2", "index update refreshes visible preview")
        store.remove([2])
        assertTrue(store[2] == nil, "deleted preview removed")
    }

    static func testAIProcessingAndCache() async throws {
        await testSnippetLifetime()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("summary.json")
        let cache = AIResultCache(fileURL: file, summaryLimit: 2, translationLimit: 1)
        await cache.storeSummary("A", attachmentNames: ["report.pdf"], forKey: "a")
        await cache.storeSummary("B", attachmentNames: [], forKey: "b")
        assertEqual(await cache.summary("a")?.text, "A", "cache hit promotes A")
        await cache.storeSummary("C", attachmentNames: [], forKey: "c")
        await cache.storeTranslation("private translation", notice: nil, forKey: "t")
        let reopened = AIResultCache(fileURL: file)
        assertEqual(await reopened.summary("a")?.attachmentNames, ["report.pdf"], "summary survives reopen")
        assertTrue(await reopened.summary("b") == nil, "evicted entry absent on disk")
        assertTrue(!(try String(contentsOf: file, encoding: .utf8)).contains("private translation"), "translation stays in memory")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<12 {
                group.addTask { await reopened.storeSummary("reply \(i)", attachmentNames: [], forKey: "key\(i)") }
            }
            try await group.waitForAll()
        }
        let final = AIResultCache(fileURL: file)
        for i in 0..<12 {
            assertEqual(await final.summary("key\(i)")?.text, "reply \(i)", "concurrent writes retain every result")
        }
        let message = MailMessageSummary(id: 42, messageIDHeader: nil, subject: "通知 user@example.com",
            senderAddress: "", senderName: "", dateReceived: Date(), isRead: true, isFlagged: false,
            mailboxID: 1, mailboxName: "Work")
        let body = ParsedMailBody(plainText: String(repeating: "中", count: 3798) + " 13812345678 " +
            String(repeating: "文", count: 22000) + "\nhttps://example.com/track")
        var config = AIConfig(chatGPTModel: "one")
        let translation = await AIContentProcessor.prepareTranslation(message: message, body: body,
            effectiveTarget: .auto, configSnapshot: config)
        assertEqual(translation.target, .english, "auto target after cleanup")
        assertTrue(translation.capped && translation.chunks.allSatisfy { $0.count <= 3800 }, "long translation bounded")
        assertTrue(translation.subject.contains("[EMAIL]") && translation.chunks.contains { $0.contains("[PHONE]") },
                   "mask tokens remain intact at chunk boundary")
        let key = await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "a")
        assertTrue(await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "b") != key, "account isolation")
        config.chatGPTModel = "two"
        assertTrue(await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "a") != key, "model isolation")
        config.chatGPTModel = "one"
        config.maskSensitiveData = false
        assertTrue(await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "a") != key, "masking isolation")
        config.authMode = .apiKey
        let apiKey = await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "scope1")
        assertTrue(await AIContentProcessor.cacheKey(message: message, body: body, config: config, accountID: "scope2") != apiKey,
                   "API credential rotation isolates cached summaries")
    }

    @MainActor
    static func testAISessionIsolation() throws {
        let ai = AIAssistantController(config: AIConfig(), includeAttachments: false)
        let compose = ComposeCoordinator()
        ai.onSessionReset = { compose.discardPendingAIPolish() }
        let first = ChatGPTAccount(id: "first", label: "A", signedIn: true, planEnabled: true)
        ai.chatGPTAccount = first
        let snapshot = ai.requestConfig
        ai.aiMessages = [AIChatMessage(role: .user, content: "private")]
        ai.aiInput = "unsent"
        ai.inlineSummaryText = "summary"
        ai.lastGeneratedDraft = "reply"
        ai.crossMailQAMode = true
        compose.draft.body = "original"
        compose.draft.pendingAIPolish = "suggestion"
        ai.chatGPTAccount = first
        assertEqual(ai.aiMessages.count, 1, "refreshing same account retains conversation")
        ai.chatGPTAccount = ChatGPTAccount(id: "second", label: "B", signedIn: true, planEnabled: true)
        assertTrue(ai.aiMessages.isEmpty && ai.aiInput.isEmpty && ai.inlineSummaryText.isEmpty &&
                   ai.lastGeneratedDraft == nil && !ai.crossMailQAMode, "account switch clears context")
        assertTrue(compose.draft.pendingAIPolish == nil && compose.draft.body == "original", "reset keeps draft")
        assertEqual(snapshot.expectedChatGPTAccountID, "first", "previous request pinned")
        assertEqual(ai.requestConfig.expectedChatGPTAccountID, "second", "new request uses new account")
        let decoded = try JSONDecoder().decode(AIConfig.self, from: JSONEncoder().encode(snapshot))
        assertTrue(decoded.expectedChatGPTAccountID == nil, "request identity is never persisted")
    }

    static func main() async throws {
        try await MailSyncTests.run()
        await NotificationTests.run()
        try await testAISessionIsolation()
        try await testForwardAndUndo()
        try await testAIProcessingAndCache()
        // 1. Plain text .emlx + English OTP extraction
        let rfc822 = """
        From: GitHub <noreply@github.com>
        Subject: Verification
        Content-Type: text/plain; charset=utf-8

        Your verification code is 482910. It expires in 10 minutes.
        """
        let emlxString = "\(rfc822.utf8.count)\n\(rfc822)\n<?xml version=\"1.0\"?><plist></plist>"
        let parsed1 = EmlxParser.parseEmlxData(Data(emlxString.utf8))
        assertTrue(parsed1.plainText.contains("482910"), "plainText contains code")
        assertEqual(parsed1.verificationCode, "482910", "English OTP extraction")

        // 2. Multipart + Base64 + Chinese OTP extraction
        let chineseBody = "您好，本次登录验证码：938271，请勿泄露。"
        let b64 = Data(chineseBody.utf8).base64EncodedString()
        let rawMultipart = """
        Content-Type: multipart/alternative; boundary="bnd123"

        --bnd123
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        \(b64)
        --bnd123
        Content-Type: text/html; charset=utf-8

        <p>HTML fallback</p>
        --bnd123--
        """
        let parsed2 = EmlxParser.parseEmlxData(Data(rawMultipart.utf8))
        assertTrue(parsed2.plainText.contains("938271"), "base64 Chinese body decoded")
        assertEqual(parsed2.verificationCode, "938271", "Chinese OTP extraction")

        // 3. Privacy masking
        let sensitive = "联系 13812345678 或 alice@example.com，密钥 sk-1234567890abcdef1234"
        let masked = PrivacyMasker.mask(sensitive)
        assertTrue(!masked.contains("13812345678"), "phone masked")
        assertTrue(!masked.contains("alice@example.com"), "email masked")
        assertTrue(!masked.contains("sk-1234567890abcdef1234"), "api key masked")
        assertTrue(masked.contains("[PHONE]") && masked.contains("[EMAIL]") && masked.contains("[API_KEY]"), "placeholders present")

        // 4. Read-only Envelope Index SQLite query
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MailPilotTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("Envelope Index")
        var db: OpaquePointer?
        assertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK, "create temp Envelope Index")
        defer { sqlite3_close(db) }

        let schemaSQL = """
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (
            ROWID INTEGER PRIMARY KEY,
            message_id TEXT,
            subject INTEGER,
            sender INTEGER,
            date_received REAL,
            read INTEGER,
            flagged INTEGER,
            deleted INTEGER,
            mailbox INTEGER
        );
        INSERT INTO mailboxes VALUES (1, 'imap://acc/INBOX');
        INSERT INTO subjects VALUES (10, '季度评审会议通知');
        INSERT INTO subjects VALUES (11, '已读测试邮件');
        INSERT INTO addresses VALUES (20, 'boss@company.com', '张总');
        INSERT INTO messages VALUES (100, 'm-1', 10, 20, 1732300000, 0, 1, 0, 1);
        INSERT INTO messages VALUES (101, 'm-2', 11, 20, 1732200000, 1, 0, 0, 1);
        """
        assertEqual(sqlite3_exec(db, schemaSQL, nil, nil, nil), SQLITE_OK, "seed temp Envelope Index")

        let reader = EnvelopeIndexReader(mailVersionURL: tmpDir, databaseURL: dbURL)
        let mailboxes = try reader.fetchMailboxes()
        assertEqual(mailboxes.count, 1, "mailbox count")
        assertEqual(mailboxes[0].displayName, "收件箱", "mailbox humanized name")
        assertEqual(mailboxes[0].unreadCount, 1, "mailbox unread count")

        let unread = try reader.fetchMessages(onlyUnread: true)
        assertEqual(unread.count, 1, "unread filter count")
        assertEqual(unread[0].id, 100, "unread message id")
        assertEqual(unread[0].displaySender, "张总", "sender display name")
        assertTrue(unread[0].isFlagged, "flagged status")

        let searched = try reader.fetchMessages(searchQuery: "评审")
        assertEqual(searched.count, 1, "search filter count")
        assertEqual(searched[0].id, 100, "search message id")

        // 5. Legacy AIAuthMode decoding migrates removed CLI/OAuth modes cleanly to .chatGPT
        let legacyCLI = try JSONDecoder().decode(AIAuthMode.self, from: Data("\"subscription_cli\"".utf8))
        let legacyOAuth = try JSONDecoder().decode(AIAuthMode.self, from: Data("\"oauth_pkce\"".utf8))
        let apiMode = try JSONDecoder().decode(AIAuthMode.self, from: Data("\"api_key\"".utf8))
        assertEqual(legacyCLI, .chatGPT, "legacy subscription_cli decodes to .chatGPT")
        assertEqual(legacyOAuth, .chatGPT, "legacy oauth_pkce decodes to .chatGPT")
        assertEqual(apiMode, .apiKey, "api_key decodes to .apiKey")

        // 6. HTML numeric entities & invisible space cleanup
        let encodedHTML = """
        Content-Type: text/html; charset=utf-8

        <div>&#8202;&#24744;&#20851;&#27880;&#30340;&#x4F5C;&#x8005; Francis_BTC &#8202;</div>
        """
        let parsedHTML = EmlxParser.parseEmlxData(Data(encodedHTML.utf8))
        assertTrue(parsedHTML.plainText.contains("您关注的作者 Francis_BTC"), "HTML numeric/hex entities decoded")
        assertTrue(!parsedHTML.plainText.contains("&#"), "no raw HTML entities left")

        // 9. Sender brand domain normalization & personal webmail filtering
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "service@intl.paypal.com"), "paypal.com", "paypal subdomain normalized")
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "noreply@mail.tradingview.com"), "tradingview.com", "tradingview normalized")
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "notice@mail.aliyun.com"), "aliyun.com", "aliyun normalized")
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "hi@corp.co.uk"), "corp.co.uk", "multi-part TLD preserved")
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "user@163.com"), nil, "personal 163.com excluded")
        assertEqual(SenderDomainHelper.extractBrandDomain(from: "user@gmail.com"), nil, "personal gmail.com excluded")

        // 10. Smart mail tag classification
        let appleOrderTags = MailTagClassifier.classify(
            subject: "We're processing your order W1639842610 - Order Number W1639842610",
            senderName: "Apple Store",
            senderAddress: "orders@apple.com"
        )
        assertTrue(appleOrderTags.contains(.billing) && appleOrderTags.contains(.orderLogistics), "Apple order gets billing + logistics tags")

        let shipTags = MailTagClassifier.classify(
            subject: "订单已发货通知",
            senderName: "16688",
            senderAddress: "notice@16688.com"
        )
        assertTrue(shipTags.contains(.orderLogistics) && shipTags.contains(.notification), "16688 shipment gets logistics + notification tags")

        let otpTags = MailTagClassifier.classify(
            subject: "您的 PayPal 验证码",
            senderName: "PayPal",
            senderAddress: "service@intl.paypal.com"
        )
        assertTrue(otpTags.contains(.verification), "PayPal OTP gets verification tag")

        let loginAlertTags = MailTagClassifier.classify(
            subject: "Failed Client Login",
            senderName: "LIGHTLAYER",
            senderAddress: "support@lightlayer.net"
        )
        assertTrue(loginAlertTags.contains(.notification), "Failed login gets notification tag")

        let welcomeTags = MailTagClassifier.classify(
            subject: "Client:Welcome to Portal",
            senderName: "LIGHTLAYER",
            senderAddress: "support@lightlayer.net"
        )
        assertTrue(welcomeTags.contains(.notification), "Welcome portal gets notification tag")

        var customSettings = MailTagSettings()
        customSettings.customKeywords[MailSmartTag.billing.rawValue] = "lightlayer"
        let customTagged = MailTagClassifier.classify(
            subject: "Monthly Summary",
            senderName: "LIGHTLAYER",
            senderAddress: "support@lightlayer.net",
            settings: customSettings
        )
        assertTrue(customTagged.contains(.billing), "Custom keyword triggers billing tag")

        // 11. MIME attachment parsing (RFC 2047 Chinese filename + Base64 payload)
        let chineseFileName = "季度报告.pdf"
        let encodedName = "=?UTF-8?B?\(Data(chineseFileName.utf8).base64EncodedString())?="
        let pdfBytes = Data("%PDF-1.4 mock content".utf8)
        let multipartWithAtt = """
        Content-Type: multipart/mixed; boundary="mixbnd"

        --mixbnd
        Content-Type: text/plain; charset=utf-8

        请查收附件。
        --mixbnd
        Content-Type: application/pdf; name="\(encodedName)"
        Content-Disposition: attachment; filename="\(encodedName)"
        Content-Transfer-Encoding: base64

        \(pdfBytes.base64EncodedString())
        --mixbnd--
        """
        let parsedWithAtt = EmlxParser.parseEmlxData(Data(multipartWithAtt.utf8))
        assertEqual(parsedWithAtt.attachments.count, 1, "extracts 1 MIME attachment")
        assertEqual(parsedWithAtt.attachments[0].filename, "季度报告.pdf", "decodes RFC 2047 Chinese filename")
        assertEqual(parsedWithAtt.attachments[0].inlineData, pdfBytes, "decodes attachment bytes accurately")

        // 12. Multi-account mailbox URL extraction
        assertEqual(EnvelopeIndexReader.extractAccountID(from: "imap://9643B503-9CD0-4A11/INBOX"), "9643B503-9CD0-4A11", "extracts IMAP account UUID")
        assertEqual(EnvelopeIndexReader.extractAccountID(from: "ews://ABCD-1234/Sent"), "ABCD-1234", "extracts EWS account UUID")
        assertEqual(EnvelopeIndexReader.extractAccountID(from: "local:///Archive"), "local", "maps local mailbox to local")

        // 13. Inline cid: image replacement in HTML emails
        let pngPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let cidEmail = """
        Content-Type: multipart/related; boundary="relbnd"

        --relbnd
        Content-Type: text/html; charset=utf-8

        <p>请看截图：<img src="cid:img001@corp.local" /></p>
        --relbnd
        Content-Type: image/png; name="shot.png"
        Content-Transfer-Encoding: base64
        Content-ID: <img001@corp.local>
        Content-Disposition: inline

        \(pngPayload.base64EncodedString())
        --relbnd--
        """
        let parsedCID = EmlxParser.parseEmlxData(Data(cidEmail.utf8))
        assertTrue(parsedCID.rawHTML?.contains("data:image/png;base64,") == true, "cid image replaced with data URI")
        assertTrue(parsedCID.rawHTML?.contains("cid:") == false, "no unresolved cid reference left")
        assertEqual(parsedCID.attachments.count, 0, "inline cid image not duplicated as attachment")

        // 14. Independent FTS5 local body search index
        let ftsTmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-fts-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: ftsTmpURL) }
        let ftsIndex = BodySearchIndex(databaseURL: ftsTmpURL)
        try await ftsIndex.upsertBatch([
            (rowID: 501, subject: "会议纪要", sender: "alice@corp.com", body: "合同编号 HT-2026-8899 已审批通过，请财务安排付款。"),
            (rowID: 502, subject: "Welcome", sender: "team@app.io", body: "Thanks for signing up for our annual plan.")
        ])
        let cnHits = await ftsIndex.searchRowIDs(query: "HT-2026-8899")
        assertEqual(cnHits, [501], "FTS5 finds contract number in body")
        let zhSubHits = await ftsIndex.searchRowIDs(query: "审批通过")
        assertEqual(zhSubHits, [501], "LIKE fallback finds Chinese substring in body")

        // 15. Apple Mail O(1) bucket path derivation for fast .emlx lookup
        let bucket123456 = EmlxParser.bucketRelativePaths(for: 123456)
        assertEqual(bucket123456[0], "3/2/1/Messages/123456.emlx", "6-digit ROWID bucket path")
        let bucket42 = EmlxParser.bucketRelativePaths(for: 42)
        assertEqual(bucket42[0], "Messages/42.emlx", "small ROWID bucket path")

        // 16. MailDirectoryWatcher detects open-fd WAL writes via kqueue vnode
        let watchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: watchDir) }
        let walURL = watchDir.appendingPathComponent("Envelope Index-wal")
        FileManager.default.createFile(atPath: walURL.path, contents: Data("init".utf8))
        let walHandle = try FileHandle(forWritingTo: walURL)
        defer { try? walHandle.close() }

        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let watcher = MailDirectoryWatcher(directoryURL: watchDir) {
            continuation.yield(())
        }
        defer { watcher.stop() }
        // Append to WAL while keeping file descriptor open (exactly like SQLite WAL mode)
        try walHandle.seekToEnd()
        try walHandle.write(contentsOf: Data("new-mail-wal-frame".utf8))
        let triggered = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        assertTrue(triggered, "MailDirectoryWatcher triggers on open-fd WAL write")

        // 17. Gmail multi-label `labels` table support (message in All Mail with INBOX label)
        let dbTmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-env-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbTmpURL) }
        var testDB: OpaquePointer?
        assertEqual(sqlite3_open(dbTmpURL.path, &testDB), SQLITE_OK, "open temp envelope db")
        let setupSQL = """
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
        INSERT INTO mailboxes VALUES (1, 'imap://GMAIL-ACCT/INBOX');
        INSERT INTO mailboxes VALUES (2, 'imap://GMAIL-ACCT/%5BGmail%5D/All%20Mail');
        INSERT INTO subjects VALUES (10, 'New Gmail Arrival');
        INSERT INTO addresses VALUES (20, 'sender@gmail.com', 'Sender');
        INSERT INTO messages VALUES (100, 999, 10, 20, 1700000000, 0, 0, 0, 2);
        INSERT INTO labels VALUES (100, 1);
        """
        assertEqual(sqlite3_exec(testDB, setupSQL, nil, nil, nil), SQLITE_OK, "seed temp envelope db")
        sqlite3_close(testDB)

        let labelReader = EnvelopeIndexReader(mailVersionURL: dbTmpURL.deletingLastPathComponent(), databaseURL: dbTmpURL)
        let fetchedMbs = try labelReader.fetchMailboxes()
        let inboxMb = fetchedMbs.first { $0.id == 1 }
        let allMailMb = fetchedMbs.first { $0.id == 2 }
        assertEqual(inboxMb?.displayName, "收件箱", "INBOX humanized")
        assertEqual(inboxMb?.unreadCount, 1, "Gmail INBOX unread count includes label-linked messages")
        assertEqual(allMailMb?.displayName, "所有邮件", "All Mail humanized")
        let inboxMsgs = try labelReader.fetchMessages(onlyInbox: true, limit: 10)
        assertEqual(inboxMsgs.map(\.id), [100], "onlyInbox includes Gmail message linked via labels")
        let byBoxMsgs = try labelReader.fetchMessages(mailboxID: 1, limit: 10)
        assertEqual(byBoxMsgs.map(\.id), [100], "mailboxID query includes Gmail message linked via labels")

        // 18. AIConfig never persists plaintext apiKey in JSON / UserDefaults (F05)
        let secretCfg = AIConfig(authMode: .apiKey, baseURL: "https://api.deepseek.com/v1", apiKey: "FAKE-AUDIT-KEY")
        let encodedCfgData = try JSONEncoder().encode(secretCfg)
        let encodedCfgText = String(data: encodedCfgData, encoding: .utf8) ?? ""
        assertTrue(!encodedCfgText.contains("FAKE-AUDIT-KEY"), "encoded AIConfig omits plaintext apiKey")
        let legacyJSON = Data(#"{"authMode":"api_key","baseURL":"https://api.openai.com/v1","apiKey":"LEGACY-KEY","model":"gpt-4o-mini","maskSensitiveData":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(AIConfig.self, from: legacyJSON)
        assertEqual(decodedLegacy.apiKey, "LEGACY-KEY", "legacy plaintext apiKey still decodes for one-time migration")
        assertTrue(
            AIConfig.apiKeyKeychainAccount(for: "https://api.deepseek.com/v1") != AIConfig.apiKeyKeychainAccount(for: "https://api.openai.com/v1"),
            "API key keychain account isolated per provider host"
        )

        // 19. FTS5 update leaves zero stale old tokens & delete works (F09)
        let ftsUpdateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-fts-upd-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: ftsUpdateURL) }
        let ftsUpd = BodySearchIndex(databaseURL: ftsUpdateURL)
        try await ftsUpd.upsertBatch([(rowID: 1, subject: "S", sender: "a@b.com", body: "olduniquetoken 旧合同内容")])
        try await ftsUpd.upsertBatch([(rowID: 1, subject: "S", sender: "a@b.com", body: "newuniquetoken 新审批内容")])
        assertEqual(await ftsUpd.searchRowIDs(query: "olduniquetoken"), [], "FTS5 removes old token after update")
        assertEqual(await ftsUpd.searchRowIDs(query: "newuniquetoken"), [1], "FTS5 indexes new token after update")
        assertEqual(await ftsUpd.searchRowIDs(query: "新审批内容"), [1], "FTS5 trigram matches Chinese substring")
        try await ftsUpd.deleteRowIDs([1])
        assertEqual(await ftsUpd.searchRowIDs(query: "newuniquetoken"), [], "FTS5 removes token after delete")

        do {
            try await ftsUpd.upsertBatch([(rowID: 2, subject: "100%", sender: "a", body: "cache_token")])
            assertEqual(await ftsUpd.searchRowIDs(query: "cache"), [2], "cache initial result")
            try await ftsUpd.upsertBatch([(rowID: 3, subject: "100", sender: "b", body: "cache token")])
            assertEqual(await ftsUpd.searchRowIDs(query: "cache"), [3, 2], "invalidate cached hits after insert")
            assertEqual(await ftsUpd.searchRowIDs(query: "cache", limit: 1), [3], "cached hits respect limit")
            assertEqual(await ftsUpd.searchRowIDs(query: "%"), [2], "literal percent in short body search")
            assertEqual(await ftsUpd.searchRowIDs(query: "_"), [2], "literal underscore in short body search")
            try await ftsUpd.clearAll()
            assertEqual(await ftsUpd.searchRowIDs(query: "_"), [], "invalidate cached hits after clear")
        }

        // 20. Gmail multi-label body search hydration via SQL (F08)
        let gmailHydrated = try labelReader.fetchMessages(byRowIDs: [100], onlyInbox: true)
        assertEqual(gmailHydrated.map(\.id), [100], "fetchMessages(byRowIDs:onlyInbox:) keeps Gmail label-linked inbox mail")
        assertEqual(try labelReader.fetchMaxInboxRowID(), 100, "fetchMaxInboxRowID includes label-linked inbox mail")
        assertEqual(try labelReader.fetchUnreadInboxMessages(afterRowID: 50).map(\.id), [100], "fetchUnreadInboxMessages(afterRowID:) finds new Gmail mail")
        await NotificationTests.testDelayedLabels(fixtureURL: dbTmpURL)

        // 21. Raw 8bit GB18030 email decodes cleanly without mojibake (F15)
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let gbHeader = Data("Content-Type: text/plain; charset=gb18030\r\nContent-Transfer-Encoding: 8bit\r\n\r\n".utf8)
        let gbBody = "你好，测试编码".data(using: gbEncoding)!
        let parsedGB = EmlxParser.parseEmlxData(gbHeader + gbBody)
        assertEqual(parsedGB.plainText, "你好，测试编码", "8bit GB18030 decoded accurately")

        // 23. Attachment regression: raw UTF-8 Chinese filename + byte-exact 8bit binary attachment
        // including internal CRLF (`\r\n`), trailing spaces, and trailing tabs (`\t`)
        let rawBinBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0xFF, 0xFE, 0xC4, 0xE3, 0x20, 0x20, 0x09])
        var attEmailData = Data()
        attEmailData.append(Data("Content-Type: multipart/mixed; boundary=\"attbnd\"\r\n\r\n".utf8))
        attEmailData.append(Data("--attbnd\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n正文内容\r\n".utf8))
        attEmailData.append(Data("--attbnd\r\nContent-Type: application/octet-stream; name=\"合同报告.pdf\"\r\nContent-Disposition: attachment; filename=\"合同报告.pdf\"\r\nContent-Transfer-Encoding: 8bit\r\n\r\n".utf8))
        attEmailData.append(rawBinBytes)
        attEmailData.append(Data("\r\n--attbnd--\r\n".utf8))
        let parsedAttReg = EmlxParser.parseEmlxData(attEmailData)
        assertEqual(parsedAttReg.attachments.count, 1, "8bit attachment extracted")
        assertEqual(parsedAttReg.attachments.first?.filename, "合同报告.pdf", "raw UTF-8 Chinese attachment filename preserved")
        assertEqual(parsedAttReg.attachments.first?.inlineData, rawBinBytes, "8bit attachment preserves CRLF, trailing spaces, and tabs byte-for-byte")

        // 24. Global unbounded FTS5 search + mailbox filter: 101 inbox hits behind 2,200 archive hits must all be returned
        let bigFTSURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-fts-400-\(UUID().uuidString).sqlite")
        let bigEnvURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-env-400-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: bigFTSURL)
            try? FileManager.default.removeItem(at: bigEnvURL)
        }
        let bigFTS = BodySearchIndex(databaseURL: bigFTSURL)
        let padding = String(repeating: "a", count: 32_000)
        var bulkEntries: [(rowID: Int64, subject: String, sender: String, body: String, fileMTime: Double)] = []
        // ROWIDs 1..101 are INBOX; ROWIDs 102..2301 are Archive (higher ROWIDs would crowd out a naive global LIMIT 2000!)
        for i in Int64(1)...Int64(2301) {
            let body = (i == 101) ? "sharedneedle \(padding) TAILMARKER_99999" : "sharedneedle item \(i)"
            bulkEntries.append((rowID: i, subject: "S\(i)", sender: "u@example.com", body: body, fileMTime: 100.0))
        }
        try await bigFTS.upsertBatchWithMTime(bulkEntries)
        let allNeedleHits = await bigFTS.searchRowIDs(query: "sharedneedle", limit: nil)
        assertEqual(allNeedleHits.count, 2301, "unbounded FTS5 search returns all 2,301 hits")

        var bigDB: OpaquePointer?
        assertEqual(sqlite3_open(bigEnvURL.path, &bigDB), SQLITE_OK, "open big temp env db")
        var bigSeedSQL = """
        BEGIN;
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        INSERT INTO mailboxes VALUES (1, 'imap://ACCT/INBOX');
        INSERT INTO mailboxes VALUES (2, 'imap://ACCT/Archive');
        INSERT INTO subjects VALUES (1, 'Test');
        INSERT INTO addresses VALUES (1, 'u@example.com', 'User');
        """
        for i in 1...2301 {
            let mb = i <= 101 ? 1 : 2
            bigSeedSQL += "INSERT INTO messages VALUES (\(i), \(i), 1, 1, \(1700000000 + i), 0, 0, 0, \(mb));\n"
        }
        bigSeedSQL += "COMMIT;"
        assertEqual(sqlite3_exec(bigDB, bigSeedSQL, nil, nil, nil), SQLITE_OK, "seed 2,301 messages")
        sqlite3_close(bigDB)

        let bigReader = EnvelopeIndexReader(mailVersionURL: bigEnvURL.deletingLastPathComponent(), databaseURL: bigEnvURL)
        let inboxOnlyHits = try bigReader.fetchMessages(byRowIDs: allNeedleHits, onlyInbox: true)
        assertEqual(inboxOnlyHits.count, 101, "all 101 inbox hits returned even behind 2,200 archive hits")
        do {
            let scoped = try bigReader.fetchMessagePage(onlyInbox: true, searchQuery: "sharedneedle",
                bodyHitIDs: allNeedleHits, limit: 100)
            assertEqual(scoped.messages.count, 100, "mailbox filter applied before body hit limit")
            let remaining = try bigReader.fetchMessagePage(onlyInbox: true, searchQuery: "sharedneedle",
                bodyHitIDs: allNeedleHits, limit: 100, after: scoped.nextCursor)
            assertEqual(remaining.messages.map(\.id), [1], "last inbox hit behind archive matches")
        }
        let tailHits = await bigFTS.searchRowIDs(query: "TAILMARKER_99999")
        assertEqual(tailHits, [101], "long email tail beyond 32,000 chars is searchable")
        let versions = try await bigFTS.indexedVersions(in: [101])
        assertEqual(versions[101], 100.0, "indexedVersions returns stored file_mtime")

        // 26. Quoted-printable CRLF soft line break regression (`hello=\r\nworld` -> `helloworld`)
        let qpCRLF = "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nhello=\r\nworld\r\nhttps://example.com/verify?token=3Dabc=\r\ndef&ok=3D1\r\n=E4=BD=\r\n=A0=E5=A5=BD\r\npadded= \t\r\njoined"
        let parsedQPCRLF = EmlxParser.parseEmlxData(Data(qpCRLF.utf8))
        assertTrue(parsedQPCRLF.plainText.contains("helloworld"), "QP CRLF soft line break unfolds hello=\\r\\nworld to helloworld")
        assertTrue(!parsedQPCRLF.plainText.contains("hello="), "QP CRLF soft line break leaves no trailing '='")
        assertTrue(parsedQPCRLF.plainText.contains("https://example.com/verify?token=abcdef&ok=1"), "QP CRLF soft line break preserves split URLs")
        assertTrue(parsedQPCRLF.plainText.contains("你好"), "QP CRLF soft line break across multi-byte UTF-8 sequence decodes cleanly")
        assertTrue(parsedQPCRLF.plainText.contains("paddedjoined"), "QP transport-padded soft line break unfolds cleanly")

        let qpHTML = "Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n<a href=3D\"https://example.com/a=\r\nb\">hello=\r\nworld</a>"
        let parsedQPHTML = EmlxParser.parseEmlxData(Data(qpHTML.utf8))
        assertEqual(parsedQPHTML.plainText, "helloworld", "QP CRLF HTML plainText unfolds cleanly")
        assertTrue(parsedQPHTML.rawHTML?.contains("href=\"https://example.com/ab\"") == true, "QP CRLF HTML link unfolds cleanly")

        // 27. Search pagination without body index: 2,100 subject hits must paginate cleanly past first 200
        let pagedEnvURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-env-search-page-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: pagedEnvURL) }
        var pagedDB: OpaquePointer?
        assertEqual(sqlite3_open(pagedEnvURL.path, &pagedDB), SQLITE_OK, "open paged search db")
        var pagedSeedSQL = """
        BEGIN;
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        INSERT INTO mailboxes VALUES (1, 'imap://ACCT/INBOX');
        INSERT INTO subjects VALUES (1, 'Quarterly Report Batch');
        INSERT INTO subjects VALUES (2, 'Unrelated Notice');
        INSERT INTO addresses VALUES (1, 'u@example.com', 'User');
        """
        for i in 1...2100 {
            pagedSeedSQL += "INSERT INTO messages VALUES (\(i), \(i), 1, 1, \(1700000000 + i), 0, 0, 0, 1);\n"
        }
        // Add 1 body-only candidate with newer timestamp to test chronological merged pagination as well
        pagedSeedSQL += "INSERT INTO messages VALUES (9001, 9001, 2, 1, \(1700000000 + 3000), 0, 0, 0, 1);\n"
        pagedSeedSQL += "COMMIT;"
        assertEqual(sqlite3_exec(pagedDB, pagedSeedSQL, nil, nil, nil), SQLITE_OK, "seed 2,100 subject hits")
        sqlite3_close(pagedDB)

        let pagedReader = EnvelopeIndexReader(mailVersionURL: pagedEnvURL.deletingLastPathComponent(), databaseURL: pagedEnvURL)
        // Body index is empty (`bodyHitIDs: []`)
        let searchPage1 = try pagedReader.fetchMessagePage(onlyInbox: true, searchQuery: "Quarterly Report", bodyHitIDs: [], limit: 200)
        assertEqual(searchPage1.messages.count, 200, "search page 1 returns first 200 of 2,100 title hits")
        assertTrue(searchPage1.hasMore, "search page 1 reports hasMore = true when 2,100 title hits exist without body index")
        let searchPage2 = try pagedReader.fetchMessagePage(onlyInbox: true, searchQuery: "Quarterly Report", bodyHitIDs: [], limit: 400)
        assertEqual(searchPage2.messages.count, 400, "search page 2 loads next page to 400 hits")
        assertTrue(searchPage2.hasMore, "search page 2 still has more pages")
        let searchPageFinal = try pagedReader.fetchMessagePage(onlyInbox: true, searchQuery: "Quarterly Report", bodyHitIDs: [], limit: 2200)
        assertEqual(searchPageFinal.messages.count, 2100, "final search page loads all 2,100 title hits")
        assertTrue(!searchPageFinal.hasMore, "final search page reports hasMore = false")
        // Merged subject + body hit pagination preserves exact newest-first ordering and pagination
        let mergedPage1 = try pagedReader.fetchMessagePage(onlyInbox: true, searchQuery: "Quarterly Report", bodyHitIDs: [9001], limit: 200)
        assertEqual(mergedPage1.messages.count, 200, "merged search page 1 stays capped at 200")
        assertEqual(mergedPage1.messages.first?.id, 9001, "newest body-only hit ranks first in merged search page 1")
        assertTrue(mergedPage1.hasMore, "merged search page 1 reports hasMore = true")

        do {
            let sparse = try pagedReader.fetchMessagePage(onlyInbox: true, onlyWithAttachments: true,
                fallbackAttachmentRowIDs: [3, 5, 7], limit: 2)
            assertEqual(sparse.messages.map(\.id), [7, 5], "attachment fallback reaches beyond 1,500 candidates")
            let tail = try pagedReader.fetchMessagePage(onlyInbox: true, onlyWithAttachments: true,
                fallbackAttachmentRowIDs: [3, 5, 7], limit: 2, after: sparse.nextCursor)
            assertEqual(tail.messages.map(\.id), [3], "attachment cursor returns final match")
            assertTrue(!tail.hasMore, "attachment tail is complete")
            let tagged = try pagedReader.fetchMessagePage(limit: 2, predicate: { $0.id % 600 == 0 })
            assertEqual(tagged.messages.map(\.id), [1800, 1200], "sparse tag fills page")
            assertTrue(tagged.hasMore, "sparse tag lookahead")
            var writer: OpaquePointer?
            assertEqual(sqlite3_open(pagedEnvURL.path, &writer), SQLITE_OK, "open page mutation fixture")
            defer { sqlite3_close(writer) }
            let mutation = """
            UPDATE messages SET date_received=1700000500 WHERE ROWID BETWEEN 450 AND 550;
            UPDATE messages SET date_received=NULL WHERE ROWID <= 4;
            UPDATE subjects SET subject='100%_done' WHERE ROWID=2;
            """
            assertEqual(sqlite3_exec(writer, mutation, nil, nil, nil), SQLITE_OK, "seed tied and missing dates")
            assertEqual(try pagedReader.fetchMessagePage(searchQuery: "_", limit: 10).messages.map(\.id), [9001], "literal underscore")
            var page = try pagedReader.fetchMessagePage(searchQuery: "Quarterly", bodyHitIDs: [9001, 500], limit: 37)
            var ids = page.messages.map(\.id)
            assertEqual(sqlite3_exec(writer, "INSERT INTO messages VALUES (9999,9999,1,1,1800000000,0,0,0,1);", nil, nil, nil), SQLITE_OK, "insert new mail between pages")
            while page.hasMore {
                guard let cursor = page.nextCursor, ids.count <= 2101 else { fatalError("non-advancing cursor") }
                page = try pagedReader.fetchMessagePage(searchQuery: "Quarterly", bodyHitIDs: [9001, 500], limit: 37, after: cursor)
                ids.append(contentsOf: page.messages.map(\.id))
            }
            assertEqual(ids, [9001] + (1...2100).reversed().map { Int64($0) }, "stable mixed search pagination across insert and ties")
            let cancelled = Task.detached {
                try pagedReader.fetchMessagePage(limit: 20, predicate: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                })
            }
            do {
                _ = try await cancelled.value
                fatalError("cancelled query returned a page")
            } catch is CancellationError { }
            let nullPage = try pagedReader.fetchMessagePage(limit: 2, predicate: { $0.id <= 4 })
            let nullTail = try pagedReader.fetchMessagePage(limit: 2, after: nullPage.nextCursor)
            assertEqual(nullTail.messages.map(\.id), [2, 1], "resume inside NULL timestamp group")
        }

        do {
            let request = MailListQuery(selection: .allInbox, query: "", unreadOnly: false,
                                        attachmentsOnly: false, since: nil, tags: MailTagSettings())
            let (first, tags, pin) = try request.fetch(reader: pagedReader, limit: 2, after: nil,
                bodyHitIDs: [], fallbackAttachmentRowIDs: nil, pinnedIDToInclude: 1)
            assertEqual(pin?.id, 1, "pinned message fetched outside page")
            assertTrue(tags[1] != nil && first.messages.count == 2, "pin has tags without taking a page slot")
            let (next, _, extra) = try request.fetch(reader: pagedReader, limit: 2, after: first.nextCursor,
                bodyHitIDs: [], fallbackAttachmentRowIDs: nil, pinnedIDToInclude: 1)
            assertTrue(extra == nil && Set(first.messages.map(\.id)).isDisjoint(with: next.messages.map(\.id)), "append does not re-fetch pin")
        }

        // 29. Low-memory indexing path: checks mtime before reading and skips unchanged .emlx
        let idxMailRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-idx-\(UUID().uuidString)", isDirectory: true)
        let idxMsgDir = idxMailRoot.appendingPathComponent("INBOX.mbox/Data/Messages", isDirectory: true)
        try FileManager.default.createDirectory(at: idxMsgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: idxMailRoot) }
        let idxEmlxURL = idxMsgDir.appendingPathComponent("42.emlx")
        let idxRFC822 = "Content-Type: text/plain; charset=utf-8\r\n\r\nIndexed plain text body."
        try Data("\(idxRFC822.utf8.count)\n\(idxRFC822)\n".utf8).write(to: idxEmlxURL)

        let idxParser = EmlxParser(mailRootURL: idxMailRoot)
        let firstIdx = await idxParser.loadPlainTextForIndexing(for: 42, cachedMTime: nil)
        var capturedMTime: Double = 0
        if case let .parsed(text, _, mtime) = firstIdx {
            assertEqual(text, "Indexed plain text body.", "plainTextOnly extracts text accurately")
            capturedMTime = mtime
        } else {
            assertTrue(false, "first loadPlainTextForIndexing should parse")
        }
        let secondIdx = await idxParser.loadPlainTextForIndexing(for: 42, cachedMTime: capturedMTime)
        if case .unchanged = secondIdx {
            assertTrue(true, "unchanged mtime skips reading .emlx")
        } else {
            assertTrue(false, "unchanged mtime should return .unchanged")
        }

        // 30. Large attachment lazy parsing & on-demand decoding (zero upfront attachment decode on file-backed .emlx)
        let bigAttRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-bigatt-\(UUID().uuidString)", isDirectory: true)
        let bigAttDir = bigAttRoot.appendingPathComponent("INBOX.mbox/Data/Messages", isDirectory: true)
        try FileManager.default.createDirectory(at: bigAttDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bigAttRoot) }
        let bigPayload = Data((0..<(2 * 1024 * 1024)).map { UInt8($0 & 0xFF) })
        let bigBase64 = bigPayload.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        var bigMime = Data()
        bigMime.append(Data("Content-Type: multipart/mixed; boundary=\"bigbnd\"\r\n\r\n".utf8))
        bigMime.append(Data("--bigbnd\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nShort 53-byte body for lazy large-attachment testing!\r\n".utf8))
        bigMime.append(Data("--bigbnd\r\nContent-Type: application/pdf; name=\"report.pdf\"\r\nContent-Disposition: attachment; filename=\"report.pdf\"\r\nContent-Transfer-Encoding: base64\r\n\r\n".utf8))
        bigMime.append(Data(bigBase64.utf8))
        bigMime.append(Data("\r\n--bigbnd--\r\n".utf8))
        var bigEmlx = Data("\(bigMime.count)\n".utf8)
        bigEmlx.append(bigMime)
        let bigEmlxURL = bigAttDir.appendingPathComponent("77.emlx")
        try bigEmlx.write(to: bigEmlxURL)

        let bigAttParser = EmlxParser(mailRootURL: bigAttRoot)
        let lazyBody = await bigAttParser.loadBody(for: 77)
        assertEqual(lazyBody.plainText, "Short 53-byte body for lazy large-attachment testing!", "lazy parse extracts plain text accurately")
        assertEqual(lazyBody.attachments.count, 1, "lazy parse discovers 1 attachment")
        assertTrue(lazyBody.attachments[0].inlineData == nil, "file-backed attachment stays lazy (inlineData == nil)")
        assertTrue(lazyBody.attachments[0].sourceByteRange != nil, "lazy attachment records exact byte range")
        let decodedOnDemand = EmlxParser.decodeAttachmentData(lazyBody.attachments[0])
        assertEqual(decodedOnDemand, bigPayload, "on-demand decodeAttachmentData reproduces exact 2 MiB attachment bytes")
        if case let .parsed(indexedText, indexedAttNames, _) = await bigAttParser.loadPlainTextForIndexing(for: 77, cachedMTime: nil) {
            assertEqual(indexedText, "Short 53-byte body for lazy large-attachment testing!", "plain-text indexing extracts body cleanly")
            assertEqual(indexedAttNames, ["report.pdf"], "plain-text indexing collects large attachment filename without decoding payload")
        } else {
            assertTrue(false, "loadPlainTextForIndexing should parse big attachment email")
        }

        // 31. Keyset cursor pagination (`fetchIndexableMessages(beforeRowID:limit:)`) scans all rows with zero gaps/duplicates
        let keysetDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-keyset-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: keysetDBURL) }
        var keysetDB: OpaquePointer?
        assertEqual(sqlite3_open(keysetDBURL.path, &keysetDB), SQLITE_OK, "open keyset db")
        var keysetSQL = """
        BEGIN;
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        INSERT INTO mailboxes VALUES (1, 'imap://ACCT/INBOX');
        INSERT INTO mailboxes VALUES (2, 'imap://ACCT/Archive');
        INSERT INTO subjects VALUES (1, 'History');
        INSERT INTO addresses VALUES (1, 'u@example.com', 'User');
        """
        for i in 1...1050 {
            let mb = (i % 5 == 0) ? 1 : 2
            // Intentionally give an older ROWID (10) a very recent timestamp to test bounded top-K cutoff accuracy!
            let ts = (i == 10) ? (1700000000 + 99999) : (1700000000 + i)
            keysetSQL += "INSERT INTO messages VALUES (\(i), \(i), 1, 1, \(ts), 0, 0, 0, \(mb));\n"
        }
        keysetSQL += "COMMIT;"
        assertEqual(sqlite3_exec(keysetDB, keysetSQL, nil, nil, nil), SQLITE_OK, "seed 1,050 rows")
        sqlite3_close(keysetDB)

        let keysetReader = EnvelopeIndexReader(mailVersionURL: keysetDBURL.deletingLastPathComponent(), databaseURL: keysetDBURL)
        var collectedIDs: [Int64] = []
        var cursor: Int64? = nil
        while true {
            let page = try keysetReader.fetchIndexableMessages(beforeRowID: cursor, limit: 200)
            if page.isEmpty { break }
            collectedIDs.append(contentsOf: page.map(\.id))
            cursor = page.last?.id
            if page.count < 200 { break }
        }
        assertEqual(collectedIDs.count, 1050, "keyset pagination visits all 1,050 rows")
        assertEqual(Set(collectedIDs).count, 1050, "keyset pagination yields zero duplicates")
        assertEqual(collectedIDs.first, 1050, "keyset starts at highest ROWID")
        assertEqual(collectedIDs.last, 1, "keyset finishes at lowest ROWID")

        assertEqual(try keysetReader.existingRowIDs(in: collectedIDs), Set(collectedIDs), "prune checks all chunks")
        let brokenURL = keysetDBURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: brokenURL) }
        var brokenDB: OpaquePointer?
        assertEqual(sqlite3_open(brokenURL.path, &brokenDB), SQLITE_OK, "open failing prune fixture")
        defer { sqlite3_close(brokenDB) }
        let brokenReader = EnvelopeIndexReader(mailVersionURL: brokenURL.deletingLastPathComponent(), databaseURL: brokenURL)
        do {
            _ = try brokenReader.existingRowIDs(in: [1])
            fatalError("missing messages table must not report deleted mail")
        } catch MailAccessError.queryFailed { }
        let failingView = """
        CREATE VIEW messages AS SELECT 1 AS ROWID, 0 AS deleted
        UNION ALL SELECT 2, ('x' LIKE 'x' ESCAPE 'xx');
        """
        assertEqual(sqlite3_exec(brokenDB, failingView, nil, nil, nil), SQLITE_OK, "create runtime failure")
        do {
            _ = try brokenReader.existingRowIDs(in: [1, 2])
            fatalError("step failure must not return partial live IDs")
        } catch MailAccessError.queryFailed { }

        var sweepFaultDB: OpaquePointer?
        assertEqual(sqlite3_open(keysetDBURL.path, &sweepFaultDB), SQLITE_OK, "open sweep fault fixture")
        let faultSQL = """
        ALTER TABLE messages RENAME TO original_messages;
        CREATE VIEW messages AS SELECT ROWID AS ROWID, message_id, subject, sender,
          CASE WHEN ROWID = 849 THEN ('x' LIKE 'x' ESCAPE 'xx') ELSE date_received END AS date_received,
          read, flagged, deleted, mailbox FROM original_messages;
        """
        assertEqual(sqlite3_exec(sweepFaultDB, faultSQL, nil, nil, nil), SQLITE_OK, "inject second-page failure")
        do {
            _ = try keysetReader.fetchIndexableMessages(beforeRowID: 851, limit: 200)
            fatalError("interrupted page must not count as end of history")
        } catch MailAccessError.queryFailed { }
        assertEqual(sqlite3_exec(sweepFaultDB, "DROP VIEW messages; ALTER TABLE original_messages RENAME TO messages;", nil, nil, nil), SQLITE_OK, "restore readable history")
        sqlite3_close(sweepFaultDB)
        let resumed = try keysetReader.fetchIndexableMessages(beforeRowID: 851, limit: 200)
        assertEqual(resumed.map(\.id), Array(collectedIDs[200..<400]), "retry from last complete cursor")

        // 32. Bounded top-K search hydration keeps newer inbox hit even at low ROWID without hydrating all hits
        let allHitIDs = (1...1050).reversed().map { Int64($0) }
        let boundedPage = try keysetReader.fetchMessagePage(onlyInbox: true, searchQuery: "NoTitleMatch", bodyHitIDs: allHitIDs, limit: 50)
        assertEqual(boundedPage.messages.count, 50, "bounded top-K returns exact page size 50")
        assertTrue(boundedPage.hasMore, "bounded top-K reports hasMore = true for 210 inbox hits")
        assertEqual(boundedPage.messages.first?.id, 10, "bounded top-K still finds newest-dated inbox hit at low ROWID=10")

        // 33. BodySearchIndex surfaces SQLite write errors and rolls back failed batches atomically
        let invalidDBDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-invalid-fts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidDBDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: invalidDBDir) }
        let brokenIndex = BodySearchIndex(databaseURL: invalidDBDir)
        var threwOpenError = false
        do {
            try await brokenIndex.upsertBatch([(rowID: 1, subject: "S", sender: "a@b.com", body: "content")])
        } catch let err as BodySearchIndexError {
            if case .openFailed = err {
                threwOpenError = true
            }
        }
        assertTrue(threwOpenError, "opening directory as BodySearchIndex throws BodySearchIndexError.openFailed")

        let rollbackFTSURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-fts-rollback-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: rollbackFTSURL) }
        let rollbackIndex = BodySearchIndex(databaseURL: rollbackFTSURL)
        try await rollbackIndex.upsertBatch([(rowID: 1, subject: "Keep", sender: "a@b.com", body: "initial_keep_token")])
        var faultDB: OpaquePointer?
        assertEqual(sqlite3_open(rollbackFTSURL.path, &faultDB), SQLITE_OK, "open rollback db for fault trigger")
        assertEqual(
            sqlite3_exec(
                faultDB,
                "CREATE TRIGGER fail_row_3 BEFORE INSERT ON indexed_rows WHEN new.row_id = 3 BEGIN SELECT RAISE(ABORT, 'simulated write fault'); END;",
                nil, nil, nil
            ),
            SQLITE_OK,
            "install fault trigger"
        )
        sqlite3_close(faultDB)

        var threwWriteError = false
        do {
            try await rollbackIndex.upsertBatch([
                (rowID: 2, subject: "Partial", sender: "a@b.com", body: "partial_should_rollback"),
                (rowID: 3, subject: "Boom", sender: "a@b.com", body: "fault_trigger_row")
            ])
        } catch let err as BodySearchIndexError {
            if case .sqliteError = err {
                threwWriteError = true
            }
        }
        assertTrue(threwWriteError, "mid-batch SQLite failure throws BodySearchIndexError.sqliteError")
        assertEqual(try await rollbackIndex.allIndexedRowIDs(), [1], "failed batch rolls back row 2 atomically and preserves row 1")
        assertEqual(await rollbackIndex.searchRowIDs(query: "partial_should_rollback"), [], "rolled-back row leaves no FTS tokens")

        var recoverDB: OpaquePointer?
        assertEqual(sqlite3_open(rollbackFTSURL.path, &recoverDB), SQLITE_OK, "open rollback db to remove fault trigger")
        assertEqual(sqlite3_exec(recoverDB, "DROP TRIGGER fail_row_3;", nil, nil, nil), SQLITE_OK, "drop fault trigger")
        sqlite3_close(recoverDB)
        try await rollbackIndex.upsertBatch([
            (rowID: 2, subject: "Recovered", sender: "a@b.com", body: "partial_should_rollback"),
            (rowID: 3, subject: "Recovered3", sender: "a@b.com", body: "recovered_row_3")
        ])
        assertEqual(await rollbackIndex.totalIndexedCount(), 3, "retry after rollback commits full batch cleanly")

        // 34. AIService context budget filters error/blank messages and trims older history deterministically
        let noisyHistory: [AIChatMessage] = [
            AIChatMessage(role: .user, content: "m1_oldest"),
            AIChatMessage(role: .assistant, content: "   \n  "),
            AIChatMessage(role: .assistant, content: "请求失败：网络超时", isError: true),
            AIChatMessage(role: .assistant, content: "m2_reply"),
            AIChatMessage(role: .user, content: "m3_question"),
            AIChatMessage(role: .assistant, content: "m4_newest")
        ]
        let countTrimmed = AIService.prepareHistory(
            noisyHistory,
            budget: AIService.ContextBudget(maxHistoryMessages: 2, maxHistoryChars: 1000, maxMessageChars: 500)
        )
        assertEqual(countTrimmed.messages.map(\.content), ["m3_question", "m4_newest"], "prepareHistory keeps newest 2 valid messages in chronological order")
        assertEqual(countTrimmed.droppedCount, 2, "prepareHistory counts only omitted valid messages (excluding error/blank)")

        let charTrimmed = AIService.prepareHistory(
            [
                AIChatMessage(role: .user, content: String(repeating: "a", count: 30)),
                AIChatMessage(role: .assistant, content: String(repeating: "b", count: 30)),
                AIChatMessage(role: .user, content: String(repeating: "c", count: 30))
            ],
            budget: AIService.ContextBudget(maxHistoryMessages: 10, maxHistoryChars: 65, maxMessageChars: 100)
        )
        assertEqual(charTrimmed.messages.count, 2, "prepareHistory enforces total character budget")
        assertEqual(charTrimmed.droppedCount, 1, "prepareHistory reports 1 dropped message under char budget")
        assertEqual(charTrimmed.messages.first?.content, String(repeating: "b", count: 30), "prepareHistory keeps contiguous newest tail")

        let clippedSingle = AIService.prepareHistory(
            [AIChatMessage(role: .assistant, content: String(repeating: "x", count: 120))],
            budget: AIService.ContextBudget(maxHistoryMessages: 5, maxHistoryChars: 50, maxMessageChars: 80)
        )
        assertEqual(clippedSingle.messages.count, 1, "oversized newest message is clipped instead of dropping all history")
        assertTrue((clippedSingle.messages.first?.content.count ?? 999) <= 50, "oversized newest message fits within maxHistoryChars")

        // 35. Compose attachment script generation, error parsing, and pre-flight file validation
        let sampleAttachURL = URL(fileURLWithPath: "/tmp/mailpilot-sample-report.pdf")
        let generatedScript = MailAppleScriptBridge.buildComposeScript(
            from: "me@example.com",
            to: ["dest@example.com"],
            cc: [],
            subject: "带附件测试",
            body: "",
            attachmentURLs: [sampleAttachURL],
            shouldSend: true
        )
        assertTrue(generatedScript.contains("content:\"\\n\""), "empty body with attachments injects newline so last paragraph exists")
        assertTrue(generatedScript.contains("set attachAlias0 to (POSIX file \"/tmp/mailpilot-sample-report.pdf\") as alias"), "POSIX alias resolves outside tell Mail block")
        assertTrue(generatedScript.contains("tell content of newMsg"), "attachment is added to content of newMsg")
        assertTrue(generatedScript.contains("return \"ATTACH_FAILED:0:\" & errMsg"), "per-attachment error includes exact index")

        let parsedAttachErr = MailAppleScriptBridge.parseAttachFailure("ATTACH_FAILED:2:Mail got an error: Can't make alias")
        assertEqual(parsedAttachErr?.index, 2, "parseAttachFailure extracts exact attachment index")
        assertEqual(parsedAttachErr?.reason, "Mail got an error: Can't make alias", "parseAttachFailure preserves colons in error reason")
        assertTrue(MailAppleScriptBridge.parseAttachFailure("OK") == nil, "parseAttachFailure ignores OK response")

        let missingAttachURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-nonexistent-\(UUID().uuidString).pdf")
        var caughtMissingAttach = false
        do {
            try await MailAppleScriptBridge.sendMessage(
                from: nil,
                to: ["dest@example.com"],
                cc: [],
                subject: "Missing test",
                body: "hello",
                attachmentURLs: [missingAttachURL]
            )
        } catch let err as MailComposeAttachmentError {
            if case .fileMissing(let idx, let filename) = err {
                caughtMissingAttach = (idx == 0 && filename == missingAttachURL.lastPathComponent)
            }
        }
        assertTrue(caughtMissingAttach, "sendMessage fails fast with MailComposeAttachmentError.fileMissing before calling Mail.app")

        let dirAttachURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-dir-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAttachURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirAttachURL) }
        var caughtDirAttach = false
        do {
            try await MailAppleScriptBridge.saveDraft(
                from: nil,
                to: [],
                cc: [],
                subject: "Dir test",
                body: "",
                attachmentURLs: [dirAttachURL]
            )
        } catch let err as MailComposeAttachmentError {
            if case .isDirectory(let idx, let filename) = err {
                caughtDirAttach = (idx == 0 && filename == dirAttachURL.lastPathComponent)
            }
        }
        assertTrue(caughtDirAttach, "saveDraft rejects directory attachment with MailComposeAttachmentError.isDirectory")

        // 36. MailDirectoryWatcher detects writes and atomic replacements to Envelope Index-wal
        let fallbackWatchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-watch-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackWatchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fallbackWatchDir) }
        let fakeDB = fallbackWatchDir.appendingPathComponent("Envelope Index")
        let fakeWAL = fallbackWatchDir.appendingPathComponent("Envelope Index-wal")
        try Data("init".utf8).write(to: fakeDB)
        try Data("wal0".utf8).write(to: fakeWAL)

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            func current() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let hitCounter = CounterBox()
        let fallbackWatcher = MailDirectoryWatcher(directoryURL: fallbackWatchDir) {
            hitCounter.increment()
        }
        defer { fallbackWatcher.stop() }
        try await Task.sleep(for: .milliseconds(150))
        try Data("wal1-new-mail-commit".utf8).write(to: fakeWAL)
        let waitDeadline = Date().addingTimeInterval(3.0)
        while hitCounter.current() == 0 && Date() < waitDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        assertTrue(hitCounter.current() > 0, "MailDirectoryWatcher fires on Envelope Index-wal write")

        // 37. EnvelopeIndexReader fetchRecipients (To/CC/dedup) & local contact search autocomplete
        let contactDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-contacts-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: contactDBURL) }
        var contactDB: OpaquePointer?
        assertEqual(sqlite3_open(contactDBURL.path, &contactDB), SQLITE_OK, "create synthetic contacts Envelope Index")
        let contactSchema = """
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, address INTEGER, type INTEGER, position INTEGER);
        INSERT INTO addresses (ROWID, address, comment) VALUES
            (1, 'alice@company.com', 'Alice Chen'),
            (2, 'bob@company.com', 'Bob Wang'),
            (3, 'carol@partner.io', '张敏 Carol'),
            (4, 'secret@company.com', 'Hidden BCC'),
            (5, 'ALICE@company.com', 'Alice Chen'),
            (6, 'not-an-email', 'Invalid Entry');
        INSERT INTO recipients (ROWID, message, address, type, position) VALUES
            (1, 100, 1, 0, 0),
            (2, 100, 5, 0, 1),
            (3, 100, 2, 1, 0),
            (4, 100, 3, 1, 1),
            (5, 100, 4, 2, 0);
        """
        assertEqual(sqlite3_exec(contactDB, contactSchema, nil, nil, nil), SQLITE_OK, "seed recipients & addresses")
        sqlite3_close(contactDB)

        let contactReader = EnvelopeIndexReader(mailVersionURL: contactDBURL.deletingLastPathComponent(), databaseURL: contactDBURL)
        let fetchedRecipients = try contactReader.fetchRecipients(for: 100)
        assertEqual(fetchedRecipients.count, 3, "fetchRecipients returns deduplicated To + CC and omits BCC")
        assertEqual(fetchedRecipients[0].address, "alice@company.com", "first recipient is To Alice")
        assertTrue(!fetchedRecipients[0].isCC, "Alice is To recipient")
        assertEqual(fetchedRecipients[1].address, "bob@company.com", "second recipient is CC Bob")
        assertTrue(fetchedRecipients[1].isCC, "Bob is CC recipient")
        assertEqual(fetchedRecipients[2].address, "carol@partner.io", "third recipient is CC Carol")

        let byPrefix = try contactReader.searchContacts(query: "ali", limit: 5)
        assertEqual(byPrefix.count, 1, "searchContacts deduplicates case-insensitive duplicate addresses")
        assertEqual(byPrefix.first?.address.lowercased(), "alice@company.com", "searchContacts matches email prefix")
        assertEqual(byPrefix.first?.frequency, 2, "searchContacts aggregates frequency across duplicate address rows")

        let byChineseName = try contactReader.searchContacts(query: "张敏", limit: 5)
        assertEqual(byChineseName.first?.address, "carol@partner.io", "searchContacts matches Chinese display name")

        // 38. BCC AppleScript generation & AccountCustomization backward-compatible signature decoding
        let bccScript = MailAppleScriptBridge.buildComposeScript(
            from: "me@example.com",
            to: ["alice@company.com"],
            cc: ["bob@company.com"],
            bcc: ["audit@company.com"],
            subject: "BCC Test",
            body: "hello",
            attachmentURLs: [],
            shouldSend: true
        )
        assertTrue(bccScript.contains("make new bcc recipient at end of bcc recipients with properties {address:\"audit@company.com\"}"), "buildComposeScript emits bcc recipient")

        let legacyCustomJSON = Data(#"{"senderDisplayName":"Jay","sidebarName":"Work"}"#.utf8)
        let decodedLegacyCustom = try JSONDecoder().decode(AccountCustomization.self, from: legacyCustomJSON)
        assertEqual(decodedLegacyCustom.senderDisplayName, "Jay", "legacy AccountCustomization keeps senderDisplayName")
        assertEqual(decodedLegacyCustom.signature, "", "legacy AccountCustomization defaults signature to empty string")

        // 39. AttachmentTextExtractor extracts CSV/HTML/RTF text, enforces budgets, and skips unsupported formats
        let csvData = Data("项目,金额,日期\n差旅报销,1280.50,2026-11-20\n".utf8)
        let csvRes = AttachmentTextExtractor.extract(data: csvData, filename: "报销单.csv", mimeType: "text/csv")
        if case .extracted(let extracted) = csvRes {
            assertTrue(extracted.text.contains("1280.50"), "AttachmentTextExtractor decodes CSV text accurately")
            assertEqual(extracted.method, "表格文本", "CSV uses 表格文本 method label")
            assertTrue(!extracted.wasTruncated, "short CSV is not truncated")
        } else {
            assertTrue(false, "CSV extraction should succeed")
        }

        let longTextData = Data(String(repeating: "A", count: 900).utf8)
        let clippedRes = AttachmentTextExtractor.extract(data: longTextData, filename: "notes.txt", maxChars: 200)
        if case .extracted(let extracted) = clippedRes {
            assertEqual(extracted.text.count, 200, "AttachmentTextExtractor enforces maxChars budget")
            assertTrue(extracted.wasTruncated, "clipped text marks wasTruncated = true")
        } else {
            assertTrue(false, "TXT extraction should succeed")
        }

        let zipRes = AttachmentTextExtractor.extract(data: Data([0x50, 0x4B, 0x03, 0x04]), filename: "archive.zip")
        if case .skipped(let name, _) = zipRes {
            assertEqual(name, "archive.zip", "unsupported binary archive is skipped cleanly")
        } else {
            assertTrue(false, "ZIP archive should be skipped")
        }

        // 40. EmlxParser.parseForIndexing collects attachment names & BodySearchIndex indexes them + has_attachments + snippets
        let attachIdxEmlx = """
        999
        From: billing@vendor.com
        Subject: Monthly Statement
        Content-Type: multipart/mixed; boundary="mix-idx"

        --mix-idx
        Content-Type: text/plain; charset="utf-8"

        Please review the attached invoice summary.
        --mix-idx
        Content-Type: application/pdf; name="Q4_Invoice_2026.pdf"
        Content-Disposition: attachment; filename="Q4_Invoice_2026.pdf"
        Content-Transfer-Encoding: base64

        JVBERi0xLjQK
        --mix-idx--
        """
        let indexedParsed = EmlxParser.parseForIndexing(Data(attachIdxEmlx.utf8))
        assertTrue(indexedParsed.plainText.contains("attached invoice summary"), "parseForIndexing keeps plain text")
        assertEqual(indexedParsed.attachmentNames, ["Q4_Invoice_2026.pdf"], "parseForIndexing collects MIME attachment filename")

        let attachFTSURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-fts-attach-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: attachFTSURL) }
        let attachFTS = BodySearchIndex(databaseURL: attachFTSURL)
        try await attachFTS.upsertBatchWithMetadata([
            (rowID: 701, subject: "Monthly Statement", sender: "billing@vendor.com", body: "\(indexedParsed.plainText)\n[附件] Q4_Invoice_2026.pdf", fileMTime: 100.0, hasAttachments: true),
            (rowID: 702, subject: "Plain Greeting", sender: "friend@example.com", body: "Just saying hello", fileMTime: 100.0, hasAttachments: false)
        ])
        let attSearchHits = await attachFTS.searchRowIDs(query: "Q4_Invoice_2026")
        assertEqual(attSearchHits, [701], "BodySearchIndex finds message by indexed attachment filename")
        let withAttIDs = await attachFTS.fetchRowIDsWithAttachments()
        assertEqual(withAttIDs, Set([701]), "fetchRowIDsWithAttachments returns only rows flagged with attachments")
        let snippets = await attachFTS.fetchSnippets(for: [701, 702], maxChars: 120)
        assertTrue(snippets[701]?.contains("Q4_Invoice_2026.pdf") == true, "fetchSnippets returns bounded body excerpt")

        // 41. EnvelopeIndexReader date-range and native attachment-table filters
        let filterDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailpilot-filter-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: filterDBURL) }
        var filterDB: OpaquePointer?
        assertEqual(sqlite3_open(filterDBURL.path, &filterDB), SQLITE_OK, "create synthetic filter db")
        let nowTS = Date().timeIntervalSince1970
        let oldTS = nowTS - 40 * 86400
        let filterSQL = """
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, message INTEGER, name TEXT);
        INSERT INTO mailboxes VALUES (1, 'imap://ACCT1/INBOX');
        INSERT INTO subjects VALUES (1, 'Recent With PDF'), (2, 'Recent Plain'), (3, 'Old With PDF');
        INSERT INTO addresses VALUES (1, 'ops@company.com', 'Ops');
        INSERT INTO messages VALUES
            (1, 1, 1, \(nowTS - 3600), 0, 0, 0, 1),
            (2, 2, 1, \(nowTS - 1800), 1, 0, 0, 1),
            (3, 3, 1, \(oldTS), 0, 0, 0, 1);
        INSERT INTO attachments VALUES (1, 1, 'recent.pdf'), (2, 3, 'old.pdf');
        """
        assertEqual(sqlite3_exec(filterDB, filterSQL, nil, nil, nil), SQLITE_OK, "seed filter db")
        sqlite3_close(filterDB)

        let filterReader = EnvelopeIndexReader(mailVersionURL: filterDBURL.deletingLastPathComponent(), databaseURL: filterDBURL)
        let recentCutoff = Date().addingTimeInterval(-7 * 86400)
        let recentPage = try filterReader.fetchMessagePage(onlyInbox: true, sinceDate: recentCutoff, limit: 50)
        assertEqual(Set(recentPage.messages.map(\.id)), Set([1, 2]), "sinceDate filters out 40-day-old email")
        let recentAttPage = try filterReader.fetchMessagePage(onlyInbox: true, onlyWithAttachments: true, sinceDate: recentCutoff, limit: 50)
        assertEqual(recentAttPage.messages.map(\.id), [1], "combined sinceDate + onlyWithAttachments matches only row 1")

        // 42. MailTagClassifier UTF-8 fast path preserves exact Unicode canonical equivalence & grapheme boundaries
        var unicodeSettings = MailTagSettings()
        unicodeSettings.customKeywords[MailSmartTag.meeting.rawValue] = "café, ガ"
        unicodeSettings.customKeywords[MailSmartTag.billing.rawValue] = "i"
        let preparedUnicode = MailTagClassifier.PreparedRules(settings: unicodeSettings)
        assertTrue(
            MailTagClassifier.classify(subject: "Cafe\u{0301} sync", senderName: "Team", senderAddress: "a@b.com", prepared: preparedUnicode).contains(.meeting),
            "NFD Cafe\\u{0301} matches NFC custom keyword café"
        )
        assertTrue(
            MailTagClassifier.classify(subject: "カ\u{3099}イド", senderName: "Team", senderAddress: "a@b.com", prepared: preparedUnicode).contains(.meeting),
            "NFD Katakana voiced mark matches precomposed ガ"
        )
        assertTrue(
            !MailTagClassifier.classify(subject: "OTP\u{0301} test", senderName: "Bob", senderAddress: "bob@example.com", prepared: preparedUnicode).contains(.verification),
            "Combining accent on P in OTP\\u{0301} does not false-match ASCII otp"
        )
        assertTrue(
            !MailTagClassifier.classify(subject: "İ", senderName: "Bob", senderAddress: "bob@example.com", prepared: preparedUnicode).contains(.billing),
            "Turkish dotted İ does not false-match ASCII custom keyword i"
        )
        assertTrue(
            MailTagClassifier.classify(subject: "发票与账单提醒", senderName: "Stripe", senderAddress: "billing@stripe.com", prepared: preparedUnicode).contains(.billing),
            "CJK + ASCII fast path matches built-in billing keywords"
        )

        // 43. Verification code extraction: Chinese/English positive, negative, CJK no-boundary & ReDoS guard
        assertEqual(EmlxParser.extractVerificationCode(from: "【阿里云】您的验证码为 531820，5分钟内有效"), "531820", "Chinese keyword-before-code")
        assertEqual(EmlxParser.extractVerificationCode(from: "842916 是您的登录验证码，请勿泄露"), "842916", "Chinese code-before-keyword")
        assertEqual(EmlxParser.extractVerificationCode(from: "登录提醒842916是您的登录验证码"), "842916", "Chinese code-before-keyword without space before digits")
        assertEqual(EmlxParser.extractVerificationCode(from: "Your GitHub verification code: 709412"), "709412", "English keyword-before-code")
        let prompt = "Please enter the code to verify your account."
        assertEqual(EmlxParser.extractVerificationCode(from: prompt + "\n012345\nNever share your verification code."), "012345", "Standalone account code before disclaimer")
        assertEqual(EmlxParser.extractVerificationCode(from: "Enter this code to verify your email address:\r\n\r\n  765432  \r\n"), "765432", "Email verification with blank line")
        assertEqual(EmlxParser.extractVerificationCode(from: prompt + "\nOrder number\n123456"), nil, "No unrelated intervening text")
        assertEqual(EmlxParser.extractVerificationCode(from: prompt + "\n123456-789"), nil, "Reject partial identifier")
        assertEqual(EmlxParser.extractVerificationCode(from: "Order number\n123456\nNever share your verification code."), nil, "Footer alone does not identify a code")
        assertEqual(EmlxParser.extractVerificationCode(from: "492817 is your OpenAI verification code."), "492817", "English code-before-keyword")
        assertEqual(EmlxParser.extractVerificationCode(from: "492817 is your Microsoft Entra ID verification code."), "492817", "English code-before-keyword with 3-word brand")
        assertEqual(EmlxParser.extractVerificationCode(from: "19.2026 is your order code."), nil, "Rejects decimal/order code false positive")
        assertEqual(EmlxParser.extractVerificationCode(from: "123456 is your ZIP code."), nil, "Rejects ZIP code false positive")
        let redosPayload = "123456 " + String(repeating: " ", count: 8000) + "is your verification"
        let redosStart = DispatchTime.now().uptimeNanoseconds
        assertEqual(EmlxParser.extractVerificationCode(from: redosPayload), nil, "ReDoS payload returns nil")
        let redosElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - redosStart) / 1_000_000.0
        assertTrue(redosElapsedMs < 50.0, "English code-before-keyword regex stays linear under 8000 spaces (\(redosElapsedMs)ms)")

        // 44. EnvelopeIndexReader pooled connection + change signature & EmlxParser quick OTP extraction
        let sigDir = FileManager.default.temporaryDirectory.appendingPathComponent("mp-sig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sigDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sigDir) }
        let sigDBURL = sigDir.appendingPathComponent("Envelope Index")
        var sigDB: OpaquePointer?
        assertEqual(sqlite3_open(sigDBURL.path, &sigDB), SQLITE_OK, "create change signature test db")
        let sigDDL = """
        CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
        CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
        CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT);
        CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, subject INTEGER, sender INTEGER, date_received REAL, read INTEGER, flagged INTEGER, deleted INTEGER, mailbox INTEGER);
        CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
        INSERT INTO mailboxes VALUES (1, 'imap://ACC/INBOX'), (2, 'imap://ACC/%5BGmail%5D/All%20Mail');
        INSERT INTO subjects VALUES (1, 'Hello');
        INSERT INTO addresses VALUES (1, 'a@example.com', 'Alice');
        INSERT INTO messages VALUES (1, 1, 1, 1, 1700000000, 0, 0, 0, 2);
        """
        assertEqual(sqlite3_exec(sigDB, sigDDL, nil, nil, nil), SQLITE_OK, "seed change signature db")
        let sigReader = EnvelopeIndexReader(mailVersionURL: sigDir, databaseURL: sigDBURL)
        let sig1 = try sigReader.fetchChangeSignature()
        let sig1Repeat = try sigReader.fetchChangeSignature()
        assertEqual(sig1, sig1Repeat, "change signature stays identical across no-op reads")
        assertEqual(sqlite3_exec(sigDB, "INSERT INTO labels VALUES (1, 1);", nil, nil, nil), SQLITE_OK, "insert Gmail label")
        let sig2 = try sigReader.fetchChangeSignature()
        assertTrue(sig2 != sig1, "change signature detects Gmail labels table change")
        assertEqual(sqlite3_exec(sigDB, "UPDATE messages SET read = 1 WHERE ROWID = 1;", nil, nil, nil), SQLITE_OK, "mark read")
        let sig3 = try sigReader.fetchChangeSignature()
        assertTrue(sig3 != sig2, "change signature detects read status change")
        assertEqual(sqlite3_exec(sigDB, "UPDATE messages SET mailbox = 1 WHERE ROWID = 1;", nil, nil, nil), SQLITE_OK, "move read unflagged message between mailboxes")
        let sig4 = try sigReader.fetchChangeSignature()
        assertTrue(sig4 != sig3, "change signature detects moving a read, unflagged message between mailboxes")
        assertEqual(sqlite3_exec(sigDB, "UPDATE labels SET mailbox_id = 2 WHERE message_id = 1 AND mailbox_id = 1;", nil, nil, nil), SQLITE_OK, "swap Gmail label in-place")
        let sig5 = try sigReader.fetchChangeSignature()
        assertTrue(sig5 != sig4, "change signature detects in-place Gmail label reassignment without count change")
        sqlite3_close(sigDB)

        let quickMsgDir = sigDir.appendingPathComponent("ACC/INBOX.mbox/1/Data/Messages")
        try FileManager.default.createDirectory(at: quickMsgDir, withIntermediateDirectories: true)
        let quickRaw = "From: a@b.com\r\nSubject: Security\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nYour verification code is 918273."
        let quickRawData = Data(quickRaw.utf8)
        var quickEmlx = Data("\(quickRawData.count)\n".utf8)
        quickEmlx.append(quickRawData)
        try quickEmlx.write(to: quickMsgDir.appendingPathComponent("99.emlx"))
        try quickEmlx.write(to: quickMsgDir.appendingPathComponent("100.partial.emlx"))
        let quickParser = EmlxParser(mailRootURL: sigDir)
        let qFull = await quickParser.loadVerificationCodeQuick(for: 99)
        assertEqual(qFull.code, "918273", "quick OTP extracts code from full .emlx")
        assertEqual(qFull.loadStatus, .ready, "quick OTP reports .ready for full .emlx")
        assertEqual(qFull.isPartial, false, "quick OTP reports isPartial=false for full .emlx")
        let qPartial = await quickParser.loadVerificationCodeQuick(for: 100)
        assertEqual(qPartial.code, "918273", "quick OTP extracts code from .partial.emlx")
        assertEqual(qPartial.isPartial, true, "quick OTP reports isPartial=true for .partial.emlx")
        let qMissing = await quickParser.loadVerificationCodeQuick(for: 99999)
        assertEqual(qMissing.loadStatus, .missing, "quick OTP reports .missing when absent")

        // 45. TranslationTextCleaner strips URLs, tracking links & footer boilerplate while preserving real content & mask tokens
        let noisyNewsletter = """
        View this email in your browser: https://clicks.example.com/view?id=abc123&utm_source=newsletter

        ![Logo](https://cdn.example.com/logo.png)
        ========================================

        Your order #ORD-9921 ($49.00) has shipped!
        Track your package [here](https://clicks.example.com/ls/click?upn=u001.very-long-tracking-token-1234567890).
        Contact [EMAIL] or [PHONE] if you have questions (https://help.example.com/ticket/9921).
        <https://tracking.example.com/pixel?uid=888>

        ----------------------------------------
        Unsubscribe | Privacy Policy | Terms of Service
        © 2026 Example Corp. All rights reserved.
        Please do not reply to this email.
        """
        let cleanedNewsletter = TranslationTextCleaner.clean(noisyNewsletter)
        assertTrue(cleanedNewsletter.contains("Your order #ORD-9921 ($49.00) has shipped!"), "keeps main body sentence & order/amount")
        assertTrue(cleanedNewsletter.contains("Track your package here."), "unwraps Markdown link label without URL")
        assertTrue(cleanedNewsletter.contains("[EMAIL]") && cleanedNewsletter.contains("[PHONE]"), "preserves PrivacyMasker placeholders")
        assertTrue(!cleanedNewsletter.contains("https://"), "strips all raw and tracking URLs")
        assertTrue(!cleanedNewsletter.contains("Unsubscribe"), "strips footer nav boilerplate")
        assertTrue(!cleanedNewsletter.contains("All rights reserved"), "strips copyright footer")
        assertTrue(!cleanedNewsletter.contains("View this email"), "strips view-in-browser header")
        assertTrue(!cleanedNewsletter.contains("===="), "strips decorative dividers")

        let urlHeavyPlain = """
        Order confirmed (https://clicks.example.com/ls/click?upn=u001.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
        View Invoice (https://clicks.example.com/ls/click?upn=u001.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
        Manage Subscription (https://clicks.example.com/ls/click?upn=u001.cccccccccccccccccccccccccccccccccccccccccccccccccccc)
        """
        let cleanHTML = """
        <html><body><p>Your invoice #INV-2026 is ready for $19.99.</p><a href="https://clicks.example.com/ls/click?upn=u001.dddddddd">View Invoice</a></body></html>
        """
        let preparedFromHTML = TranslationTextCleaner.prepareForTranslation(plainText: urlHeavyPlain, rawHTML: cleanHTML)
        assertTrue(preparedFromHTML.contains("Your invoice #INV-2026 is ready for $19.99."), "prefers stripped HTML when plainText is URL-heavy")
        assertTrue(!preparedFromHTML.contains("https://"), "prepared HTML text contains no tracking URLs")

        let onlyURLBody = "https://example.com/only-link"
        assertEqual(
            TranslationTextCleaner.prepareForTranslation(plainText: onlyURLBody, rawHTML: nil),
            onlyURLBody,
            "falls back to original text when body contains only a URL"
        )

        let githubActionsEmail = """
        View results: https://github.com/ajie5419/CalmMouse/actions/runs/47780867579

        Jobs:
        • Build and Test failed (3 annotations)

        -- 
        You are receiving this because you are subscribed to this thread.
        Manage your GitHub Actions notifications: https://github.com/settings/notifications?email_source=notifications&email_token=AGQDU2YROSYZOWHCEI4Y4CL54ZTF7A5CNFSNUACDM5
        """
        let cleanedGitHub = TranslationTextCleaner.clean(githubActionsEmail)
        assertEqual(
            cleanedGitHub,
            "Jobs:\n• Build and Test failed (3 annotations)",
            "GitHub Actions email keeps Jobs list and strips View results, --, subscription footer, and notification URL"
        )
        let explanatoryWithURL = "For details on the failure, see: https://github.com/org/repo/actions/runs/1"
        assertEqual(
            TranslationTextCleaner.clean(explanatoryWithURL),
            "For details on the failure, see:",
            "preserves explanatory clause before a stripped URL"
        )

        try await ChatGPTTests.run()
        try await PerformanceTests.run()
        print("ALL MAILPILOT TEST SUITES PASSED")
    }
}
