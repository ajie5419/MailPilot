import AppKit
import Foundation
#if canImport(MailPilotCore)
import MailPilotCore
#endif
import UserNotifications

extension AppViewModel {
    // MARK: - Incoming Mail Watermark & Notifications

    func restartIncomingMailChecks() {
        incomingMail.reset()
        checkIncomingMail()
    }

    func checkIncomingMail() {
        guard notificationsEnabled || notchOTPEnabled, let reader else { return }
        incomingMail.check(reader) { [weak self] batch in
            await self?.deliverIncomingMail(batch)
        }
    }

    private func deliverIncomingMail(_ batch: IncomingMailBatch) async {
        let grouped = batch.count > 3
        if grouped, notificationsEnabled, let latest = batch.latest {
            notificationManager.notifyBatchSummary(count: batch.count, latest: latest)
        }
        var pending: [MailMessageSummary] = []
        for message in batch.candidates {
            guard !Task.isCancelled, !grouped || notchOTPEnabled else { return }
            guard canDeliverIncomingMail(message.id) else { continue }
            let extraction = await extractIncomingVerificationCode(for: message)
            guard !Task.isCancelled else { return }
            guard canDeliverIncomingMail(message.id) else { continue }
            if let code = extraction.code {
                presentIncomingCode(code, for: message)
            } else if extraction.needsBodyRetry {
                pending.append(message)
            }
            if !grouped && notificationsEnabled {
                notificationManager.notifyNewMail(message: message, verificationCode: extraction.code)
            }
        }
        if !pending.isEmpty { scheduleDelayedVerificationCodeRetry(for: pending) }
    }

    private func canDeliverIncomingMail(_ id: Int64) -> Bool {
        guard !pendingRemovedIDs.contains(id) else { return false }
        if let override = pendingReadOverrides[id] { return !override.isRead }
        return messages.first(where: { $0.id == id })?.isRead != true
    }

    private func presentIncomingCode(_ code: String, for message: MailMessageSummary) {
        recordIncomingVerificationCode(code, for: message)
        if notchOTPEnabled {
            NotchOTPController.shared.showVerificationCode(
                code: code, sender: message.displaySender, subject: message.subject,
                messageID: message.id, receivedAt: message.dateReceived
            )
        }
    }

    private func extractIncomingVerificationCode(for message: MailMessageSummary) async -> (code: String?, needsBodyRetry: Bool) {
        if let subjectCode = EmlxParser.extractVerificationCode(from: message.subject), !subjectCode.isEmpty {
            return (subjectCode, false)
        }
        guard let parser = emlxParser else { return (nil, false) }
        let quick = await parser.loadVerificationCodeQuick(for: message.id)
        if let bodyCode = quick.code, !bodyCode.isEmpty {
            return (bodyCode, false)
        }
        // Envelope Index rows can commit 1-4 seconds before Mail.app finishes flushing the `.emlx` file.
        if quick.loadStatus != .ready || quick.isPartial {
            return (nil, true)
        }
        return (nil, false)
    }

    /// One retry task per batch, even if many IMAP bodies have not reached disk yet.
    private func scheduleDelayedVerificationCodeRetry(for batch: [MailMessageSummary]) {
        guard let parser = emlxParser else { return }
        let generation = incomingMail.generation
        Task { @MainActor [weak self] in
            var remaining = batch
            for delayMs in [800, 1400, 2200] {
                do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
                guard let self, self.incomingMail.generation == generation else { return }
                var retry: [MailMessageSummary] = []
                for message in remaining where self.canDeliverIncomingMail(message.id) {
                    let quick = await parser.loadVerificationCodeQuick(for: message.id)
                    guard self.incomingMail.generation == generation else { return }
                    guard self.canDeliverIncomingMail(message.id) else { continue }
                    if let code = quick.code, !code.isEmpty {
                        self.presentIncomingCode(code, for: message)
                    } else if quick.loadStatus != .ready || quick.isPartial {
                        retry.append(message)
                    }
                }
                if retry.isEmpty { return }
                remaining = retry
            }
        }
    }

    /// Surfaces an OTP email in the Notch HUD when the user explicitly marks an OTP email unread.
    func surfaceNotchOTPForMarkedUnread(_ message: MailMessageSummary) {
        guard notchOTPEnabled else { return }
        let generation = incomingMail.generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            let extraction = await self.extractIncomingVerificationCode(for: message)
            guard let code = extraction.code, !code.isEmpty,
                  self.notchOTPEnabled, self.incomingMail.generation == generation,
                  self.canDeliverIncomingMail(message.id) else { return }
            self.presentIncomingCode(code, for: message)
        }
    }

    func requestNotificationPermissionOnLaunch() {
        Task {
            let settings = await notificationManager.requestAuthorization()
            self.notificationAuthStatusText = formatAuthStatus(settings)
            self.updateDockUnreadBadge()
        }
    }

    func refreshNotificationStatus() {
        Task {
            let settings = await notificationManager.notificationSettings()
            self.notificationAuthStatusText = formatAuthStatus(settings)
        }
    }

    func sendTestNotification() {
        Task {
            let settings = await notificationManager.requestAuthorization()
            self.notificationAuthStatusText = formatAuthStatus(settings)
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                self.notificationManager.sendTestNotification()
                if settings.alertSetting == .disabled {
                    self.showToast("已发送测试通知，但系统设置中已关闭横幅提醒")
                } else {
                    self.showToast("已发送测试通知")
                }
            } else {
                self.showToast("系统通知权限未开启，请前往系统设置放行 MailPilot")
            }
        }
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func formatAuthStatus(_ settings: UNNotificationSettings) -> String {
        switch settings.authorizationStatus {
        case .authorized:
            var disabled: [String] = []
            if settings.alertSetting == .disabled { disabled.append("横幅已关闭") }
            if settings.badgeSetting == .disabled { disabled.append("角标已关闭") }
            if disabled.isEmpty {
                return "已授权（横幅与角标均已开启）"
            }
            return "已授权，但系统设置中：\(disabled.joined(separator: "、"))"
        case .provisional:
            return "临时授权"
        case .denied:
            return "已拒绝（请在系统设置中开启）"
        case .notDetermined:
            return "未授权"
        @unknown default:
            return "未知"
        }
    }
}
