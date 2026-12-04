import AppKit
import SwiftUI

struct NotchOTPItem: Identifiable, Equatable {
    /// Non-nil for real emails in Mail.app; `nil` for Settings preview items.
    let messageID: Int64?
    let id: String
    let code: String
    let sender: String
    let subject: String
    let receivedAt: Date

    init(messageID: Int64?, code: String, sender: String, subject: String, receivedAt: Date = Date()) {
        self.messageID = messageID
        self.id = messageID.map { "msg-\($0)" } ?? "preview-\(code)-\(Int(receivedAt.timeIntervalSince1970 * 1000))"
        self.code = code
        self.sender = sender
        self.subject = subject
        self.receivedAt = receivedAt
    }
}

struct NotchDisplayMetrics: Equatable {
    let screenFrame: NSRect
    let visibleFrame: NSRect
    let hasPhysicalNotch: Bool
    /// Width of the physical notch cutout (or baseline collapsed width on non-notch displays).
    let notchWidth: CGFloat
    /// Height of the physical notch cutout (`0` on non-notch displays).
    let notchHeight: CGFloat
    /// Horizontal center of the notch (equals screen midX on symmetric hardware).
    let notchCenterX: CGFloat

    static func resolve(for screen: NSScreen) -> NotchDisplayMetrics {
        let frame = screen.frame
        let visible = screen.visibleFrame
        let topInset = screen.safeAreaInsets.top

        if topInset > 0,
           let leftArea = screen.auxiliaryTopLeftArea,
           let rightArea = screen.auxiliaryTopRightArea,
           leftArea.width > 0,
           rightArea.width > 0 {
            let rawNotchWidth = frame.width - leftArea.width - rightArea.width
            let clampedWidth = max(150, min(rawNotchWidth, 260))
            let clampedHeight = max(28, min(topInset, 46))
            let centerX = leftArea.maxX + rawNotchWidth * 0.5
            return NotchDisplayMetrics(
                screenFrame: frame,
                visibleFrame: visible,
                hasPhysicalNotch: true,
                notchWidth: clampedWidth,
                notchHeight: clampedHeight,
                notchCenterX: centerX
            )
        }

        return NotchDisplayMetrics(
            screenFrame: frame,
            visibleFrame: visible,
            hasPhysicalNotch: false,
            notchWidth: 184,
            notchHeight: 0,
            notchCenterX: frame.midX
        )
    }

    var expandedBodyWidth: CGFloat {
        if hasPhysicalNotch {
            // Keep comfortable visible wings beside the physical camera notch and prevent
            // long senders + 8-digit codes + "已复制" pills from ever wrapping vertically.
            return max(notchWidth + 244, 424)
        }
        return 436
    }

    var expandedBodyHeight: CGFloat {
        hasPhysicalNotch ? (notchHeight + 60) : 66
    }

    var topEarRadius: CGFloat {
        hasPhysicalNotch ? 13 : 0
    }

    var panelFrame: NSRect {
        let horizontalShadowPad: CGFloat = 20
        let bottomShadowPad: CGFloat = 22
        let topPad: CGFloat = hasPhysicalNotch ? 0 : 8

        let totalWidth = expandedBodyWidth + topEarRadius * 2 + horizontalShadowPad * 2
        let totalHeight = topPad + expandedBodyHeight + bottomShadowPad

        let originX = round(notchCenterX - totalWidth * 0.5)
        let topAnchorY: CGFloat = hasPhysicalNotch ? screenFrame.maxY : visibleFrame.maxY
        let originY = round(topAnchorY - totalHeight)
        return NSRect(x: originX, y: originY, width: totalWidth, height: totalHeight)
    }
}

/// Non-activating borderless floating panel so clicking Copy in the notch never steals focus
/// from the browser or terminal where the user is about to press Cmd+V.
private final class NotchOTPPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Prevent AppKit from clamping the panel downward below the macOS menu bar / notch bezel.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Observable state backing `NotchOTPView` (avoids SwiftUI state-macro dependency under bare `swiftc`).
@MainActor
final class NotchOTPState: ObservableObject {
    @Published var items: [NotchOTPItem] = []
    @Published var currentIndex: Int = 0
    @Published var isExpanded: Bool = false
    @Published var copiedItemID: String?
    @Published var copyFailedItemID: String?
    @Published var isHovering: Bool = false
    @Published var metrics: NotchDisplayMetrics = NotchDisplayMetrics(
        screenFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 875),
        hasPhysicalNotch: false,
        notchWidth: 184,
        notchHeight: 0,
        notchCenterX: 720
    )

    var currentItem: NotchOTPItem? {
        guard !items.isEmpty else { return nil }
        let safeIndex = max(0, min(currentIndex, items.count - 1))
        return items[safeIndex]
    }
}

@MainActor
final class NotchOTPController: NSObject {
    static let shared = NotchOTPController()

    private let state = NotchOTPState()
    private var panel: NotchOTPPanel?
    private var expandTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var tearDownTask: Task<Void, Never>?
    private var copyFollowUpTask: Task<Void, Never>?
    private var recentlyCopiedMessageIDs: Set<Int64> = []
    private var isObservingScreenChanges = false

    private var onCopyCode: ((String, Int64) -> Bool)?
    private var onOpenMessage: ((Int64) -> Void)?

    private static let defaultAutoDismissSeconds: Double = 12.0
    private static let hoverExitDismissSeconds: Double = 5.0
    private static let maxStackedItems = 3

    private override init() {
        super.init()
    }

    func bindHandlers(
        onCopyCode: @escaping (String, Int64) -> Bool,
        onOpenMessage: @escaping (Int64) -> Void
    ) {
        self.onCopyCode = onCopyCode
        self.onOpenMessage = onOpenMessage
    }

    func showVerificationCode(
        code: String,
        sender: String,
        subject: String,
        messageID: Int64,
        receivedAt: Date = Date()
    ) {
        guard !code.isEmpty else { return }
        recentlyCopiedMessageIDs.remove(messageID)
        let item = NotchOTPItem(
            messageID: messageID,
            code: code,
            sender: sender,
            subject: subject,
            receivedAt: receivedAt
        )
        present(item: item)
    }

    func showPreview(
        code: String = "842916",
        sender: String = "GitHub",
        subject: String = "您的登录验证码已送达，点击复制"
    ) {
        let item = NotchOTPItem(
            messageID: nil,
            code: code,
            sender: sender,
            subject: subject,
            receivedAt: Date()
        )
        present(item: item)
    }

    func dismiss(messageID: Int64) {
        recentlyCopiedMessageIDs.remove(messageID)
        removeItem(where: { $0.messageID == messageID })
    }

    /// Dismisses the HUD if the email was marked read externally (e.g. main window or popover),
    /// while preserving the brief "已复制 ✓" confirmation when read was triggered by the notch itself.
    func dismissIfNotRecentlyCopied(messageID: Int64) {
        guard !recentlyCopiedMessageIDs.contains(messageID) else { return }
        dismiss(messageID: messageID)
    }

    func dismiss() {
        expandTask?.cancel()
        expandTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        copyFollowUpTask?.cancel()
        copyFollowUpTask = nil
        state.isHovering = false

        guard let panel, panel.isVisible else {
            tearDownPanelContent()
            state.items.removeAll()
            state.currentIndex = 0
            state.copiedItemID = nil
            state.copyFailedItemID = nil
            return
        }

        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            state.isExpanded = false
        }

        tearDownTask?.cancel()
        tearDownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled, let self, !self.state.isExpanded else { return }
            self.tearDownPanelContent()
            self.state.items.removeAll()
            self.state.currentIndex = 0
            self.state.copiedItemID = nil
            self.state.copyFailedItemID = nil
            self.state.isHovering = false
            self.recentlyCopiedMessageIDs.removeAll()
        }
    }

    func dismissImmediately() {
        expandTask?.cancel()
        expandTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        tearDownTask?.cancel()
        tearDownTask = nil
        copyFollowUpTask?.cancel()
        copyFollowUpTask = nil
        state.isExpanded = false
        state.isHovering = false
        state.items.removeAll()
        state.currentIndex = 0
        state.copiedItemID = nil
        state.copyFailedItemID = nil
        recentlyCopiedMessageIDs.removeAll()
        tearDownPanelContent()
        stopObservingScreenChanges()
    }

    // MARK: - Private Presentation & Interaction

    private func present(item: NotchOTPItem) {
        guard let targetScreen = resolveTargetScreen() else { return }
        let metrics = NotchDisplayMetrics.resolve(for: targetScreen)

        expandTask?.cancel()
        expandTask = nil
        tearDownTask?.cancel()
        tearDownTask = nil
        copyFollowUpTask?.cancel()
        copyFollowUpTask = nil

        state.metrics = metrics
        state.copiedItemID = nil
        state.copyFailedItemID = nil

        if let msgID = item.messageID {
            state.items.removeAll { $0.messageID == msgID }
        } else {
            state.items.removeAll { $0.messageID == nil }
        }
        state.items.insert(item, at: 0)
        if state.items.count > Self.maxStackedItems {
            state.items = Array(state.items.prefix(Self.maxStackedItems))
        }
        state.currentIndex = 0

        let wasVisible = (panel?.isVisible == true && state.isExpanded)
        if !wasVisible {
            state.isHovering = false
            state.isExpanded = false
        }

        let activePanel = ensurePanel(metrics: metrics)
        let targetFrame = metrics.panelFrame
        activePanel.setFrame(targetFrame, display: true)
        activePanel.contentView?.frame = NSRect(origin: .zero, size: targetFrame.size)
        activePanel.layoutIfNeeded()
        activePanel.orderFrontRegardless()
        startObservingScreenChanges()

        if wasVisible {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                state.isExpanded = true
            }
        } else {
            // Trigger expansion after AppKit commits the newly ordered panel so the spring always runs reliably.
            expandTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled, let self, !self.state.items.isEmpty else { return }
                withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                    self.state.isExpanded = true
                }
            }
        }

        scheduleAutoDismiss(after: Self.defaultAutoDismissSeconds)
    }

    private func ensurePanel(metrics: NotchDisplayMetrics) -> NotchOTPPanel {
        let activePanel: NotchOTPPanel
        if let existing = panel {
            activePanel = existing
        } else {
            let created = NotchOTPPanel(
                contentRect: metrics.panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isFloatingPanel = true
            created.becomesKeyOnlyIfNeeded = true
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.backgroundColor = .clear
            created.isOpaque = false
            created.hasShadow = false
            created.ignoresMouseEvents = false
            created.acceptsMouseMovedEvents = true
            created.animationBehavior = .none
            created.appearance = NSAppearance(named: .darkAqua)
            created.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 3)
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel = created
            activePanel = created
        }

        if activePanel.contentViewController == nil {
            let rootView = NotchOTPView(
                state: state,
                onCopy: { [weak self] item in
                    self?.handleCopy(item)
                },
                onOpen: { [weak self] item in
                    self?.handleOpen(item)
                },
                onDismiss: { [weak self] in
                    self?.dismiss()
                },
                onHoverChanged: { [weak self] hovering in
                    self?.handleHoverChanged(hovering)
                },
                onStepIndex: { [weak self] delta in
                    self?.stepItemIndex(by: delta)
                }
            )
            let hosting = NSHostingController(rootView: rootView)
            hosting.sizingOptions = []
            hosting.view.wantsLayer = true
            hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
            activePanel.contentViewController = hosting
        }

        return activePanel
    }

    private func tearDownPanelContent() {
        if let panel {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            // Release the SwiftUI hosting tree when hidden so idle GPU/CPU cost stays at zero.
            panel.contentViewController = nil
        }
    }

    private func handleCopy(_ item: NotchOTPItem) {
        let copied: Bool
        if let messageID = item.messageID {
            recentlyCopiedMessageIDs.insert(messageID)
            if let onCopyCode {
                copied = onCopyCode(item.code, messageID)
            } else {
                copied = copyDirectlyToPasteboard(item.code)
            }
        } else {
            copied = copyDirectlyToPasteboard(item.code)
        }

        guard copied else {
            if let messageID = item.messageID {
                recentlyCopiedMessageIDs.remove(messageID)
            }
            withAnimation(.easeInOut(duration: 0.16)) {
                state.copyFailedItemID = item.id
            }
            scheduleAutoDismiss(after: Self.hoverExitDismissSeconds)
            return
        }

        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
            state.copyFailedItemID = nil
            state.copiedItemID = item.id
        }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        copyFollowUpTask?.cancel()
        let copiedID = item.id
        let copiedMessageID = item.messageID
        copyFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1050))
            guard !Task.isCancelled, let self else { return }
            if let copiedMessageID {
                self.recentlyCopiedMessageIDs.remove(copiedMessageID)
            }
            if self.state.items.count <= 1 {
                self.dismiss()
            } else {
                self.removeItem(where: { $0.id == copiedID })
                if !self.state.items.isEmpty {
                    self.scheduleAutoDismiss(after: Self.defaultAutoDismissSeconds)
                }
            }
        }
    }

    private func copyDirectlyToPasteboard(_ code: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(code, forType: .string)
    }

    private func handleOpen(_ item: NotchOTPItem) {
        guard let messageID = item.messageID else { return }
        dismiss()
        onOpenMessage?(messageID)
    }

    private func handleHoverChanged(_ hovering: Bool) {
        state.isHovering = hovering
        if hovering {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        } else if state.isExpanded && state.copiedItemID == nil {
            scheduleAutoDismiss(after: Self.hoverExitDismissSeconds)
        }
    }

    private func stepItemIndex(by delta: Int) {
        guard state.items.count > 1 else { return }
        let count = state.items.count
        let next = (state.currentIndex + delta + count) % count
        withAnimation(.easeInOut(duration: 0.18)) {
            state.currentIndex = next
            state.copiedItemID = nil
            state.copyFailedItemID = nil
        }
        scheduleAutoDismiss(after: Self.defaultAutoDismissSeconds)
    }

    private func removeItem(where predicate: (NotchOTPItem) -> Bool) {
        let beforeCount = state.items.count
        guard beforeCount > 0 else { return }
        state.items.removeAll(where: predicate)
        guard state.items.count != beforeCount else { return }

        if state.items.isEmpty {
            dismiss()
            return
        }
        state.currentIndex = max(0, min(state.currentIndex, state.items.count - 1))
        if let copied = state.copiedItemID, !state.items.contains(where: { $0.id == copied }) {
            state.copiedItemID = nil
        }
    }

    private func scheduleAutoDismiss(after seconds: Double) {
        autoDismissTask?.cancel()
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, !self.state.isHovering else { return }
            self.dismiss()
        }
    }

    private func resolveTargetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screenWithMouse = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screenWithMouse
        }
        if let notchedBuiltIn = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) {
            return notchedBuiltIn
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func startObservingScreenChanges() {
        guard !isObservingScreenChanges else { return }
        isObservingScreenChanges = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private func stopObservingScreenChanges() {
        guard isObservingScreenChanges else { return }
        isObservingScreenChanges = false
        NotificationCenter.default.removeObserver(
            self,
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersDidChange(_ notification: Notification) {
        guard let panel, panel.isVisible, let screen = resolveTargetScreen() else { return }
        let updated = NotchDisplayMetrics.resolve(for: screen)
        state.metrics = updated
        panel.setFrame(updated.panelFrame, display: true)
    }
}

// MARK: - Notch Island Shape (Seamless Concave Top Ears)

/// Continuous black housing silhouette that merges seamlessly into MacBook's physical screen notch
/// using concave quarter-circle top ears and rounded bottom corners.
struct NotchIslandShape: Shape {
    var topEarRadius: CGFloat
    var bottomCornerRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topEarRadius, bottomCornerRadius) }
        set {
            topEarRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let topR = max(0, min(topEarRadius, min(w * 0.25, h * 0.5)))
        let bodyWidth = max(0, w - topR * 2)
        let bottomR = max(0, min(bottomCornerRadius, min(bodyWidth * 0.5, max(0, h - topR))))
        // Standard cubic Bezier kappa for exact quarter-circle fillets without `addArc` coordinate inversion quirks.
        let k: CGFloat = 0.55228475

        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: w, y: 0))

        // Top-right concave ear flaring smoothly from top bezel into right vertical wall.
        if topR > 0 {
            path.addCurve(
                to: CGPoint(x: w - topR, y: topR),
                control1: CGPoint(x: w - topR * k, y: 0),
                control2: CGPoint(x: w - topR, y: topR * (1 - k))
            )
        }

        // Right vertical edge
        path.addLine(to: CGPoint(x: w - topR, y: h - bottomR))

        // Bottom-right convex corner
        if bottomR > 0 {
            path.addCurve(
                to: CGPoint(x: w - topR - bottomR, y: h),
                control1: CGPoint(x: w - topR, y: h - bottomR * (1 - k)),
                control2: CGPoint(x: w - topR - bottomR * (1 - k), y: h)
            )
        }

        // Bottom edge
        path.addLine(to: CGPoint(x: topR + bottomR, y: h))

        // Bottom-left convex corner
        if bottomR > 0 {
            path.addCurve(
                to: CGPoint(x: topR, y: h - bottomR),
                control1: CGPoint(x: topR + bottomR * (1 - k), y: h),
                control2: CGPoint(x: topR, y: h - bottomR * (1 - k))
            )
        }

        // Left vertical edge
        path.addLine(to: CGPoint(x: topR, y: topR))

        // Top-left concave ear flaring smoothly into top bezel.
        if topR > 0 {
            path.addCurve(
                to: CGPoint(x: 0, y: 0),
                control1: CGPoint(x: topR, y: topR * (1 - k)),
                control2: CGPoint(x: topR * k, y: 0)
            )
        }

        path.closeSubpath()
        return path
    }
}

// MARK: - SwiftUI Notch HUD View

private struct NotchOTPView: View {
    @ObservedObject var state: NotchOTPState
    let onCopy: (NotchOTPItem) -> Void
    let onOpen: (NotchOTPItem) -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onStepIndex: (Int) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            if let item = state.currentItem {
                if state.metrics.hasPhysicalNotch {
                    physicalNotchHUD(for: item)
                } else {
                    floatingDynamicIslandHUD(for: item)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .preferredColorScheme(.dark)
    }

    // MARK: - MacBook Physical Notch Expanded HUD

    private func physicalNotchHUD(for item: NotchOTPItem) -> some View {
        let metrics = state.metrics
        let earR = metrics.topEarRadius
        let expandedW = metrics.expandedBodyWidth + earR * 2
        let collapsedW = metrics.notchWidth + earR * 2
        let currentW = state.isExpanded ? expandedW : collapsedW
        let currentH = state.isExpanded ? metrics.expandedBodyHeight : metrics.notchHeight
        let bottomR: CGFloat = state.isExpanded ? 22 : 11

        let islandShape = NotchIslandShape(topEarRadius: earR, bottomCornerRadius: bottomR)

        return ZStack(alignment: .top) {
            islandShape
                .fill(Color.black)
                .overlay(
                    islandShape
                        .stroke(
                            LinearGradient(
                                colors: [
                                    Color.clear,
                                    Color.white.opacity(state.isExpanded ? 0.12 : 0.0),
                                    Color.white.opacity(state.isExpanded ? 0.18 : 0.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1.0
                        )
                        .clipShape(islandShape)
                )
                .shadow(
                    color: Color.black.opacity(state.isExpanded ? 0.44 : 0.0),
                    radius: state.isExpanded ? 16 : 0,
                    y: state.isExpanded ? 8 : 0
                )

            VStack(spacing: 0) {
                // Top wings flanking the physical camera housing (never obscured by the hardware notch).
                HStack(spacing: 0) {
                    HStack(spacing: 6) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(BrandPalette.coralGradient)
                                .frame(width: 18, height: 18)
                            Image(systemName: "key.fill")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white)
                        }

                        Text("验证码")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 14)

                    // Exact hardware camera exclusion zone.
                    Color.clear
                        .frame(width: metrics.notchWidth, height: metrics.notchHeight)

                    HStack(spacing: 6) {
                        if state.items.count > 1 {
                            stackSwitcher
                        } else if item.messageID == nil {
                            Text("预览")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(BrandPalette.coralAmber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BrandPalette.coral.opacity(0.20), in: Capsule())
                        }

                        dismissButton
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 14)
                }
                .frame(height: metrics.notchHeight)

                // Lower drawer directly below the physical notch camera.
                otpContentRow(for: item)
                    .padding(.horizontal, 16)
                    .frame(height: metrics.expandedBodyHeight - metrics.notchHeight)
            }
            .padding(.horizontal, earR)
            .frame(width: expandedW, height: metrics.expandedBodyHeight, alignment: .top)
            .opacity(state.isExpanded ? 1.0 : 0.0)
            .scaleEffect(state.isExpanded ? 1.0 : 0.92, anchor: .top)
            .frame(width: currentW, height: currentH, alignment: .top)
            .clipShape(islandShape)
        }
        .frame(width: currentW, height: currentH, alignment: .top)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }

    // MARK: - Non-Notch Display Floating Dynamic Island HUD

    private func floatingDynamicIslandHUD(for item: NotchOTPItem) -> some View {
        let width = state.metrics.expandedBodyWidth
        let height = state.metrics.expandedBodyHeight

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(BrandPalette.coralGradient)
                    .frame(width: 34, height: 34)
                Image(systemName: "key.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }

            otpContentRow(for: item, compact: true)

            if state.items.count > 1 {
                stackSwitcher
            }

            dismissButton
        }
        .padding(.horizontal, 14)
        .frame(width: width, height: height)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(red: 0.05, green: 0.05, blue: 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.85)
        )
        .shadow(
            color: Color.black.opacity(state.isExpanded ? 0.44 : 0.0),
            radius: 18,
            y: 8
        )
        .padding(.top, 8)
        .scaleEffect(state.isExpanded ? 1.0 : 0.80, anchor: .top)
        .offset(y: state.isExpanded ? 0 : -16)
        .opacity(state.isExpanded ? 1.0 : 0.0)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }

    // MARK: - Shared Interactive OTP Content Row

    private func otpContentRow(for item: NotchOTPItem, compact: Bool = false) -> some View {
        let isCopied = (state.copiedItemID == item.id)
        let isFailed = (state.copyFailedItemID == item.id)

        return HStack(spacing: compact ? 10 : 12) {
            // Left: clickable sender & subtitle area (jumps directly to the email for real messages).
            Button {
                onOpen(item)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.sender)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(subtitleText(for: item))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.56))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .layoutPriority(0)
            .help(item.messageID != nil ? "点击在 MailPilot 中查看原邮件" : "刘海验证码预览")

            // Right: prominent monospaced code + one-click Copy button (strictly single-line horizontal).
            Button {
                onCopy(item)
            } label: {
                HStack(spacing: 8) {
                    Text(item.code)
                        .font(.system(size: compact ? 16.5 : 18.0, weight: .bold, design: .monospaced))
                        .tracking(1.2)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : (isFailed ? "exclamationmark.triangle.fill" : "doc.on.doc"))
                            .font(.system(size: 10.5, weight: .bold))
                        Text(isCopied ? "已复制" : (isFailed ? "重试" : "复制"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(minWidth: 68)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(
                        isCopied
                            ? AnyShapeStyle(Color(red: 0.14, green: 0.68, blue: 0.38))
                            : (isFailed ? AnyShapeStyle(Color.orange) : AnyShapeStyle(BrandPalette.coralButtonGradient)),
                        in: Capsule()
                    )
                }
                .padding(.leading, 10)
                .padding(.trailing, 5)
                .padding(.vertical, 5)
                .fixedSize(horizontal: true, vertical: false)
                .background(Color.white.opacity(0.09), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isCopied ? Color(red: 0.25, green: 0.85, blue: 0.50).opacity(0.45) : Color.white.opacity(0.12),
                            lineWidth: 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .focusable(false)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
            .help("复制验证码 \(item.code)\(item.messageID != nil ? " 并标记已读" : "")")
        }
    }

    private var stackSwitcher: some View {
        HStack(spacing: 3) {
            Button {
                onStepIndex(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("\(state.currentIndex + 1)/\(state.items.count)")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.75))
                .monospacedDigit()

            Button {
                onStepIndex(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2.5)
        .background(Color.white.opacity(0.10), in: Capsule())
    }

    private var dismissButton: some View {
        Button {
            onDismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 18, height: 18)
                .background(Color.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("收起")
    }

    private func subtitleText(for item: NotchOTPItem) -> String {
        if state.copiedItemID == item.id {
            return item.messageID != nil ? "已复制并标为已读" : "已复制到剪贴板"
        }
        if !item.subject.isEmpty {
            return item.subject
        }
        return item.messageID != nil ? "点击查看原邮件" : "验证码预览"
    }
}
