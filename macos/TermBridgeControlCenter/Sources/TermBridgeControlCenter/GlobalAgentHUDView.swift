import AppKit
import SwiftUI

enum GlobalAgentHUDTab: String, CaseIterable {
    case chat
    case tasks
    case events
    case terminal
}

/// Motion timing & amplitude policy respecting macOS Reduce Motion accessibility settings.
struct HUDMotionPolicy: Equatable {
    let reduceMotion: Bool

    static var system: HUDMotionPolicy {
        HUDMotionPolicy(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    var appearDuration: TimeInterval { reduceMotion ? 0.12 : 0.22 }
    var dismissDuration: TimeInterval { reduceMotion ? 0.10 : 0.15 }
    var expandDuration: TimeInterval { reduceMotion ? 0.12 : 0.22 }
    var collapseDuration: TimeInterval { reduceMotion ? 0.10 : 0.16 }

    var appearOffsetY: CGFloat { reduceMotion ? 0 : -10 }
    var appearScale: CGFloat { reduceMotion ? 1.0 : 0.975 }
    var dismissOffsetY: CGFloat { reduceMotion ? 0 : -6 }
    var dismissScale: CGFloat { reduceMotion ? 1.0 : 0.985 }

    var drawerOffsetY: CGFloat { reduceMotion ? 0 : 12 }
    var drawerScale: CGFloat { reduceMotion ? 1.0 : 0.98 }
}

/// Borderless floating panel supporting IME key focus, Spaces overlay, Esc/Cmd+W dismissal,
/// and click-through on transparent shadow margins.
final class FloatingOrchestratorPanel: NSPanel {
    var onEscape: (() -> Void)?
    var isPointInInteractiveSurface: ((NSPoint) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            isMovableByWindowBackground = isPointInInteractiveSurface?(event.locationInWindow) ?? true
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func performClose(_ sender: Any?) {
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Transparent root container that passes clicks outside the visible cards (and their 9pt resize handles)
/// straight through to underlying apps instead of swallowing them in the shadow margin.
final class HUDPassthroughContainerView: NSView {
    weak var hostingView: NSView?
    weak var resizeOverlay: NSView?
    var visibleCardRectsProvider: (() -> [NSRect])?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let overlayHit = resizeOverlay?.hitTest(local) {
            return overlayHit
        }
        let rects = visibleCardRectsProvider?() ?? []
        guard rects.contains(where: { $0.contains(local) }) else {
            return nil
        }
        return hostingView?.hitTest(local)
    }

    func isPointInInteractiveSurface(_ windowPoint: NSPoint) -> Bool {
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return false }
        if resizeOverlay?.hitTest(local) != nil {
            return true
        }
        let rects = visibleCardRectsProvider?() ?? []
        return rects.contains(where: { $0.contains(local) })
    }
}

/// Isolated draft observable so composer keystrokes & attachments never trigger Chat/Model re-renders.
@MainActor
final class GlobalAgentDraftState: ObservableObject {
    @Published var text = ""
    @Published var attachments: [GlobalAgentAttachment] = []
    @Published var attachmentError: String?
    @Published var focusNonce: Int = 0
}

/// Proportional metrics for scaling the floating HUD smoothly from 0.50x (half size) to 1.25x.
struct GlobalAgentHUDMetrics: Equatable {
    static let minScale: CGFloat = 0.50
    static let maxScale: CGFloat = 1.25
    static let defaultScale: CGFloat = 0.80
    static let scaleDefaultsKey = "globalAgent.hudScale"
    static let baseCardWidth: CGFloat = 548
    // Generous 3.5σ-safe transparent shadow padding around the glass cards so drop shadows
    // decay completely to 0 alpha well before all four NSPanel boundaries.
    static let horizontalShadowMargin: CGFloat = 56
    static let topShadowMargin: CGFloat = 44
    static let bottomShadowMargin: CGFloat = 64

    static let contactShadowRadiusLight: CGFloat = 2.5
    static let contactShadowOffsetYLight: CGFloat = 1
    static let ambientShadowRadiusLight: CGFloat = 14
    static let ambientShadowOffsetYLight: CGFloat = 7

    static let contactShadowRadiusDark: CGFloat = 3
    static let contactShadowOffsetYDark: CGFloat = 1.5
    static let ambientShadowRadiusDark: CGFloat = 15
    static let ambientShadowOffsetYDark: CGFloat = 8

    let scale: CGFloat

    init(scale: CGFloat) {
        self.scale = min(Self.maxScale, max(Self.minScale, scale))
    }

    static var savedScale: CGFloat {
        let raw = UserDefaults.standard.double(forKey: scaleDefaultsKey)
        guard raw > 0 else { return defaultScale }
        return min(maxScale, max(minScale, CGFloat(raw)))
    }

    static func persistScale(_ value: CGFloat) {
        let clamped = min(maxScale, max(minScale, value))
        UserDefaults.standard.set(Double(clamped), forKey: scaleDefaultsKey)
    }

    var cardWidth: CGFloat { round(Self.baseCardWidth * scale) }
    var panelWidth: CGFloat { cardWidth + Self.horizontalShadowMargin * 2 }

    var inputCornerRadius: CGFloat { round(max(15, 26 * scale)) }
    var drawerCornerRadius: CGFloat { round(max(14, 22 * scale)) }

    var inputFontSize: CGFloat { max(12.5, (18.5 * scale).rounded()) }
    var toolbarFontSize: CGFloat { max(10.5, round(13.5 * scale * 2) / 2) }
    var toolbarIconSize: CGFloat { max(11.5, round(16 * scale * 2) / 2) }
    var fleetIconSize: CGFloat { max(10.5, round(13.5 * scale * 2) / 2) }

    var sendButtonSize: CGFloat { round(max(24, 36 * scale)) }
    var sendIconSize: CGFloat { max(10.5, round(14.5 * scale * 2) / 2) }
    var stopIconSize: CGFloat { max(8.5, round(11.5 * scale * 2) / 2) }
    var plusButtonSize: CGFloat { round(max(20, 28 * scale)) }

    var inputHorizontalPadding: CGFloat { round(max(11, 20 * scale)) }
    var inputTopPadding: CGFloat { round(max(9, 15 * scale)) }
    var toolbarHorizontalPadding: CGFloat { round(max(10, 16 * scale)) }
    var toolbarBottomPadding: CGFloat { round(max(8, 12 * scale)) }
    var inputStackSpacing: CGFloat { round(max(5, 10 * scale)) }
    var toolbarSpacing: CGFloat { round(max(5, 11 * scale)) }
    var drawerGap: CGFloat { round(max(6, 10 * scale)) }

    var composerLineHeight: CGFloat { round(inputFontSize * 1.38) }
    var composerMinHeight: CGFloat { max(24, composerLineHeight + 6) }
    var compactCardHeight: CGFloat {
        inputTopPadding + composerMinHeight + inputStackSpacing + sendButtonSize + toolbarBottomPadding
    }
    var compactPanelHeight: CGFloat {
        Self.topShadowMargin + compactCardHeight + Self.bottomShadowMargin + 10
    }

    var drawerHeaderFontSize: CGFloat { max(11.5, round(13 * scale * 2) / 2) }
    var drawerBodyFontSize: CGFloat { max(11.5, round(13.5 * scale * 2) / 2) }
    var drawerCaptionFontSize: CGFloat { max(10, round(11.5 * scale * 2) / 2) }
    var drawerHeaderHeight: CGFloat { round(max(32, 40 * scale)) }
    var drawerContentHeight: CGFloat { round(max(220, 306 * max(0.74, scale))) }
    var attachmentThumbSize: CGFloat { round(max(34, 46 * scale)) }
    var attachmentStripExtraHeight: CGFloat { attachmentThumbSize + 14 }
    var eventBannerHeight: CGFloat { round(max(28, 31 * scale)) }
    func queueStripExtraHeight(itemCount: Int) -> CGFloat {
        guard itemCount > 0 else { return 0 }
        return itemCount == 1 ? round(max(30, 34 * scale)) : round(max(54, 62 * scale))
    }
    var expandedPanelHeight: CGFloat {
        Self.topShadowMargin + drawerHeaderHeight + drawerContentHeight + drawerGap + compactCardHeight + Self.bottomShadowMargin + 12
    }

    var isCompactWidth: Bool { scale < 0.66 }
}

/// Isolated chat layout & scroll-to-bottom signal so switching tabs (`uiState.tab`)
/// never triggers a re-evaluation of all messages inside `HUDChatPane`.
@MainActor
final class HUDChatScrollSignal: ObservableObject {
    @Published var scale: CGFloat
    @Published var scrollToBottomNonce: Int = 0

    init(scale: CGFloat) {
        self.scale = scale
    }
}

/// Isolated navigation, drawer, and scale state.
@MainActor
final class GlobalAgentHUDUIState: ObservableObject {
    @Published var tab: GlobalAgentHUDTab = .chat
    @Published var isDrawerExpanded = true
    /// Keeps the drawer mounted in the VStack (and `HUDDrawerPageContainer` visible) during
    /// collapse fade-out so chat content fades smoothly with the glass card before shrinking the NSPanel.
    @Published var drawerSlotMounted = false
    /// Drives pure GPU compositor animation (opacity / subtle scale / Y offset) on `HUDDrawerCard`.
    @Published var drawerVisualExpanded = false
    @Published var hasMountedTerminal = false
    @Published var scale: CGFloat {
        didSet {
            if chatSignal.scale != scale {
                chatSignal.scale = scale
            }
        }
    }
    let chatSignal: HUDChatScrollSignal

    init(scale: CGFloat = GlobalAgentHUDMetrics.savedScale) {
        let clamped = min(GlobalAgentHUDMetrics.maxScale, max(GlobalAgentHUDMetrics.minScale, scale))
        self.scale = clamped
        self.chatSignal = HUDChatScrollSignal(scale: clamped)
    }

    var metrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: scale) }

    func requestScrollToBottom() {
        chatSignal.scrollToBottomNonce &+= 1
    }

    func shouldExpand(hasMessages: Bool, hasError: Bool, hasGate: Bool) -> Bool {
        if tab == .tasks || tab == .events || tab == .terminal { return true }
        return isDrawerExpanded && (hasMessages || hasError || hasGate)
    }
}

@MainActor
final class GlobalAgentPanelController: NSObject, NSWindowDelegate {
    private let model: ControlCenterModel
    private let runtime: GlobalAgentRuntime
    private var panel: FloatingOrchestratorPanel?
    private var contentContainer: HUDPassthroughContainerView?
    private var hostingView: NSHostingView<GlobalAgentHUDRootView>?
    private var resizeOverlay: HUDResizeBorderView?
    private var isCurrentlyExpanded = false
    private var isDismissing = false
    private var visibilityGeneration: UInt64 = 0
    private var drawerTransitionGeneration: UInt64 = 0
    private var accessoryShrinkGeneration: UInt64 = 0
    private var hasDraftAttachments = false
    private var queuedItemCount = 0
    private var hasLiveEventBanner = false
    private var composerExtraHeight: CGFloat = 0
    private let uiState = GlobalAgentHUDUIState()
    private let draftState: GlobalAgentDraftState
    private let drawerPageContainer = HUDDrawerPageContainer()
    var motionPolicyOverride: HUDMotionPolicy?

    init(
        model: ControlCenterModel,
        runtime: GlobalAgentRuntime,
        draftState: GlobalAgentDraftState? = nil
    ) {
        self.model = model
        self.runtime = runtime
        self.draftState = draftState ?? GlobalAgentDraftState()
        super.init()
    }

    var motionPolicy: HUDMotionPolicy {
        motionPolicyOverride ?? .system
    }

    var isVisible: Bool { panel?.isVisible == true && !isDismissing }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show(tab: GlobalAgentHUDTab? = nil, expand: Bool = false, animated: Bool = true) {
        let panel = ensurePanel()
        let wasVisiblyOpen = (panel.isVisible && !isDismissing)
        let wasMidDismiss = isDismissing
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        isDismissing = false
        panel.ignoresMouseEvents = false

        if let tab {
            if tab == .terminal {
                uiState.hasMountedTerminal = true
                runtime.ensureInteractiveTerminalStarted()
            }
            uiState.tab = tab
        }
        if expand {
            uiState.isDrawerExpanded = true
        }
        let wantExpanded = uiState.shouldExpand(
            hasMessages: !runtime.messages.isEmpty,
            hasError: runtime.lastError != nil,
            hasGate: runtime.interactiveGatePrompt != nil
        )
        if wasVisiblyOpen {
            handleExpandChange(wantExpanded, animated: animated)
        } else {
            syncDrawerImmediately(expanded: wantExpanded, scale: uiState.scale)
        }
        positionInitiallyIfNeeded(panel)

        let motion = motionPolicy
        let contentLayer = contentContainer?.layer
        if !animated || wasVisiblyOpen {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer?.removeAnimation(forKey: "hudPresenceTransform")
            contentLayer?.transform = CATransform3DIdentity
            CATransaction.commit()
            panel.alphaValue = 1.0
            panel.makeKeyAndOrderFront(nil)
        } else {
            let bounds = contentContainer?.bounds ?? panel.contentRect(forFrameRect: panel.frame)
            let startTransform: CATransform3D
            if wasMidDismiss, let presentation = contentLayer?.presentation() {
                startTransform = presentation.transform
            } else {
                startTransform = Self.centeredTransform(
                    for: bounds,
                    scale: motion.appearScale,
                    translateY: motion.appearOffsetY
                )
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer?.removeAnimation(forKey: "hudPresenceTransform")
            if !wasMidDismiss {
                panel.alphaValue = 0
            }
            contentLayer?.transform = startTransform
            CATransaction.commit()

            panel.makeKeyAndOrderFront(nil)

            let timing = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            if let contentLayer, !motion.reduceMotion {
                let anim = CABasicAnimation(keyPath: "transform")
                anim.fromValue = NSValue(caTransform3D: startTransform)
                anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                anim.duration = motion.appearDuration
                anim.timingFunction = timing
                contentLayer.transform = CATransform3DIdentity
                contentLayer.add(anim, forKey: "hudPresenceTransform")
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                contentLayer?.transform = CATransform3DIdentity
                CATransaction.commit()
            }

            NSAnimationContext.runAnimationGroup({ context in
                context.duration = motion.appearDuration
                context.timingFunction = timing
                context.allowsImplicitAnimation = true
                panel.animator().alphaValue = 1.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.visibilityGeneration == generation else { return }
                    panel.alphaValue = 1.0
                }
            })
        }

        NSApp.activate(ignoringOtherApps: true)
        runtime.markRepliesRead()
        if uiState.tab == .chat && wantExpanded {
            uiState.requestScrollToBottom()
        }
        draftState.focusNonce &+= 1
        DispatchQueue.main.async { [weak self] in
            self?.runtime.refreshEnvironmentIfNeeded()
            self?.model.refresh()
        }
    }

    func hide(animated: Bool = true) {
        guard let panel, panel.isVisible || isDismissing else { return }
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        isDismissing = true
        panel.ignoresMouseEvents = true

        let contentLayer = contentContainer?.layer
        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer?.removeAnimation(forKey: "hudPresenceTransform")
            contentLayer?.transform = CATransform3DIdentity
            CATransaction.commit()
            panel.orderOut(nil)
            panel.alphaValue = 1.0
            panel.ignoresMouseEvents = false
            isDismissing = false
            return
        }

        let motion = motionPolicy
        let bounds = contentContainer?.bounds ?? panel.contentRect(forFrameRect: panel.frame)
        let currentTransform = contentLayer?.presentation()?.transform ?? contentLayer?.transform ?? CATransform3DIdentity
        let endTransform = Self.centeredTransform(
            for: bounds,
            scale: motion.dismissScale,
            translateY: motion.dismissOffsetY
        )
        let timing = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

        if let contentLayer, !motion.reduceMotion {
            contentLayer.removeAnimation(forKey: "hudPresenceTransform")
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: currentTransform)
            anim.toValue = NSValue(caTransform3D: endTransform)
            anim.duration = motion.dismissDuration
            anim.timingFunction = timing
            contentLayer.transform = endTransform
            contentLayer.add(anim, forKey: "hudPresenceTransform")
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = motion.dismissDuration
            context.timingFunction = timing
            context.allowsImplicitAnimation = true
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.visibilityGeneration == generation else { return }
                panel.orderOut(nil)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.contentContainer?.layer?.removeAnimation(forKey: "hudPresenceTransform")
                self.contentContainer?.layer?.transform = CATransform3DIdentity
                CATransaction.commit()
                panel.alphaValue = 1.0
                panel.ignoresMouseEvents = false
                self.isDismissing = false
            }
        })
    }

    /// Anchor-safe 3D transform around lower-center so layer-backed AppKit views scale cleanly
    /// without mutating `layer.anchorPoint` during window frame updates.
    static func centeredTransform(for bounds: CGRect, scale: CGFloat, translateY: CGFloat) -> CATransform3D {
        guard abs(scale - 1.0) > 0.0001 || abs(translateY) > 0.0001 else {
            return CATransform3DIdentity
        }
        let cx = bounds.midX
        let cy = bounds.minY + bounds.height * 0.25
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy + translateY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    // Internal test hooks for native latency benchmarking and presentation verification.
    func debugFlushLayout() {
        guard let panel, let hostingView else { return }
        RunLoop.current.run(until: Date().addingTimeInterval(0.001))
        hostingView.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
    }
    func debugLayoutOnly() { hostingView?.layoutSubtreeIfNeeded() }
    func debugDisplayOnly() { panel?.displayIfNeeded() }
    func debugSetTab(_ tab: GlobalAgentHUDTab) { uiState.tab = tab }
    func debugSetExpanded(_ expanded: Bool) { uiState.isDrawerExpanded = expanded }
    func debugSetDraft(_ text: String) { draftState.text = text }
    func debugSetScale(_ scale: CGFloat) {
        let clamped = min(GlobalAgentHUDMetrics.maxScale, max(GlobalAgentHUDMetrics.minScale, scale))
        uiState.scale = clamped
        resizePanel(expanded: isCurrentlyExpanded, scale: clamped)
    }
    var debugPanel: NSPanel? { panel }
    var debugContentView: NSView? { panel?.contentView }
    var debugVisibleCardRects: [NSRect] { visibleCardRectsInPanel() }
    var debugIsDrawerMounted: Bool { uiState.drawerSlotMounted }
    var debugIsDrawerVisuallyExpanded: Bool { uiState.drawerVisualExpanded }
    func debugPopupButtonCount() -> Int {
        guard let root = panel?.contentView else { return 0 }
        func count(_ v: NSView) -> Int {
            (v is NSPopUpButton ? 1 : 0) + v.subviews.reduce(0) { $0 + count($1) }
        }
        return count(root)
    }

    private func ensurePanel() -> FloatingOrchestratorPanel {
        if let panel { return panel }
        let m = uiState.metrics
        let frame = NSRect(x: 0, y: 0, width: m.panelWidth, height: m.compactPanelHeight)
        let panel = FloatingOrchestratorPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.hide() }

        let container = HUDPassthroughContainerView(frame: NSRect(origin: .zero, size: frame.size))
        container.autoresizingMask = [.width, .height]
        container.visibleCardRectsProvider = { [weak self] in
            self?.visibleCardRectsInPanel() ?? []
        }

        let root = GlobalAgentHUDRootView(
            model: model,
            runtime: runtime,
            uiState: uiState,
            draftState: draftState,
            drawerPageContainer: drawerPageContainer,
            usesExternalDrawerTransition: true,
            motionPolicyProvider: { [weak self] in self?.motionPolicy ?? .system },
            onRequestExpandChange: { [weak self] expanded in
                guard let self else { return }
                self.handleExpandChange(expanded, animated: true)
            },
            onAttachmentPresenceChange: { [weak self] hasAttachments in
                guard let self, hasAttachments != self.hasDraftAttachments else { return }
                self.hasDraftAttachments = hasAttachments
                self.handleAccessoryHeightChange(growing: hasAttachments)
            },
            onQueueCountChange: { [weak self] count in
                guard let self else { return }
                let clamped = min(2, max(0, count))
                guard clamped != self.queuedItemCount else { return }
                let growing = clamped > self.queuedItemCount
                self.queuedItemCount = clamped
                self.handleAccessoryHeightChange(growing: growing)
            },
            onLiveEventBannerChange: { [weak self] visible in
                guard let self, visible != self.hasLiveEventBanner else { return }
                self.hasLiveEventBanner = visible
                self.handleAccessoryHeightChange(growing: visible)
            },
            onComposerExtraHeightChange: { [weak self] extra in
                guard let self, abs(extra - self.composerExtraHeight) > 0.5 else { return }
                let growing = extra > self.composerExtraHeight
                self.composerExtraHeight = extra
                self.handleAccessoryHeightChange(growing: growing)
            },
            onResetScale: { [weak self] in
                guard let self else { return }
                let target = GlobalAgentHUDMetrics.defaultScale
                self.uiState.scale = target
                GlobalAgentHUDMetrics.persistScale(target)
                self.drawerTransitionGeneration &+= 1
                self.accessoryShrinkGeneration &+= 1
                self.resizePanel(expanded: self.isCurrentlyExpanded, scale: target)
            },
            onDismiss: { [weak self] in
                self?.hide()
            }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.wantsLayer = true
        hosting.layer?.masksToBounds = false
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)

        let overlay = HUDResizeBorderView(frame: container.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.cardBoundsProvider = { [weak self] in
            self?.visibleContentRectInPanel() ?? .zero
        }
        overlay.currentScaleProvider = { [weak self] in
            self?.uiState.scale ?? GlobalAgentHUDMetrics.defaultScale
        }
        overlay.onInteractiveResize = { [weak self] newScale, anchorRight, anchorTop in
            self?.applyInteractiveScale(newScale, anchorRight: anchorRight, anchorTop: anchorTop)
        }
        overlay.onResizeEnded = { [weak self] in
            guard let self else { return }
            GlobalAgentHUDMetrics.persistScale(self.uiState.scale)
        }
        container.addSubview(overlay)

        container.hostingView = hosting
        container.resizeOverlay = overlay
        panel.isPointInInteractiveSurface = { [weak container] windowPoint in
            container?.isPointInInteractiveSurface(windowPoint) ?? true
        }

        panel.contentView = container
        self.panel = panel
        self.contentContainer = container
        self.hostingView = hosting
        self.resizeOverlay = overlay
        return panel
    }

    private func inputAccessoryExtraHeight(for m: GlobalAgentHUDMetrics, drawerExpanded: Bool) -> CGFloat {
        (hasDraftAttachments ? m.attachmentStripExtraHeight : 0)
            + m.queueStripExtraHeight(itemCount: queuedItemCount)
            + composerExtraHeight
            + (!drawerExpanded && hasLiveEventBanner ? m.eventBannerHeight : 0)
    }

    private func drawerAccessoryExtraHeight(for m: GlobalAgentHUDMetrics, drawerExpanded: Bool) -> CGFloat {
        (drawerExpanded && hasLiveEventBanner) ? m.eventBannerHeight : 0
    }

    private func extraAccessoryHeight(for m: GlobalAgentHUDMetrics, drawerExpanded: Bool? = nil) -> CGFloat {
        let expanded = drawerExpanded ?? isCurrentlyExpanded
        return inputAccessoryExtraHeight(for: m, drawerExpanded: expanded)
            + drawerAccessoryExtraHeight(for: m, drawerExpanded: expanded)
    }

    /// Exact visible card bounds (excluding transparent shadow margins and inter-card gap)
    /// in panel contentView coordinates (`y = 0` at bottom).
    private func visibleCardRectsInPanel() -> [NSRect] {
        guard let panel else { return [] }
        let m = uiState.metrics
        let x = GlobalAgentHUDMetrics.horizontalShadowMargin
        let y = GlobalAgentHUDMetrics.bottomShadowMargin
        let width = m.cardWidth
        let inputHeight = m.compactCardHeight + inputAccessoryExtraHeight(for: m, drawerExpanded: isCurrentlyExpanded)
        let clampedInputHeight = max(0, min(inputHeight, panel.frame.height - y))
        let inputRect = NSRect(x: x, y: y, width: width, height: clampedInputHeight)

        guard isCurrentlyExpanded else {
            return [inputRect]
        }
        let drawerY = inputRect.maxY + m.drawerGap
        let drawerHeight = m.drawerHeaderHeight
            + m.drawerContentHeight
            + drawerAccessoryExtraHeight(for: m, drawerExpanded: true)
        let availableDrawerHeight = max(0, panel.frame.height - drawerY)
        let drawerRect = NSRect(x: x, y: drawerY, width: width, height: min(drawerHeight, availableDrawerHeight))
        return [inputRect, drawerRect]
    }

    private func visibleContentRectInPanel() -> NSRect {
        let rects = visibleCardRectsInPanel()
        guard let first = rects.first else { return .zero }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    private func positionInitiallyIfNeeded(_ panel: NSPanel) {
        guard panel.frame.origin == .zero else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - panel.frame.width / 2
        // Anchor visible card bottom at the same comfortable vertical height despite larger transparent shadow margin.
        let desiredCardBottom = max(visible.minY + 100, visible.minY + visible.height * 0.16 + 20)
        let y = max(visible.minY + 4, desiredCardBottom - GlobalAgentHUDMetrics.bottomShadowMargin)
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    private func applyInteractiveScale(_ newScale: CGFloat, anchorRight: Bool, anchorTop: Bool) {
        guard let panel else { return }
        let clamped = min(GlobalAgentHUDMetrics.maxScale, max(GlobalAgentHUDMetrics.minScale, newScale))
        guard abs(clamped - uiState.scale) > 0.002 else { return }
        drawerTransitionGeneration &+= 1
        accessoryShrinkGeneration &+= 1

        let oldFrame = panel.frame
        let m = GlobalAgentHUDMetrics(scale: clamped)
        let extra = extraAccessoryHeight(for: m, drawerExpanded: isCurrentlyExpanded)
        let targetWidth = m.panelWidth
        let targetHeight = (isCurrentlyExpanded ? m.expandedPanelHeight : m.compactPanelHeight) + extra

        var nextFrame = oldFrame
        nextFrame.size.width = targetWidth
        nextFrame.size.height = targetHeight
        if anchorRight {
            nextFrame.origin.x = oldFrame.maxX - targetWidth
        }
        if anchorTop {
            nextFrame.origin.y = oldFrame.maxY - targetHeight
        }

        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let hOverhang = GlobalAgentHUDMetrics.horizontalShadowMargin - 12
            let bOverhang = GlobalAgentHUDMetrics.bottomShadowMargin - 8
            let tOverhang = GlobalAgentHUDMetrics.topShadowMargin - 8
            nextFrame.origin.x = min(max(visible.minX - hOverhang, nextFrame.origin.x), visible.maxX - targetWidth + hOverhang)
            nextFrame.origin.y = min(max(visible.minY - bOverhang, nextFrame.origin.y), visible.maxY - targetHeight + tOverhang)
        }

        uiState.scale = clamped
        panel.setFrame(nextFrame, display: false, animate: false)
    }

    private func syncDrawerImmediately(expanded: Bool, scale: CGFloat) {
        drawerTransitionGeneration &+= 1
        accessoryShrinkGeneration &+= 1
        uiState.drawerSlotMounted = expanded
        uiState.drawerVisualExpanded = expanded
        resizePanel(expanded: expanded, scale: scale)
    }

    /// Synchronized two-phase expand/collapse:
    /// - Expanding grows the transparent NSPanel first (bottom-anchored, zero shadow clipping) and
    ///   smoothly glides/fades `HUDDrawerCard` in on the GPU compositor.
    /// - Collapsing fades/slides `HUDDrawerCard` out while keeping the NSPanel tall (so shadows never
    ///   clip mid-fade and inner `HUDDrawerPageContainer` fades with the card), then collapses the
    ///   invisible panel top once settled. Fully interruptible via `drawerTransitionGeneration`.
    private func handleExpandChange(_ expanded: Bool, animated: Bool) {
        drawerTransitionGeneration &+= 1
        accessoryShrinkGeneration &+= 1
        let generation = drawerTransitionGeneration
        let motion = motionPolicy

        if !animated {
            syncDrawerImmediately(expanded: expanded, scale: uiState.scale)
            return
        }

        if expanded {
            let needsFreshMount = !uiState.drawerSlotMounted
            resizePanel(expanded: true, scale: uiState.scale)
            if needsFreshMount {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    uiState.drawerVisualExpanded = false
                    uiState.drawerSlotMounted = true
                }
                hostingView?.layoutSubtreeIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.drawerTransitionGeneration == generation else { return }
                    withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: motion.expandDuration)) {
                        self.uiState.drawerVisualExpanded = true
                    }
                }
            } else {
                withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: motion.expandDuration)) {
                    uiState.drawerVisualExpanded = true
                }
            }
        } else {
            isCurrentlyExpanded = false
            withAnimation(.timingCurve(0.4, 0.0, 0.2, 1.0, duration: motion.collapseDuration)) {
                uiState.drawerVisualExpanded = false
            }
            let delay = motion.collapseDuration + 0.02
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.drawerTransitionGeneration == generation else { return }
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    self.uiState.drawerSlotMounted = false
                }
                self.resizePanel(expanded: false, scale: self.uiState.scale, force: true)
            }
        }
    }

    private func handleAccessoryHeightChange(growing: Bool) {
        let layoutExpanded = isCurrentlyExpanded || uiState.drawerSlotMounted
        if growing {
            accessoryShrinkGeneration &+= 1
            resizePanel(expanded: layoutExpanded, scale: uiState.scale, updateLogicalState: false, force: true)
        } else {
            accessoryShrinkGeneration &+= 1
            let generation = accessoryShrinkGeneration
            let delay = motionPolicy.collapseDuration + 0.02
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.accessoryShrinkGeneration == generation else { return }
                let stillExpanded = self.isCurrentlyExpanded || self.uiState.drawerSlotMounted
                self.resizePanel(expanded: stillExpanded, scale: self.uiState.scale, updateLogicalState: false, force: true)
            }
        }
    }

    /// Non-blocking resize keeping center-X and bottom-Y anchored steady.
    private func resizePanel(
        expanded: Bool,
        scale: CGFloat,
        updateLogicalState: Bool = true,
        force: Bool = false
    ) {
        guard let panel else { return }
        let m = GlobalAgentHUDMetrics(scale: scale)
        let extra = extraAccessoryHeight(for: m, drawerExpanded: expanded)
        let targetWidth = m.panelWidth
        let targetHeight = (expanded ? m.expandedPanelHeight : m.compactPanelHeight) + extra
        guard force
                || abs(panel.frame.width - targetWidth) > 1
                || abs(panel.frame.height - targetHeight) > 1
                || (updateLogicalState && isCurrentlyExpanded != expanded) else { return }
        if updateLogicalState {
            isCurrentlyExpanded = expanded
        }

        let oldFrame = panel.frame
        var nextFrame = oldFrame
        nextFrame.size.width = targetWidth
        nextFrame.size.height = targetHeight
        if oldFrame.origin != .zero {
            nextFrame.origin.x = round(oldFrame.midX - targetWidth / 2)
        }
        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let maxAllowedMaxY = visible.maxY + GlobalAgentHUDMetrics.topShadowMargin - 12
            let minAllowedMinY = visible.minY - GlobalAgentHUDMetrics.bottomShadowMargin + 12
            if nextFrame.maxY > maxAllowedMaxY {
                nextFrame.origin.y = max(minAllowedMinY, maxAllowedMaxY - nextFrame.height)
            }
        }
        panel.setFrame(nextFrame, display: false, animate: false)
    }
}

// MARK: - Native Edge & Corner Resize Overlay (Left / Right / Corners with Live Cursor)

private final class HUDResizeBorderView: NSView {
    enum Handle {
        case left, right, topLeft, topRight, bottomLeft, bottomRight
    }

    var cardBoundsProvider: (() -> NSRect)?
    var currentScaleProvider: (() -> CGFloat)?
    var onInteractiveResize: ((CGFloat, Bool, Bool) -> Void)?
    var onResizeEnded: (() -> Void)?

    private var activeHandle: Handle?
    private var dragStartScreenPoint: NSPoint = .zero
    private var dragStartScale: CGFloat = GlobalAgentHUDMetrics.defaultScale
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return detectHandle(at: local) != nil ? self : nil
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        applyCursor(for: detectHandle(at: local))
    }

    override func mouseExited(with event: NSEvent) {
        if activeHandle == nil { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let handle = detectHandle(at: local) else { return }
        activeHandle = handle
        dragStartScreenPoint = NSEvent.mouseLocation
        dragStartScale = currentScaleProvider?() ?? GlobalAgentHUDMetrics.defaultScale
        applyCursor(for: handle)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let handle = activeHandle else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - dragStartScreenPoint.x
        let dy = now.y - dragStartScreenPoint.y
        let baseWidth = GlobalAgentHUDMetrics.baseCardWidth
        let startWidth = baseWidth * dragStartScale

        let deltaWidth: CGFloat
        let anchorRight: Bool
        let anchorTop: Bool

        switch handle {
        case .left:
            deltaWidth = -dx
            anchorRight = true
            anchorTop = false
        case .right:
            deltaWidth = dx
            anchorRight = false
            anchorTop = false
        case .topLeft:
            deltaWidth = (-dx + dy * 0.7)
            anchorRight = true
            anchorTop = false
        case .topRight:
            deltaWidth = (dx + dy * 0.7)
            anchorRight = false
            anchorTop = false
        case .bottomLeft:
            deltaWidth = (-dx - dy * 0.7)
            anchorRight = true
            anchorTop = true
        case .bottomRight:
            deltaWidth = (dx - dy * 0.7)
            anchorRight = false
            anchorTop = true
        }

        let nextScale = (startWidth + deltaWidth) / baseWidth
        onInteractiveResize?(nextScale, anchorRight, anchorTop)
    }

    override func mouseUp(with event: NSEvent) {
        guard activeHandle != nil else { return }
        activeHandle = nil
        NSCursor.arrow.set()
        onResizeEnded?()
    }

    private func detectHandle(at point: NSPoint) -> Handle? {
        guard let card = cardBoundsProvider?(), card.width > 0, card.height > 0 else { return nil }
        let edgePad: CGFloat = 9
        let cornerSize: CGFloat = 18

        let expanded = card.insetBy(dx: -edgePad, dy: -edgePad)
        guard expanded.contains(point) else { return nil }

        let nearLeft = abs(point.x - card.minX) <= edgePad
        let nearRight = abs(point.x - card.maxX) <= edgePad
        let nearBottom = abs(point.y - card.minY) <= edgePad
        let nearTop = abs(point.y - card.maxY) <= edgePad

        let inLeftCorner = point.x <= card.minX + cornerSize
        let inRightCorner = point.x >= card.maxX - cornerSize
        let inBottomCorner = point.y <= card.minY + cornerSize
        let inTopCorner = point.y >= card.maxY - cornerSize

        if (nearLeft || nearTop) && inLeftCorner && inTopCorner { return .topLeft }
        if (nearRight || nearTop) && inRightCorner && inTopCorner { return .topRight }
        if (nearLeft || nearBottom) && inLeftCorner && inBottomCorner { return .bottomLeft }
        if (nearRight || nearBottom) && inRightCorner && inBottomCorner { return .bottomRight }
        if nearLeft && point.y >= card.minY && point.y <= card.maxY { return .left }
        if nearRight && point.y >= card.minY && point.y <= card.maxY { return .right }
        return nil
    }

    private func applyCursor(for handle: Handle?) {
        switch handle {
        case .left, .right:
            NSCursor.resizeLeftRight.set()
        case .topLeft, .bottomRight:
            Self.nwseCursor.set()
        case .topRight, .bottomLeft:
            Self.neswCursor.set()
        case nil:
            NSCursor.arrow.set()
        }
    }

    private static let nwseCursor: NSCursor = {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .topLeft, directions: .all)
        }
        return .resizeLeftRight
    }()

    private static let neswCursor: NSCursor = {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .topRight, directions: .all)
        }
        return .resizeLeftRight
    }()
}

// MARK: - Adaptive Theme

private struct GlobalAgentHUDTheme {
    let isDark: Bool

    var cardFill: Color {
        isDark
            ? Color(red: 0.135, green: 0.148, blue: 0.172).opacity(0.97)
            : Color(red: 0.945, green: 0.969, blue: 0.996).opacity(0.97)
    }

    var cardStroke: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }

    var cardInnerHighlight: Color {
        isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.85)
    }

    var primaryInk: Color {
        isDark ? Color(red: 0.93, green: 0.95, blue: 0.98) : Color(red: 0.12, green: 0.13, blue: 0.15)
    }

    var secondaryInk: Color {
        isDark ? Color(red: 0.65, green: 0.69, blue: 0.76) : Color(red: 0.40, green: 0.44, blue: 0.50)
    }

    var placeholderNSColor: NSColor {
        isDark
            ? NSColor(red: 0.55, green: 0.59, blue: 0.66, alpha: 1.0)
            : NSColor(red: 0.44, green: 0.47, blue: 0.53, alpha: 1.0)
    }

    var skyButtonActiveFill: Color {
        isDark ? Color(red: 0.23, green: 0.44, blue: 0.76) : Color(red: 0.67, green: 0.82, blue: 0.99)
    }

    var skyButtonIdleFill: Color {
        isDark ? Color.white.opacity(0.14) : Color(red: 0.82, green: 0.90, blue: 0.99)
    }

    var skyButtonActiveInk: Color {
        isDark ? Color.white : Color(red: 0.04, green: 0.14, blue: 0.32)
    }

    var skyButtonIdleInk: Color {
        isDark ? Color.white.opacity(0.72) : Color(red: 0.17, green: 0.31, blue: 0.52)
    }

    var stopButtonFill: Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.065)
    }

    var stopButtonStroke: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }

    var stopButtonInk: Color {
        isDark ? Color(red: 0.96, green: 0.54, blue: 0.49) : Color(red: 0.76, green: 0.23, blue: 0.21)
    }

    var eventBannerFill: Color {
        isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.028)
    }

    /// High-contrast semantic accent ink (`#5CABFF` ~7.0:1 AAA on dark charcoal, native accent on light).
    var accentInk: Color {
        isDark ? Color(red: 0.36, green: 0.67, blue: 1.0) : Color.accentColor
    }

    var accentChipFill: Color {
        isDark ? Color(red: 0.36, green: 0.67, blue: 1.0).opacity(0.16) : Color.accentColor.opacity(0.11)
    }

    var userBubbleFill: Color {
        isDark ? Color(red: 0.19, green: 0.27, blue: 0.39) : Color(red: 0.85, green: 0.92, blue: 0.99)
    }

    var subtleChipFill: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    var subtleChipStroke: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    var hairline: Color {
        isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    var cardShadow: Color {
        Color.black.opacity(isDark ? 0.34 : 0.13)
    }
}

// MARK: - Top-Level HUD View (No Bottom Mode Capsule — Pure Global Dialog)

struct GlobalAgentHUDRootView: View {
    let model: ControlCenterModel
    let runtime: GlobalAgentRuntime
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let draftState: GlobalAgentDraftState
    fileprivate let drawerPageContainer: HUDDrawerPageContainer?
    let usesExternalDrawerTransition: Bool
    var motionPolicyProvider: () -> HUDMotionPolicy = { .system }
    @Environment(\.colorScheme) private var colorScheme
    var onRequestExpandChange: (Bool) -> Void = { _ in }
    var onAttachmentPresenceChange: (Bool) -> Void = { _ in }
    var onQueueCountChange: (Int) -> Void = { _ in }
    var onLiveEventBannerChange: (Bool) -> Void = { _ in }
    var onComposerExtraHeightChange: (CGFloat) -> Void = { _ in }
    var onResetScale: () -> Void = {}
    var onDismiss: () -> Void = {}

    @MainActor
    init(
        model: ControlCenterModel,
        runtime: GlobalAgentRuntime,
        uiState: GlobalAgentHUDUIState,
        draftState: GlobalAgentDraftState? = nil,
        drawerPageContainer: HUDDrawerPageContainer? = nil,
        usesExternalDrawerTransition: Bool = false,
        motionPolicyProvider: @escaping () -> HUDMotionPolicy = { .system },
        onRequestExpandChange: @escaping (Bool) -> Void = { _ in },
        onAttachmentPresenceChange: @escaping (Bool) -> Void = { _ in },
        onQueueCountChange: @escaping (Int) -> Void = { _ in },
        onLiveEventBannerChange: @escaping (Bool) -> Void = { _ in },
        onComposerExtraHeightChange: @escaping (CGFloat) -> Void = { _ in },
        onResetScale: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void = {}
    ) {
        self.model = model
        self.runtime = runtime
        self.drawerSignal = runtime.drawerSignal
        self.uiState = uiState
        self.draftState = draftState ?? GlobalAgentDraftState()
        self.drawerPageContainer = drawerPageContainer
        self.usesExternalDrawerTransition = usesExternalDrawerTransition
        self.motionPolicyProvider = motionPolicyProvider
        self.onRequestExpandChange = onRequestExpandChange
        self.onAttachmentPresenceChange = onAttachmentPresenceChange
        self.onQueueCountChange = onQueueCountChange
        self.onLiveEventBannerChange = onLiveEventBannerChange
        self.onComposerExtraHeightChange = onComposerExtraHeightChange
        self.onResetScale = onResetScale
        self.onDismiss = onDismiss
    }

    private var theme: GlobalAgentHUDTheme {
        GlobalAgentHUDTheme(isDark: colorScheme == .dark)
    }

    private var metrics: GlobalAgentHUDMetrics {
        uiState.metrics
    }

    private var showDrawer: Bool {
        uiState.shouldExpand(
            hasMessages: drawerSignal.hasContent,
            hasError: false,
            hasGate: drawerSignal.hasGate
        )
    }

    private var effectiveDrawerMounted: Bool {
        usesExternalDrawerTransition ? uiState.drawerSlotMounted : showDrawer
    }

    private var effectiveDrawerVisualExpanded: Bool {
        usesExternalDrawerTransition ? uiState.drawerVisualExpanded : showDrawer
    }

    var body: some View {
        let motion = motionPolicyProvider()
        let drawerMounted = effectiveDrawerMounted
        let drawerExpanded = effectiveDrawerVisualExpanded

        VStack(spacing: 0) {
            Spacer(minLength: 0)

            if drawerSignal.hasContent || uiState.tab != .chat || (usesExternalDrawerTransition && drawerMounted) {
                HUDDrawerCard(
                    model: model,
                    runtime: runtime,
                    uiState: uiState,
                    drawerPageContainer: drawerPageContainer,
                    isVisible: drawerMounted,
                    theme: theme,
                    metrics: metrics,
                    onAskAgent: askAbout,
                    onAskEvent: askAboutEvent,
                    onOpenEvent: openEvent,
                    onSubmitPrompt: { submitPrompt($0) },
                    onLiveEventBannerChange: onLiveEventBannerChange,
                    onDismiss: onDismiss
                )
                .frame(height: drawerMounted ? nil : 0, alignment: .top)
                .opacity(drawerExpanded ? 1 : 0)
                .scaleEffect(drawerExpanded ? 1.0 : motion.drawerScale, anchor: .bottom)
                .offset(y: drawerExpanded ? 0 : motion.drawerOffsetY)
                .allowsHitTesting(showDrawer && drawerExpanded)
                .padding(.bottom, drawerMounted ? metrics.drawerGap : 0)
            }

            HUDInputCard(
                model: model,
                runtime: runtime,
                uiState: uiState,
                draftState: draftState,
                drawerSignal: drawerSignal,
                showInlineEventBanner: !showDrawer,
                theme: theme,
                metrics: metrics,
                onSendCurrentDraft: sendCurrentDraft,
                onSteerCurrentDraft: steerCurrentDraft,
                onEditQueuedItem: editQueuedItem,
                onSteerQueuedItem: steerQueuedItem,
                onAskEvent: askAboutEvent,
                onOpenEvent: openEvent,
                onSubmitPrompt: { submitPrompt($0) },
                onAttachmentPresenceChange: onAttachmentPresenceChange,
                onQueueCountChange: onQueueCountChange,
                onLiveEventBannerChange: onLiveEventBannerChange,
                onComposerExtraHeightChange: onComposerExtraHeightChange,
                onResetScale: onResetScale,
                onDismiss: onDismiss
            )
        }
        .padding(.horizontal, GlobalAgentHUDMetrics.horizontalShadowMargin)
        .padding(.top, GlobalAgentHUDMetrics.topShadowMargin)
        .padding(.bottom, GlobalAgentHUDMetrics.bottomShadowMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .onChange(of: showDrawer) { expanded in
            onRequestExpandChange(expanded)
        }
        .onChange(of: drawerSignal.hasGate) { hasGate in
            if hasGate {
                uiState.hasMountedTerminal = true
                uiState.tab = .terminal
            }
        }
    }

    private func sendCurrentDraft() {
        let text = draftState.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = draftState.attachments
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        let context = model.makeGlobalAgentTurnContext()
        let accepted = runtime.submitOrEnqueue(text, attachments: pendingAttachments, context: context)
        guard accepted else { return }
        draftState.text = ""
        draftState.attachments = []
        draftState.attachmentError = nil
        uiState.tab = .chat
        uiState.isDrawerExpanded = true
    }

    private func steerCurrentDraft() {
        let text = draftState.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = draftState.attachments
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        let context = model.makeGlobalAgentTurnContext()
        let accepted = runtime.steerNow(text, attachments: pendingAttachments, context: context)
        guard accepted else { return }
        draftState.text = ""
        draftState.attachments = []
        draftState.attachmentError = nil
        uiState.tab = .chat
        uiState.isDrawerExpanded = true
    }

    private func editQueuedItem(_ id: UUID) {
        guard let item = runtime.removeQueuedItem(id: id) else { return }
        let existing = draftState.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if existing.isEmpty {
            draftState.text = item.text
        } else if !item.text.isEmpty {
            draftState.text = item.text + "\n" + existing
        }
        if !item.attachments.isEmpty {
            draftState.attachments.insert(contentsOf: item.attachments, at: 0)
        }
        draftState.focusNonce &+= 1
    }

    private func steerQueuedItem(_ id: UUID) {
        runtime.steerQueuedItem(id: id, context: model.makeGlobalAgentTurnContext())
        uiState.tab = .chat
        uiState.isDrawerExpanded = true
    }

    private func submitPrompt(_ prompt: String, attachments: [GlobalAgentAttachment] = []) {
        let context = model.makeGlobalAgentTurnContext()
        let accepted = runtime.submitOrEnqueue(prompt, attachments: attachments, context: context)
        if accepted {
            uiState.tab = .chat
            uiState.isDrawerExpanded = true
        }
    }

    private func askAbout(_ agent: AgentRecord, hostName: String? = nil) {
        let target = agent.paneId.map { "\(agent.displayName) (\($0))" } ?? agent.displayName
        let prefix = hostName.map { "\($0) 上的 " } ?? ""
        draftState.text = "检查并跟进 \(prefix)\(target)："
        uiState.tab = .chat
        uiState.isDrawerExpanded = true
        draftState.focusNonce &+= 1
    }

    private func askAboutEvent(_ event: FleetEvent) {
        model.fleetEvents.markRead(event.id)
        let accepted = runtime.submitOrEnqueue(event.defaultAskPrompt, context: model.makeGlobalAgentTurnContext())
        if accepted {
            uiState.tab = .chat
            uiState.isDrawerExpanded = true
        } else {
            draftState.text = event.defaultAskPrompt
            uiState.tab = .chat
            uiState.isDrawerExpanded = true
            draftState.focusNonce &+= 1
        }
    }

    private func openEvent(_ event: FleetEvent) {
        model.openFleetEvent(event)
        onDismiss()
    }
}

// MARK: - Persistent Native-Hosted Drawer Card

private struct HUDDrawerCard: View {
    let model: ControlCenterModel
    let runtime: GlobalAgentRuntime
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let drawerPageContainer: HUDDrawerPageContainer?
    let isVisible: Bool
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onAskAgent: (AgentRecord, String?) -> Void
    let onAskEvent: (FleetEvent) -> Void
    let onOpenEvent: (FleetEvent) -> Void
    let onSubmitPrompt: (String) -> Void
    let onLiveEventBannerChange: (Bool) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HUDDrawerHeader(model: model, runtime: runtime, uiState: uiState, theme: theme, metrics: metrics)
            Rectangle().fill(theme.hairline).frame(height: 0.75)

            HUDLiveEventBanner(
                fleetEvents: model.fleetEvents,
                uiState: uiState,
                theme: theme,
                metrics: metrics,
                showBottomDivider: true,
                suppressForEventsTab: true,
                onAskEvent: onAskEvent,
                onOpenEvent: onOpenEvent,
                onVisibilityChange: onLiveEventBannerChange
            )

            HUDDrawerPageHost(
                selection: uiState.tab,
                scale: metrics.scale,
                isVisible: isVisible,
                reusableContainer: drawerPageContainer,
                makePage: { tab in
                    switch tab {
                    case .chat:
                        return AnyView(HUDChatPane(runtime: runtime, chatSignal: uiState.chatSignal, uiState: uiState))
                    case .tasks:
                        return AnyView(HUDTasksPane(
                            model: model,
                            fleetEvents: model.fleetEvents,
                            runtime: runtime,
                            chatSignal: uiState.chatSignal,
                            onAsk: onAskAgent,
                            onOpen: { agent, profileID in
                                if let profileID {
                                    model.open(agent, onProfileID: profileID)
                                } else if model.activeProfileID != nil && model.fleetEvents.hostSnapshots.count > 1 {
                                    model.open(agent, onProfileID: nil)
                                } else {
                                    model.open(agent)
                                }
                                onDismiss()
                            },
                            onSubmitPrompt: onSubmitPrompt
                        ))
                    case .events:
                        return AnyView(HUDEventsPane(
                            fleetEvents: model.fleetEvents,
                            chatSignal: uiState.chatSignal,
                            onAskEvent: onAskEvent,
                            onOpenEvent: onOpenEvent
                        ))
                    case .terminal:
                        return AnyView(HUDTerminalPane(runtime: runtime))
                    }
                }
            )
            .frame(height: metrics.drawerContentHeight)
        }
        .frame(width: metrics.cardWidth)
        .modifier(
            MacGlassCardModifier(
                cornerRadius: metrics.drawerCornerRadius,
                isDark: theme.isDark,
                blendingMode: .behindWindow,
                tint: theme.isDark
                    ? Color(red: 0.11, green: 0.125, blue: 0.15).opacity(0.58)
                    : Color(red: 0.96, green: 0.98, blue: 1.0).opacity(0.78)
            )
        )
    }
}

private struct HUDDrawerPageHost: NSViewRepresentable {
    let selection: GlobalAgentHUDTab
    let scale: CGFloat
    let isVisible: Bool
    let reusableContainer: HUDDrawerPageContainer?
    let makePage: (GlobalAgentHUDTab) -> AnyView

    func makeNSView(context: Context) -> HUDDrawerPageContainer {
        if let reusable = reusableContainer {
            reusable.removeFromSuperview()
            return reusable
        }
        return HUDDrawerPageContainer()
    }

    func updateNSView(_ container: HUDDrawerPageContainer, context: Context) {
        container.isHidden = !isVisible
        if isVisible {
            container.show(selection, makePage: makePage)
        }
    }
}

final class HUDDrawerPageContainer: NSView {
    private var pages: [GlobalAgentHUDTab: NSHostingView<AnyView>] = [:]
    private var selected: GlobalAgentHUDTab?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if let selected, let active = pages[selected], active.frame != bounds {
            active.frame = bounds
        }
    }

    func show(_ selection: GlobalAgentHUDTab, makePage: (GlobalAgentHUDTab) -> AnyView) {
        if pages[selection] == nil {
            let host = NSHostingView(rootView: makePage(selection))
            // Sever intrinsic-size propagation back into the outer NSHostingView so
            // inner ScrollView layout updates can never form a nested NSHostingView feedback loop.
            host.sizingOptions = []
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            host.isHidden = true
            addSubview(host)
            pages[selection] = host
        }
        guard selected != selection else { return }
        if let prev = selected {
            pages[prev]?.isHidden = true
        }
        selected = selection
        if let active = pages[selection] {
            if active.frame != bounds {
                active.frame = bounds
            }
            if active.isHidden {
                active.isHidden = false
            }
        }
    }
}

private struct HUDDrawerHeader: View {
    @ObservedObject var model: ControlCenterModel
    @ObservedObject var runtime: GlobalAgentRuntime
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    private var title: String {
        switch uiState.tab {
        case .chat: return "全局对话"
        case .tasks: return "运行中的 Agent"
        case .events: return "实时事件"
        case .terminal: return "Agy 交互终端"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: metrics.drawerHeaderFontSize, weight: .semibold))
                .foregroundStyle(theme.primaryInk)
                .lineLimit(1)

            if uiState.tab == .chat, let status = runtime.activeStatusText {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text(status)
                        .font(.system(size: metrics.drawerCaptionFontSize))
                        .foregroundStyle(theme.secondaryInk)
                        .lineLimit(1)
                }
            } else if uiState.tab == .chat && runtime.hasBackgroundTaskRunning {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("后台等待中…")
                        .font(.system(size: metrics.drawerCaptionFontSize))
                        .foregroundStyle(theme.secondaryInk)
                        .lineLimit(1)
                }
            } else if uiState.tab == .tasks && !metrics.isCompactWidth {
                Text(fleetBrief)
                    .font(.system(size: metrics.drawerCaptionFontSize))
                    .foregroundStyle(theme.secondaryInk)
                    .lineLimit(1)
            } else if uiState.tab == .events && !metrics.isCompactWidth {
                HUDEventsHeaderCaption(fleetEvents: model.fleetEvents, theme: theme, metrics: metrics)
            } else if uiState.tab == .terminal && !metrics.isCompactWidth {
                Text(runtime.terminalRunning ? "PTY 运行中" : "未启动")
                    .font(.system(size: metrics.drawerCaptionFontSize))
                    .foregroundStyle(theme.secondaryInk)
            }

            Spacer(minLength: 4)

            if uiState.tab == .events {
                HUDEventsHeaderActions(fleetEvents: model.fleetEvents, theme: theme, metrics: metrics)
            }

            if uiState.tab == .chat && !runtime.messages.isEmpty {
                Button {
                    runtime.newConversation()
                } label: {
                    if metrics.isCompactWidth {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                            .frame(width: 20, height: 20)
                    } else {
                        Label("新对话", systemImage: "square.and.pencil")
                            .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(theme.secondaryInk)
                .help("清空并开始新的全局对话")
            }

            if uiState.tab == .tasks {
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(theme.secondaryInk)
                .help("刷新 Agent 列表")
            }

            Button {
                if uiState.tab == .terminal {
                    uiState.tab = .chat
                } else {
                    uiState.hasMountedTerminal = true
                    runtime.ensureInteractiveTerminalStarted()
                    uiState.tab = .terminal
                }
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                    .foregroundStyle(uiState.tab == .terminal ? Color.accentColor : theme.secondaryInk)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help(uiState.tab == .terminal ? "返回对话视图" : "查看底层交互式 Agy PTY 终端")

            Button {
                uiState.tab = .chat
                uiState.isDrawerExpanded = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: max(10, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(theme.secondaryInk)
            .help("收起面板")
        }
        .padding(.horizontal, metrics.toolbarHorizontalPadding)
        .frame(height: metrics.drawerHeaderHeight)
    }

    private var fleetBrief: String {
        if model.agents.isEmpty { return "本机无活跃会话" }
        var parts = ["\(model.agents.count) 个会话"]
        if model.workingCount > 0 { parts.append("\(model.workingCount) 运行中") }
        if model.attentionCount > 0 { parts.append("\(model.attentionCount) 阻塞") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Chat Pane

private struct HUDChatPane: View {
    private static let bottomAnchorID = "hud-chat-bottom-anchor"

    @ObservedObject var runtime: GlobalAgentRuntime
    @ObservedObject var chatSignal: HUDChatScrollSignal
    let uiState: GlobalAgentHUDUIState
    @Environment(\.colorScheme) private var colorScheme

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }
    private var metrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: chatSignal.scale) }

    var body: some View {
        ScrollViewReader { proxy in
            chatScrollView
                .onAppear {
                    scrollToBottom(proxy)
                    DispatchQueue.main.async {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: chatSignal.scrollToBottomNonce) { _ in
                    scrollToBottom(proxy)
                    DispatchQueue.main.async {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: runtime.messages.count) { _ in
                    scrollToBottom(proxy)
                }
                .onChange(of: runtime.messages.last?.text.count) { _ in
                    if runtime.isStreaming {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: runtime.messages.last?.toolSteps.count) { _ in
                    if runtime.isStreaming {
                        scrollToBottom(proxy)
                    }
                }
        }
    }

    @ViewBuilder
    private var chatScrollView: some View {
        let base = ScrollView {
            // Use eager VStack (history is capped at 40 messages with O(1) cached Markdown blocks):
            // eliminates macOS 26 LazyVStack + textSelection infinite re-layout hangs during scroll
            // and guarantees exact first-frame scroll-to-bottom positioning.
            VStack(alignment: .leading, spacing: round(max(10, 14 * metrics.scale))) {
                if let gate = runtime.interactiveGatePrompt {
                    gateBanner(gate)
                }
                if let error = runtime.lastError, runtime.messages.isEmpty {
                    errorBanner(error)
                }
                ForEach(runtime.messages) { message in
                    GlobalAgentMessageRow(
                        message: message,
                        activeStatusText: message.isStreaming ? runtime.activeStatusText : nil,
                        theme: theme,
                        metrics: metrics
                    )
                    .equatable()
                    .id(message.id)
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.bottomAnchorID)
            }
            .padding(.horizontal, metrics.toolbarHorizontalPadding)
            .padding(.top, round(max(10, 14 * metrics.scale)))
            .padding(.bottom, round(max(6, 8 * metrics.scale)))
        }
        if #available(macOS 15.0, *), runtime.messages.count >= 4 {
            base.defaultScrollAnchor(.bottom)
        } else {
            base
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard !runtime.messages.isEmpty else { return }
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
    }

    private func gateBanner(_ message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "terminal")
                .foregroundStyle(.orange)
                .font(.system(size: metrics.drawerCaptionFontSize))
            Text(message)
                .font(.system(size: metrics.drawerCaptionFontSize))
                .foregroundStyle(theme.primaryInk)
            Spacer(minLength: 4)
            Button("打开终端") {
                uiState.hasMountedTerminal = true
                uiState.tab = .terminal
            }
            .buttonStyle(.borderless)
            .font(.system(size: metrics.drawerCaptionFontSize, weight: .semibold))
            .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .font(.system(size: metrics.drawerCaptionFontSize))
                .padding(.top, 2)
            Text(message)
                .font(.system(size: metrics.drawerCaptionFontSize))
                .foregroundStyle(theme.primaryInk)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Cross-Device Live Event Banner & Events Pane

private struct HUDEventsHeaderCaption: View {
    @ObservedObject var fleetEvents: FleetEventStore
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    var body: some View {
        let hostCount = max(1, fleetEvents.hostSnapshots.count)
        let text: String = {
            if fleetEvents.actionableCount > 0 {
                return "\(fleetEvents.actionableCount) 待处理 · 监控 \(hostCount) 台设备"
            }
            if fleetEvents.events.isEmpty {
                return "监控 \(hostCount) 台设备"
            }
            return "\(fleetEvents.events.count) 条近期动态"
        }()
        Text(text)
            .font(.system(size: metrics.drawerCaptionFontSize))
            .foregroundStyle(fleetEvents.actionableCount > 0 ? Color.orange : theme.secondaryInk)
            .lineLimit(1)
    }
}

private struct HUDEventsHeaderActions: View {
    @ObservedObject var fleetEvents: FleetEventStore
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    var body: some View {
        if !fleetEvents.events.isEmpty {
            Button {
                fleetEvents.markAllRead()
                fleetEvents.clearReadAndResolved()
            } label: {
                Text("清空已读")
                    .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(theme.secondaryInk)
            .help("清除已完成和已读事件（保留待处理阻塞/超时）")
        }
    }
}

private struct HUDLiveEventBanner: View {
    @ObservedObject var fleetEvents: FleetEventStore
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let showBottomDivider: Bool
    var suppressForEventsTab: Bool = false
    var topCornerRadius: CGFloat = 0
    let onAskEvent: (FleetEvent) -> Void
    let onOpenEvent: (FleetEvent) -> Void
    let onVisibilityChange: (Bool) -> Void

    var body: some View {
        let event = (suppressForEventsTab && uiState.tab == .events) ? nil : fleetEvents.bannerEvent
        let padH = topCornerRadius > 0 ? metrics.inputHorizontalPadding + 5 : metrics.toolbarHorizontalPadding
        Group {
            if let event {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: iconName(for: event))
                            .font(.system(size: max(10, metrics.drawerCaptionFontSize)))
                            .foregroundStyle(iconColor(for: event))

                        Button {
                            uiState.tab = .events
                            uiState.isDrawerExpanded = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(event.hostName)
                                    .font(.system(size: metrics.drawerCaptionFontSize, weight: .semibold))
                                    .foregroundStyle(theme.primaryInk)
                                    .lineLimit(1)
                                Text(event.displayTarget)
                                    .font(.system(size: metrics.drawerCaptionFontSize))
                                    .foregroundStyle(theme.primaryInk.opacity(0.86))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("· \(event.statusLabel)")
                                    .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                                    .foregroundStyle(iconColor(for: event))
                                    .lineLimit(1)
                                if !metrics.isCompactWidth {
                                    Text(event.relativeTimeText())
                                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1)))
                                        .foregroundStyle(theme.secondaryInk)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        if fleetEvents.activeBannerCount > 1 {
                            Button("+\(fleetEvents.activeBannerCount - 1)") {
                                uiState.tab = .events
                                uiState.isDrawerExpanded = true
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.secondaryInk)
                            .help("查看全部实时事件")
                        }

                        Button("查") {
                            onAskEvent(event)
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                        .foregroundStyle(theme.accentInk)
                        .help("让全局助手查看并分析该事件")

                        if event.route != nil || event.agentRecord != nil {
                            Button("打开") {
                                onOpenEvent(event)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: metrics.drawerCaptionFontSize))
                            .foregroundStyle(theme.primaryInk.opacity(0.75))
                            .help("直接打开该会话窗口")
                        }

                        Button {
                            fleetEvents.dismissBanner(event.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: max(8.5, metrics.drawerCaptionFontSize - 2), weight: .semibold))
                                .foregroundStyle(theme.secondaryInk.opacity(0.78))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.plain)
                        .help("收起此提示")
                    }
                    .padding(.horizontal, padH)
                    .frame(height: metrics.eventBannerHeight)
                    .background(theme.eventBannerFill)

                    if showBottomDivider {
                        Rectangle().fill(theme.hairline).frame(height: 0.75)
                    }
                }
                .clipShape(HUDTopRoundedShape(radius: topCornerRadius))
            }
        }
        .onAppear {
            onVisibilityChange(event != nil)
        }
        .onChange(of: event != nil) { visible in
            onVisibilityChange(visible)
        }
    }

    private func iconName(for event: FleetEvent) -> String {
        switch event.kind {
        case .attention: return "exclamationmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .stalled: return "clock.badge.exclamationmark"
        case .completed: return "checkmark.circle.fill"
        case .hostOffline: return "wifi.slash"
        case .hostOnline: return "wifi"
        }
    }

    private func iconColor(for event: FleetEvent) -> Color {
        switch event.kind {
        case .attention, .error, .stalled: return .orange
        case .completed: return theme.accentInk
        case .hostOffline, .hostOnline: return theme.secondaryInk
        }
    }
}

private struct HUDEventsPane: View {
    @ObservedObject var fleetEvents: FleetEventStore
    @ObservedObject var chatSignal: HUDChatScrollSignal
    let onAskEvent: (FleetEvent) -> Void
    let onOpenEvent: (FleetEvent) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showActionableOnly = false

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }
    private var metrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: chatSignal.scale) }

    private var filteredEvents: [FleetEvent] {
        showActionableOnly ? fleetEvents.events.filter(\.isActionable) : fleetEvents.events
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                filterChip("全部 (\(fleetEvents.events.count))", active: !showActionableOnly) {
                    showActionableOnly = false
                }
                filterChip("待处理 (\(fleetEvents.actionableCount))", active: showActionableOnly) {
                    showActionableOnly = true
                }
                Spacer()
                Text(
                    fleetEvents.stalledThresholdMinutes > 0
                        ? "卡住阈值 \(fleetEvents.stalledThresholdMinutes)m"
                        : "卡住提醒已关闭"
                )
                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5)))
                .foregroundStyle(theme.secondaryInk)
            }
            .padding(.horizontal, metrics.toolbarHorizontalPadding)
            .padding(.vertical, 7)

            Rectangle().fill(theme.hairline).frame(height: 0.75)

            if filteredEvents.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: showActionableOnly ? "checkmark.seal" : "bell")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(theme.secondaryInk)
                    Text(showActionableOnly ? "当前没有阻塞或超时事件" : "暂无跨设备实时事件")
                        .font(.system(size: metrics.drawerBodyFontSize, weight: .medium))
                        .foregroundStyle(theme.primaryInk)
                    Text("本机与所有已连接电脑的会话完成、等待确认、报错与长时间卡住都会自动汇总到这里。")
                        .font(.system(size: metrics.drawerCaptionFontSize))
                        .foregroundStyle(theme.secondaryInk)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 22)
            } else {
                let actionable = filteredEvents.filter(\.isActionable)
                let recent = filteredEvents.filter { !$0.isActionable }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !actionable.isEmpty {
                            sectionTitle("待处理 · \(actionable.count)")
                            ForEach(Array(actionable.enumerated()), id: \.element.id) { idx, ev in
                                eventRow(ev)
                                if idx + 1 < actionable.count || !recent.isEmpty {
                                    Rectangle()
                                        .fill(theme.hairline)
                                        .frame(height: 0.5)
                                        .padding(.horizontal, metrics.toolbarHorizontalPadding)
                                }
                            }
                        }
                        if !recent.isEmpty {
                            if !actionable.isEmpty {
                                sectionTitle("近期动态")
                            }
                            ForEach(Array(recent.enumerated()), id: \.element.id) { idx, ev in
                                eventRow(ev)
                                if idx + 1 < recent.count {
                                    Rectangle()
                                        .fill(theme.hairline)
                                        .frame(height: 0.5)
                                        .padding(.horizontal, metrics.toolbarHorizontalPadding)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .onAppear {
            fleetEvents.markAllRead()
        }
    }

    private func filterChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: metrics.drawerCaptionFontSize, weight: active ? .semibold : .regular))
            .foregroundStyle(active ? theme.accentInk : theme.secondaryInk)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(active ? theme.accentChipFill : Color.clear)
            .clipShape(Capsule())
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
            .foregroundStyle(theme.secondaryInk)
            .padding(.horizontal, metrics.toolbarHorizontalPadding)
            .padding(.top, 7)
            .padding(.bottom, 3)
    }

    private func eventRow(_ event: FleetEvent) -> some View {
        let accentColor: Color = {
            if event.isResolved { return theme.secondaryInk }
            switch event.kind {
            case .attention, .error, .stalled: return .orange
            case .completed: return theme.accentInk
            case .hostOffline, .hostOnline: return theme.secondaryInk
            }
        }()

        return HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(accentColor.opacity(event.isResolved ? 0.35 : 0.95))
                .frame(width: 6, height: 6)
                .padding(.top, 5.5)

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    Text(event.hostName)
                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
                        .foregroundStyle(theme.secondaryInk)
                        .lineLimit(1)
                    Text(event.displayTarget)
                        .font(.system(size: metrics.drawerBodyFontSize - 0.5, weight: .semibold))
                        .foregroundStyle(event.isResolved ? theme.secondaryInk : theme.primaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(event.isResolved ? "\(event.statusLabel)·已恢复" : event.statusLabel)
                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1), weight: .medium))
                        .foregroundStyle(accentColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(event.relativeTimeText())
                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1)))
                        .foregroundStyle(theme.secondaryInk)
                        .lineLimit(1)
                }

                Text(event.summary)
                    .font(.system(size: metrics.drawerCaptionFontSize))
                    .foregroundStyle(theme.secondaryInk)
                    .lineLimit(2)

                HStack(spacing: 10) {
                    Button("让助手查") {
                        onAskEvent(event)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                    .foregroundStyle(theme.accentInk)

                    if event.route != nil || event.agentRecord != nil {
                        Button("打开会话") {
                            onOpenEvent(event)
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: metrics.drawerCaptionFontSize))
                        .foregroundStyle(theme.primaryInk.opacity(0.74))
                    }
                    Spacer()
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, metrics.toolbarHorizontalPadding)
        .padding(.vertical, round(max(7, 9 * metrics.scale)))
    }
}

// MARK: - Tasks / Fleet Pane (Multi-Host Grouped Agent Overview)

private struct HUDTasksPane: View {
    @ObservedObject var model: ControlCenterModel
    @ObservedObject var fleetEvents: FleetEventStore
    @ObservedObject var runtime: GlobalAgentRuntime
    @ObservedObject var chatSignal: HUDChatScrollSignal
    let onAsk: (AgentRecord, String?) -> Void
    let onOpen: (AgentRecord, UUID?) -> Void
    let onSubmitPrompt: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }
    private var metrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: chatSignal.scale) }

    var body: some View {
        let hostGroups = fleetEvents.orderedHostSnapshots(activeProfileID: model.activeProfileID)
        let useMultiHostGroups = hostGroups.count > 1

        VStack(spacing: 0) {
            if !useMultiHostGroups && model.agents.isEmpty {
                emptyTasksPlaceholder
            } else if useMultiHostGroups && hostGroups.allSatisfy({ $0.agents.isEmpty }) {
                emptyTasksPlaceholder
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if useMultiHostGroups {
                            ForEach(hostGroups) { group in
                                HStack(spacing: 6) {
                                    Text(group.hostName)
                                        .font(.system(size: max(10, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
                                        .foregroundStyle(theme.primaryInk.opacity(0.84))
                                    Text(group.isOnline ? "\(group.agents.count) 会话 · \(group.workingCount) 运行中" : "离线")
                                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1)))
                                        .foregroundStyle(group.isOnline ? theme.secondaryInk : Color.orange)
                                    Spacer()
                                }
                                .padding(.horizontal, metrics.toolbarHorizontalPadding)
                                .padding(.top, 8)
                                .padding(.bottom, 3)

                                if group.agents.isEmpty {
                                    Text("（无活跃会话）")
                                        .font(.system(size: metrics.drawerCaptionFontSize))
                                        .foregroundStyle(theme.secondaryInk)
                                        .padding(.horizontal, metrics.toolbarHorizontalPadding)
                                        .padding(.bottom, 6)
                                } else {
                                    ForEach(Array(group.agents.enumerated()), id: \.element.id) { index, agent in
                                        GlobalAgentFleetRow(
                                            agent: agent,
                                            theme: theme,
                                            metrics: metrics,
                                            onAsk: { onAsk(agent, group.hostName) },
                                            onOpen: { onOpen(agent, group.profileID) }
                                        )
                                        if index < group.agents.count - 1 {
                                            Rectangle()
                                                .fill(theme.hairline)
                                                .frame(height: 0.75)
                                                .padding(.leading, 30)
                                                .padding(.trailing, metrics.toolbarHorizontalPadding)
                                        }
                                    }
                                }
                            }
                        } else {
                            ForEach(Array(model.agents.enumerated()), id: \.element.id) { index, agent in
                                GlobalAgentFleetRow(
                                    agent: agent,
                                    theme: theme,
                                    metrics: metrics,
                                    onAsk: { onAsk(agent, nil) },
                                    onOpen: { onOpen(agent, model.activeProfileID) }
                                )
                                if index < model.agents.count - 1 {
                                    Rectangle()
                                        .fill(theme.hairline)
                                        .frame(height: 0.75)
                                        .padding(.leading, 30)
                                        .padding(.trailing, metrics.toolbarHorizontalPadding)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Rectangle().fill(theme.hairline).frame(height: 0.75)
            HStack(spacing: 6) {
                quickPromptButton("总结全部进度", prompt: "帮我汇总本机及所有已连接电脑当前运行中 Agent 的进度、产出和待处理事项。")
                quickPromptButton("排查阻塞与超时", prompt: "检查所有电脑中是否有卡住超时、报错或等待确认的会话，并给出具体处理建议。")
                Spacer()
            }
            .padding(.horizontal, metrics.toolbarHorizontalPadding)
            .padding(.vertical, 9)
        }
    }

    private var emptyTasksPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(theme.secondaryInk)
            Text("当前没有检测到的运行中 Agent")
                .font(.system(size: metrics.drawerBodyFontSize, weight: .medium))
                .foregroundStyle(theme.primaryInk)
            Text("启动 Herdr 或 TermBridge 会话后，全局助手会自动感知并可统筹调度。")
                .font(.system(size: metrics.drawerCaptionFontSize))
                .foregroundStyle(theme.secondaryInk)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    private func quickPromptButton(_ title: String, prompt: String) -> some View {
        Button {
            onSubmitPrompt(prompt)
        } label: {
            Text(title)
                .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                .foregroundStyle(theme.primaryInk)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(theme.subtleChipFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.subtleChipStroke, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Embedded Live Agy PTY Terminal Pane

private struct HUDTerminalPane: View {
    @ObservedObject var runtime: GlobalAgentRuntime
    @Environment(\.colorScheme) private var colorScheme

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }

    var body: some View {
        VStack(spacing: 0) {
            if let gate = runtime.interactiveGatePrompt {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text(gate)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.primaryInk)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12))
            }
            HUDTerminalContainer(terminalView: runtime.terminalView)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(8)
        }
    }
}

private struct HUDTerminalContainer: NSViewRepresentable {
    let terminalView: GlobalAgentTerminalView

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        terminalView.removeFromSuperview()
        terminalView.frame = host.bounds
        terminalView.autoresizingMask = [.width, .height]
        host.addSubview(terminalView)
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if terminalView.superview !== nsView {
            terminalView.removeFromSuperview()
            terminalView.frame = nsView.bounds
            terminalView.autoresizingMask = [.width, .height]
            nsView.addSubview(terminalView)
        }
    }
}

// MARK: - Floating Input Card (Proportional Scaling + Zero NSPopUpButton)

private struct HUDInputCard: View {
    let model: ControlCenterModel
    let runtime: GlobalAgentRuntime
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let draftState: GlobalAgentDraftState
    let drawerSignal: GlobalAgentDrawerSignal
    let showInlineEventBanner: Bool
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onSendCurrentDraft: () -> Void
    let onSteerCurrentDraft: () -> Void
    let onEditQueuedItem: (UUID) -> Void
    let onSteerQueuedItem: (UUID) -> Void
    let onAskEvent: (FleetEvent) -> Void
    let onOpenEvent: (FleetEvent) -> Void
    let onSubmitPrompt: (String) -> Void
    let onAttachmentPresenceChange: (Bool) -> Void
    let onQueueCountChange: (Int) -> Void
    let onLiveEventBannerChange: (Bool) -> Void
    let onComposerExtraHeightChange: (CGFloat) -> Void
    let onResetScale: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showInlineEventBanner {
                HUDLiveEventBanner(
                    fleetEvents: model.fleetEvents,
                    uiState: uiState,
                    theme: theme,
                    metrics: metrics,
                    showBottomDivider: true,
                    topCornerRadius: metrics.inputCornerRadius,
                    onAskEvent: onAskEvent,
                    onOpenEvent: onOpenEvent,
                    onVisibilityChange: onLiveEventBannerChange
                )
            }

            HUDQueueStrip(
                queueState: runtime.queueState,
                theme: theme,
                metrics: metrics,
                topCornerRadius: (showInlineEventBanner && model.fleetEvents.bannerEvent != nil) ? 0 : metrics.inputCornerRadius,
                onSteerItem: onSteerQueuedItem,
                onEditItem: onEditQueuedItem,
                onRemoveItem: { _ = runtime.removeQueuedItem(id: $0) },
                onResumeQueue: { runtime.resumeQueue(context: model.makeGlobalAgentTurnContext()) },
                onClearQueue: { runtime.clearQueue() },
                onQueueCountChange: onQueueCountChange
            )

            VStack(alignment: .leading, spacing: metrics.inputStackSpacing) {
                HUDAttachmentStrip(
                    draftState: draftState,
                    theme: theme,
                    metrics: metrics,
                    onPresenceChange: onAttachmentPresenceChange
                )

                HUDComposerArea(
                    draftState: draftState,
                    drawerSignal: drawerSignal,
                    workspaceURL: runtime.attachmentsWorkspaceURL,
                    theme: theme,
                    metrics: metrics,
                    onSend: onSendCurrentDraft,
                    onSteerSend: onSteerCurrentDraft,
                    onStop: { runtime.stop() },
                    onEscape: onDismiss,
                    onExtraHeightChange: onComposerExtraHeightChange
                )
                .padding(.horizontal, metrics.inputHorizontalPadding)

                HStack(spacing: metrics.toolbarSpacing) {
                    HUDNativeMenuButton(
                        helpText: "快捷统筹指令、超时设置与附件",
                        buildMenu: {
                            let menu = NSMenu()
                            menu.addItem(makeMenuItem("添加图片或文件…") {
                                pickAttachments()
                            })
                            menu.addItem(makeMenuItem("新对话") { runtime.newConversation() })
                            menu.addItem(.separator())
                            menu.addItem(makeMenuItem("总结全部 Agent 进度") {
                                onSubmitPrompt("帮我汇总当前所有运行中 Agent 的进度、产出和待处理事项。")
                            })
                            menu.addItem(makeMenuItem("检查阻塞或超时会话") {
                                onSubmitPrompt("检查当前所有电脑中是否有卡住超时、报错或等待确认的会话，列出具体设备、pane 和原因。")
                            })
                            menu.addItem(makeMenuItem("打开底层 Agy PTY 终端") {
                                uiState.hasMountedTerminal = true
                                runtime.ensureInteractiveTerminalStarted()
                                uiState.tab = .terminal
                            })
                            menu.addItem(.separator())
                            let permSubmenu = NSMenu()
                            for mode in GlobalAgentPermissionMode.allCases {
                                let item = makeMenuItem(mode.label) {
                                    runtime.setPermissionMode(mode)
                                }
                                item.state = (mode == runtime.permissionMode) ? .on : .off
                                permSubmenu.addItem(item)
                            }
                            let permRoot = NSMenuItem(title: "权限模式：\(runtime.permissionMode.shortLabel)", action: nil, keyEquivalent: "")
                            permRoot.submenu = permSubmenu
                            menu.addItem(permRoot)

                            let stallSubmenu = NSMenu()
                            for mins in FleetEventStore.stalledThresholdChoices {
                                let title = mins == 0 ? "关闭卡住超时提醒" : "\(mins) 分钟无进展"
                                let item = makeMenuItem(title) {
                                    model.fleetEvents.setStalledThresholdMinutes(mins)
                                }
                                item.state = (mins == model.fleetEvents.stalledThresholdMinutes) ? .on : .off
                                stallSubmenu.addItem(item)
                            }
                            let stallLabel = model.fleetEvents.stalledThresholdMinutes == 0
                                ? "已关闭"
                                : "\(model.fleetEvents.stalledThresholdMinutes) 分钟"
                            let stallRoot = NSMenuItem(title: "卡住超时提醒：\(stallLabel)", action: nil, keyEquivalent: "")
                            stallRoot.submenu = stallSubmenu
                            menu.addItem(stallRoot)

                            menu.addItem(makeMenuItem("重置浮窗尺寸") {
                                onResetScale()
                            })
                            menu.addItem(makeMenuItem("刷新 Agent 列表") {
                                model.refresh()
                            })
                            return menu
                        },
                        label: {
                            Image(systemName: "plus")
                                .font(.system(size: metrics.toolbarIconSize, weight: .regular))
                                .foregroundStyle(theme.primaryInk)
                                .frame(width: metrics.plusButtonSize, height: metrics.plusButtonSize)
                        }
                    )

                    HUDFleetToggleButton(model: model, fleetEvents: model.fleetEvents, uiState: uiState, theme: theme, metrics: metrics)

                    HUDEventsToggleButton(fleetEvents: model.fleetEvents, uiState: uiState, theme: theme, metrics: metrics)

                    Spacer(minLength: 4)

                    HUDModelPickerButton(runtime: runtime, theme: theme, metrics: metrics)

                    HUDExpandHistoryButton(runtime: runtime, uiState: uiState, theme: theme, metrics: metrics)

                    HUDSendStopButton(
                        runtime: runtime,
                        draftState: draftState,
                        theme: theme,
                        metrics: metrics,
                        onSend: onSendCurrentDraft
                    )
                }
                .padding(.horizontal, metrics.toolbarHorizontalPadding)
                .padding(.bottom, metrics.toolbarBottomPadding)
            }
        }
        .frame(width: metrics.cardWidth)
        .modifier(
            MacGlassCardModifier(
                cornerRadius: metrics.inputCornerRadius,
                isDark: theme.isDark,
                blendingMode: .behindWindow,
                tint: theme.isDark
                    ? Color(red: 0.12, green: 0.135, blue: 0.165).opacity(0.52)
                    : Color(red: 0.96, green: 0.98, blue: 1.0).opacity(0.76)
            )
        )
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.title = "添加图片或文件"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let sources: [TerminalImageSource] = panel.urls.map { url in
            MacChatAttachmentReader.isImage(url) ? .file(url) : .document(url)
        }
        stageAttachmentsIntoDraft(sources, draftState: draftState, workspaceURL: runtime.attachmentsWorkspaceURL)
    }
}

@MainActor
private func stageAttachmentsIntoDraft(
    _ sources: [TerminalImageSource],
    draftState: GlobalAgentDraftState,
    workspaceURL: URL
) {
    guard !sources.isEmpty else { return }
    draftState.attachmentError = nil
    Task.detached(priority: .userInitiated) {
        do {
            let staged = try GlobalAgentRuntime.stageAttachments(sources, in: workspaceURL)
            await MainActor.run {
                draftState.attachments.append(contentsOf: staged)
                if draftState.attachments.count > 8 {
                    draftState.attachments = Array(draftState.attachments.suffix(8))
                }
            }
        } catch {
            await MainActor.run {
                draftState.attachmentError = error.localizedDescription
            }
        }
    }
}

@MainActor
private enum HUDThumbnailCache {
    private static let cache = NSCache<NSString, NSImage>()
    static func image(for path: String) -> NSImage? {
        let key = path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

private struct HUDAttachmentStrip: View {
    @ObservedObject var draftState: GlobalAgentDraftState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onPresenceChange: (Bool) -> Void

    var body: some View {
        let hasItems = !draftState.attachments.isEmpty || draftState.attachmentError != nil
        Group {
            if hasItems {
                VStack(alignment: .leading, spacing: 4) {
                    if !draftState.attachments.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(draftState.attachments) { item in
                                    attachmentChip(item)
                                }
                            }
                            .padding(.horizontal, metrics.inputHorizontalPadding)
                            .padding(.top, metrics.inputTopPadding)
                        }
                    }
                    if let error = draftState.attachmentError {
                        Text(error)
                            .font(.system(size: max(10, metrics.drawerCaptionFontSize - 0.5)))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, metrics.inputHorizontalPadding)
                            .padding(.top, draftState.attachments.isEmpty ? metrics.inputTopPadding : 0)
                    }
                }
            }
        }
        .onChange(of: hasItems) { present in
            onPresenceChange(present)
        }
    }

    private func attachmentChip(_ item: GlobalAgentAttachment) -> some View {
        let size = metrics.attachmentThumbSize
        return ZStack(alignment: .topTrailing) {
            if item.isImage, let img = HUDThumbnailCache.image(for: item.path) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.subtleChipStroke, lineWidth: 0.75)
                    )
            } else {
                HStack(spacing: 5) {
                    Image(systemName: item.isImage ? "photo" : "doc.text")
                        .font(.system(size: max(11, metrics.drawerCaptionFontSize)))
                        .foregroundStyle(theme.secondaryInk)
                    Text(item.fileName)
                        .font(.system(size: max(10.5, metrics.drawerCaptionFontSize - 0.5)))
                        .foregroundStyle(theme.primaryInk)
                        .lineLimit(1)
                        .frame(maxWidth: 110, alignment: .leading)
                }
                .padding(.horizontal, 9)
                .frame(height: size)
                .background(theme.subtleChipFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.subtleChipStroke, lineWidth: 0.75)
                )
            }

            Button {
                draftState.attachments.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.white, Color.black.opacity(0.65))
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .help("移除附件")
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }
}

/// Clips ONLY the top two corners of a strip inside the floating card so `NSTextView` never sits inside an offscreen mask.
private struct HUDTopRoundedShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        guard radius > 0 else { return Path(rect) }
        let r = min(radius, min(rect.width / 2, rect.height))
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct HUDQueueStrip: View {
    @ObservedObject var queueState: GlobalAgentQueueState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    var topCornerRadius: CGFloat = 0
    let onSteerItem: (UUID) -> Void
    let onEditItem: (UUID) -> Void
    let onRemoveItem: (UUID) -> Void
    let onResumeQueue: () -> Void
    let onClearQueue: () -> Void
    let onQueueCountChange: (Int) -> Void

    var body: some View {
        let items = queueState.items
        // Align optically with NSTextView's 5pt lineFragmentPadding and stay clear of the 26pt input card corner arcs.
        let stripPadH = metrics.inputHorizontalPadding + 5
        Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    if items.count > 1 || queueState.isPaused {
                        HStack(spacing: 6) {
                            Text(queueState.isPaused ? "队列已暂停（\(items.count)）" : "待发队列（\(items.count)）")
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
                                .foregroundStyle(queueState.isPaused ? Color.orange : theme.accentInk)
                            Spacer()
                            if queueState.isPaused {
                                Button("继续发送", action: onResumeQueue)
                                    .buttonStyle(.borderless)
                                    .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .medium))
                                    .foregroundStyle(theme.accentInk)
                            }
                            Button("清空", action: onClearQueue)
                                .buttonStyle(.borderless)
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5)))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        .padding(.horizontal, stripPadH)
                        .padding(.top, 6)
                        .padding(.bottom, 3)
                    }

                    let visibleItems = Array(items.prefix(2))
                    ForEach(Array(visibleItems.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 6) {
                            if items.count == 1 && !queueState.isPaused {
                                Text("排队中")
                                    .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .semibold))
                                    .foregroundStyle(theme.accentInk)
                            } else {
                                Text("\(idx + 1).")
                                    .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), design: .monospaced))
                                    .foregroundStyle(theme.secondaryInk)
                            }
                            if !item.attachments.isEmpty {
                                Image(systemName: "paperclip")
                                    .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1)))
                                    .foregroundStyle(theme.secondaryInk)
                            }
                            Text(item.displayText)
                                .font(.system(size: metrics.drawerCaptionFontSize))
                                .foregroundStyle(theme.primaryInk)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Button("插队") {
                                onSteerItem(item.id)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .medium))
                            .foregroundStyle(theme.accentInk)
                            .help("中断当前回复并立即发送这条消息")

                            Button("编辑") {
                                onEditItem(item.id)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5)))
                            .foregroundStyle(theme.secondaryInk)
                            .help("撤回到输入框修改")

                            Button {
                                onRemoveItem(item.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: max(8.5, metrics.drawerCaptionFontSize - 2), weight: .semibold))
                                    .foregroundStyle(theme.secondaryInk.opacity(0.75))
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                            .help("取消该条排队消息")
                        }
                        .padding(.horizontal, stripPadH)
                        .padding(.vertical, items.count == 1 && !queueState.isPaused ? 7.5 : 4.5)
                    }

                    if items.count > 2 {
                        Text("还有 \(items.count - 2) 条排队消息…")
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1)))
                            .foregroundStyle(theme.secondaryInk)
                            .padding(.horizontal, stripPadH)
                            .padding(.bottom, 5)
                    }

                    Rectangle().fill(theme.hairline).frame(height: 0.75)
                }
                .background(theme.eventBannerFill)
                .clipShape(HUDTopRoundedShape(radius: topCornerRadius))
            }
        }
        .onAppear {
            onQueueCountChange(items.count)
        }
        .onChange(of: items.count) { count in
            onQueueCountChange(count)
        }
    }
}

private struct HUDComposerArea: View {
    @ObservedObject var draftState: GlobalAgentDraftState
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    let workspaceURL: URL
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onSend: () -> Void
    let onSteerSend: () -> Void
    let onStop: () -> Void
    let onEscape: () -> Void
    let onExtraHeightChange: (CGFloat) -> Void

    private var composerHeight: CGFloat {
        let newlineCount = draftState.text.filter { $0 == "\n" }.count
        let charsPerLine = max(14.0, Double(metrics.cardWidth - metrics.inputHorizontalPadding * 2) / Double(metrics.inputFontSize * 0.92))
        let approxWrapped = max(1, Int(ceil(Double(max(1, draftState.text.count)) / charsPerLine)))
        let lines = min(5, max(newlineCount + 1, approxWrapped))
        return max(metrics.composerMinHeight, CGFloat(lines) * metrics.composerLineHeight + 6)
    }

    private var placeholderText: String {
        if drawerSignal.isStreaming {
            return metrics.isCompactWidth ? "Enter 排队 · ⌘Enter 插队" : "输入补充指令，Enter 排队 · ⌘Enter 立即插队"
        }
        return metrics.isCompactWidth ? "问问 TermBridge" : "问问 TermBridge（支持 ⌘V 粘贴图片）"
    }

    var body: some View {
        let currentHeight = composerHeight
        let extraHeight = max(0, currentHeight - metrics.composerMinHeight)
        GlobalAgentComposerView(
            text: $draftState.text,
            focusNonce: draftState.focusNonce,
            fontSize: metrics.inputFontSize,
            placeholder: placeholderText,
            placeholderColor: theme.placeholderNSColor,
            onSend: onSend,
            onSteerSend: onSteerSend,
            onStop: onStop,
            onEscape: onEscape,
            onAttachments: { sources in
                stageAttachmentsIntoDraft(sources, draftState: draftState, workspaceURL: workspaceURL)
            }
        )
        .frame(height: currentHeight)
        .padding(.top, draftState.attachments.isEmpty ? metrics.inputTopPadding : round(max(4, 6 * metrics.scale)))
        .onAppear {
            if extraHeight > 0 {
                onExtraHeightChange(extraHeight)
            }
        }
        .onChange(of: extraHeight) { updated in
            onExtraHeightChange(updated)
        }
    }
}

private struct HUDFleetToggleButton: View {
    @ObservedObject var model: ControlCenterModel
    @ObservedObject var fleetEvents: FleetEventStore
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    private var totalAgents: Int {
        fleetEvents.hostSnapshots.count > 1 ? fleetEvents.totalOnlineAgentCount : model.agents.count
    }

    private var totalWorking: Int {
        fleetEvents.hostSnapshots.count > 1 ? fleetEvents.totalOnlineWorkingCount : model.workingCount
    }

    private var label: String {
        if totalAgents == 0 { return metrics.isCompactWidth ? "0" : "暂无 Agent" }
        if metrics.isCompactWidth {
            return totalWorking > 0 ? "\(totalAgents)·\(totalWorking)" : "\(totalAgents)"
        }
        if totalWorking > 0 { return "\(totalAgents) Agent · \(totalWorking) 运行" }
        return "\(totalAgents) 个 Agent"
    }

    var body: some View {
        Button {
            uiState.tab = (uiState.tab == .tasks) ? .chat : .tasks
        } label: {
            HStack(spacing: max(3, round(5 * metrics.scale))) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: metrics.fleetIconSize, weight: .regular))
                Text(label)
                    .font(.system(size: metrics.toolbarFontSize, weight: .regular))
                    .lineLimit(1)
                if model.attentionCount > 0 {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: max(4.5, 5.5 * metrics.scale), height: max(4.5, 5.5 * metrics.scale))
                }
            }
            .foregroundStyle(uiState.tab == .tasks ? theme.accentInk : theme.primaryInk)
            .padding(.horizontal, uiState.tab == .tasks ? round(max(6, 9 * metrics.scale)) : 3)
            .padding(.vertical, round(max(3, 4.5 * metrics.scale)))
            .background(uiState.tab == .tasks ? theme.accentChipFill : Color.clear)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("查看所有设备的运行中 Agent")
    }
}

private struct HUDEventsToggleButton: View {
    @ObservedObject var fleetEvents: FleetEventStore
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    var body: some View {
        let actionable = fleetEvents.actionableCount
        let badge = actionable > 0 ? actionable : fleetEvents.unreadCount
        let isSelected = uiState.tab == .events
        let tint: Color = {
            if isSelected { return theme.accentInk }
            if actionable > 0 { return .orange }
            if badge > 0 { return theme.primaryInk }
            return theme.secondaryInk
        }()

        Button {
            uiState.tab = isSelected ? .chat : .events
        } label: {
            HStack(spacing: max(2.5, round(3.5 * metrics.scale))) {
                Image(systemName: badge > 0 ? "bell.badge" : "bell")
                    .font(.system(size: max(10.5, metrics.fleetIconSize - 0.5), weight: .regular))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: max(9.5, metrics.toolbarFontSize - 1), weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, (isSelected || badge > 0) ? round(max(5, 7 * metrics.scale)) : 4)
            .padding(.vertical, round(max(3, 4.5 * metrics.scale)))
            .background(
                isSelected
                    ? theme.accentChipFill
                    : (actionable > 0 ? Color.orange.opacity(0.11) : Color.clear)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(actionable > 0 ? "实时事件（\(actionable) 项阻塞或超时待处理）" : "跨设备实时事件流")
    }
}

private struct HUDModelPickerButton: View {
    let runtime: GlobalAgentRuntime
    @ObservedObject var modelState: GlobalAgentModelState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    init(runtime: GlobalAgentRuntime, theme: GlobalAgentHUDTheme, metrics: GlobalAgentHUDMetrics) {
        self.runtime = runtime
        self.modelState = runtime.modelState
        self.theme = theme
        self.metrics = metrics
    }

    var body: some View {
        HUDNativeMenuButton(
            helpText: "切换本地 Agy CLI 模型（保留当前对话上下文）",
            buildMenu: {
                let menu = NSMenu()
                for option in modelState.availableModels {
                    let item = makeMenuItem(option.displayName) {
                        runtime.selectModel(option.slug)
                    }
                    item.state = option.slug == modelState.selectedModel ? .on : .off
                    menu.addItem(item)
                }
                return menu
            },
            label: {
                HStack(spacing: 3) {
                    Text(modelState.selectedOption.shortLabel)
                        .font(.system(size: metrics.toolbarFontSize, weight: .medium))
                        .foregroundStyle(theme.primaryInk.opacity(0.84))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: max(8, round(8.5 * metrics.scale)), weight: .semibold))
                        .foregroundStyle(theme.primaryInk.opacity(0.45))
                }
                .padding(.horizontal, max(4, round(6 * metrics.scale)))
                .padding(.vertical, 3)
            }
        )
    }
}

private struct HUDExpandHistoryButton: View {
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    @ObservedObject var uiState: GlobalAgentHUDUIState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics

    init(runtime: GlobalAgentRuntime, uiState: GlobalAgentHUDUIState, theme: GlobalAgentHUDTheme, metrics: GlobalAgentHUDMetrics) {
        self.drawerSignal = runtime.drawerSignal
        self.uiState = uiState
        self.theme = theme
        self.metrics = metrics
    }

    var body: some View {
        if uiState.tab == .chat && !uiState.isDrawerExpanded && drawerSignal.hasContent {
            Button {
                uiState.isDrawerExpanded = true
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: max(10, metrics.toolbarFontSize - 1), weight: .semibold))
                    .foregroundStyle(theme.secondaryInk)
                    .frame(width: metrics.plusButtonSize, height: metrics.plusButtonSize)
            }
            .buttonStyle(.plain)
            .help("展开历史对话")
        }
    }
}

/// Four-state action area for Idle/Streaming × Empty/Non-Empty draft:
/// 1. Idle + empty: disabled Send ↑
/// 2. Idle + draft: active blue Send ↑
/// 3. Streaming + empty: single calm Stop ■
/// 4. Streaming + draft: dual side-by-side Stop ■ (secondary) + Queue/Send ↑ (primary)
private struct HUDSendStopButton: View {
    @ObservedObject var runtime: GlobalAgentRuntime
    @ObservedObject var draftState: GlobalAgentDraftState
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onSend: () -> Void

    var body: some View {
        let canSend = !draftState.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftState.attachments.isEmpty
        let streaming = runtime.isStreaming

        HStack(spacing: 6) {
            if streaming {
                Button {
                    runtime.stop()
                } label: {
                    ZStack {
                        Circle()
                            .fill(theme.stopButtonFill)
                            .frame(width: metrics.sendButtonSize, height: metrics.sendButtonSize)
                            .overlay(
                                Circle().strokeBorder(theme.stopButtonStroke, lineWidth: 0.75)
                            )
                        Image(systemName: "stop.fill")
                            .font(.system(size: metrics.stopIconSize, weight: .semibold))
                            .foregroundStyle(theme.stopButtonInk)
                    }
                }
                .buttonStyle(.plain)
                .help(canSend ? "停止当前生成（保留输入框草稿，⌘.）" : "停止当前生成（⌘.）")
            }

            if !streaming || canSend {
                Button {
                    guard canSend else { return }
                    onSend()
                } label: {
                    ZStack {
                        Circle()
                            .fill(canSend ? theme.skyButtonActiveFill : theme.skyButtonIdleFill)
                            .frame(width: metrics.sendButtonSize, height: metrics.sendButtonSize)
                        Image(systemName: streaming ? "arrow.up.to.line" : "arrow.up")
                            .font(.system(size: metrics.sendIconSize, weight: .semibold))
                            .foregroundStyle(canSend ? theme.skyButtonActiveInk : theme.skyButtonIdleInk)
                    }
                }
                .buttonStyle(.plain)
                .allowsHitTesting(canSend)
                .help(streaming ? "加入排队（Enter 排队 · ⌘Enter 立即插队）" : "发送（Return）")
            }
        }
    }
}

// MARK: - Zero-NSPopUpButton Native On-Demand NSMenu Anchor

private final class MenuClosureAction: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke(_ sender: Any?) { handler() }
}

private func makeMenuItem(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
    let box = MenuClosureAction(action)
    let item = NSMenuItem(title: title, action: #selector(MenuClosureAction.invoke(_:)), keyEquivalent: "")
    item.target = box
    item.representedObject = box
    return item
}

private struct HUDNativeMenuButton<Label: View>: View {
    let helpText: String
    let buildMenu: () -> NSMenu
    @ViewBuilder let label: () -> Label
    @State private var anchorView: NSView?

    var body: some View {
        Button {
            guard let anchorView else { return }
            let menu = buildMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 6), in: anchorView)
        } label: {
            label()
                .contentShape(Rectangle())
                .background(MenuAnchorResolver { anchorView = $0 })
        }
        .buttonStyle(.plain)
        .help(helpText)
    }
}

private struct MenuAnchorResolver: NSViewRepresentable {
    let onResolve: (NSView) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onResolve(view) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Message Row, Fleet Row & Cached Markdown Renderer

/// Summarizes all tool calls within an assistant turn into a single-row collapsed descriptor.
struct GlobalAgentToolGroupSummary: Equatable, Sendable {
    let totalCount: Int
    let completedCount: Int
    let runningCount: Int
    let failedCount: Int
    let isRunning: Bool
    let headline: String
    let trailingLabel: String?

    static func build(steps: [GlobalAgentToolStep], messageIsStreaming: Bool) -> GlobalAgentToolGroupSummary {
        let total = steps.count
        let runningSteps = steps.filter(\.isRunning)
        let running = runningSteps.count
        let completed = total - running
        let failed = steps.filter(\.isFailed).count
        let activeRunning = running > 0
        let totalDuration = steps.compactMap(\.durationSeconds).reduce(0, +)

        let headline: String
        let trailing: String?

        if activeRunning {
            let current = runningSteps.last ?? steps.last
            let desc = current?.summary ?? current?.name ?? "工具"
            headline = "正在执行 · \(desc)"
            trailing = "\(completed)/\(total)"
        } else if total == 1, let only = steps.first {
            let desc = only.summary ?? only.name
            headline = only.isFailed ? "工具执行失败 · \(desc)" : "已调用 1 个工具 · \(desc)"
            trailing = totalDuration > 0 ? String(format: "%.1fs", totalDuration) : nil
        } else {
            if failed > 0 {
                headline = "已调用 \(total) 个工具 · \(failed) 项失败"
            } else if messageIsStreaming {
                headline = "已完成 \(total) 个工具调用"
            } else {
                headline = "已调用 \(total) 个工具"
            }
            trailing = totalDuration > 0 ? String(format: "%.1fs", totalDuration) : nil
        }

        return GlobalAgentToolGroupSummary(
            totalCount: total,
            completedCount: completed,
            runningCount: running,
            failedCount: failed,
            isRunning: activeRunning,
            headline: headline,
            trailingLabel: trailing
        )
    }
}

private struct GlobalAgentToolGroupView: View {
    let steps: [GlobalAgentToolStep]
    let messageIsStreaming: Bool
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    @State private var isGroupExpanded = false
    @State private var expandedStepIDs: Set<String> = []
    @State private var collapsedFailedStepIDs: Set<String> = []

    var body: some View {
        let summary = GlobalAgentToolGroupSummary.build(steps: steps, messageIsStreaming: messageIsStreaming)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isGroupExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    if summary.isRunning {
                        ProgressView().controlSize(.mini)
                    } else if summary.failedCount > 0 {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: max(10, metrics.drawerCaptionFontSize - 0.5)))
                            .foregroundStyle(.orange)
                    } else {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: metrics.drawerCaptionFontSize))
                            .foregroundStyle(theme.secondaryInk)
                    }

                    Text(summary.headline)
                        .font(.system(size: metrics.drawerCaptionFontSize, design: summary.isRunning || summary.totalCount == 1 ? .monospaced : .default))
                        .foregroundStyle(summary.failedCount > 0 && !summary.isRunning ? Color.orange : theme.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if let trailing = summary.trailingLabel {
                        Text(trailing)
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1), design: .monospaced))
                            .foregroundStyle(theme.secondaryInk)
                    }

                    Image(systemName: isGroupExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: max(8.5, metrics.drawerCaptionFontSize - 2), weight: .semibold))
                        .foregroundStyle(theme.secondaryInk.opacity(0.75))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isGroupExpanded {
                Rectangle()
                    .fill(theme.hairline)
                    .frame(height: 0.5)

                if steps.count > 6 {
                    ScrollView {
                        stepListBody
                    }
                    .frame(maxHeight: 200)
                } else {
                    stepListBody
                }
            }
        }
        .background(theme.subtleChipFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.hairline.opacity(0.75), lineWidth: 0.5)
        )
    }

    private var stepListBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                toolStepRow(step)
                if idx + 1 < steps.count {
                    Rectangle()
                        .fill(theme.hairline.opacity(0.6))
                        .frame(height: 0.5)
                        .padding(.horizontal, 9)
                }
            }
        }
    }

    private func toolStepRow(_ step: GlobalAgentToolStep) -> some View {
        let detail = step.error ?? step.outputPreview
        let hasDetail = detail.map { !$0.isEmpty } ?? false
        let isDetailOpen = expandedStepIDs.contains(step.id)
            || (hasDetail && step.isFailed && !collapsedFailedStepIDs.contains(step.id))

        return VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasDetail else { return }
                if isDetailOpen {
                    expandedStepIDs.remove(step.id)
                    if step.isFailed { collapsedFailedStepIDs.insert(step.id) }
                } else {
                    collapsedFailedStepIDs.remove(step.id)
                    expandedStepIDs.insert(step.id)
                }
            } label: {
                HStack(spacing: 6) {
                    if step.isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: step.isFailed ? "xmark.circle" : "checkmark.circle")
                            .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5)))
                            .foregroundStyle(step.isFailed ? .orange : theme.secondaryInk.opacity(0.8))
                    }
                    Text(step.summary ?? step.name)
                        .font(.system(size: max(10, metrics.drawerCaptionFontSize - 0.5), design: .monospaced))
                        .foregroundStyle(step.isFailed ? .orange : theme.primaryInk.opacity(0.84))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let sec = step.durationSeconds {
                        Text(String(format: "%.1fs", sec))
                            .font(.system(size: max(9, metrics.drawerCaptionFontSize - 1.5), design: .monospaced))
                            .foregroundStyle(theme.secondaryInk)
                    }
                    if hasDetail {
                        Image(systemName: isDetailOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: max(8, metrics.drawerCaptionFontSize - 2.5), weight: .semibold))
                            .foregroundStyle(theme.secondaryInk.opacity(0.7))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isDetailOpen, let detail, !detail.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill((step.isFailed ? Color.orange : theme.secondaryInk).opacity(0.35))
                        .frame(width: 2)
                    Text(detail)
                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1), design: .monospaced))
                        .foregroundStyle(step.isFailed ? .orange : theme.secondaryInk)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 18)
                .padding(.trailing, 9)
                .padding(.bottom, 6)
            }
        }
    }
}

private struct GlobalAgentMessageRow: View, Equatable {
    let message: GlobalAgentMessage
    var activeStatusText: String? = nil
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    @State private var copied = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message
            && lhs.activeStatusText == rhs.activeStatusText
            && lhs.theme.isDark == rhs.theme.isDark
            && lhs.metrics.scale == rhs.metrics.scale
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: round(max(24, 56 * metrics.scale)))
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.attachments.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(message.attachments) { item in
                                if item.isImage, let img = HUDThumbnailCache.image(for: item.path) {
                                    Image(nsImage: img)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                } else {
                                    Label(item.fileName, systemImage: item.isImage ? "photo" : "doc.text")
                                        .font(.system(size: metrics.drawerCaptionFontSize))
                                        .foregroundStyle(theme.primaryInk)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(theme.subtleChipFill)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }
                    }
                    Text(message.text)
                        .font(.system(size: metrics.drawerBodyFontSize))
                        .foregroundStyle(theme.primaryInk)
                        .textSelection(.enabled)
                        .padding(.horizontal, round(max(9, 13 * metrics.scale)))
                        .padding(.vertical, round(max(6, 8 * metrics.scale)))
                        .background(theme.userBubbleFill)
                        .clipShape(RoundedRectangle(cornerRadius: round(max(11, 15 * metrics.scale)), style: .continuous))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !message.toolSteps.isEmpty {
                    GlobalAgentToolGroupView(
                        steps: message.toolSteps,
                        messageIsStreaming: message.isStreaming,
                        theme: theme,
                        metrics: metrics
                    )
                }

                if !message.text.isEmpty {
                    GlobalAgentMarkdownView(text: message.text, theme: theme, metrics: metrics, isError: message.isError)
                        .equatable()
                }

                if message.isStreaming {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(activeStatusText ?? (message.text.isEmpty ? "正在思考与检索上下文…" : "正在输出…"))
                            .font(.system(size: metrics.drawerCaptionFontSize))
                            .foregroundStyle(theme.secondaryInk)
                            .lineLimit(1)
                    }
                }

                if !message.isStreaming && !message.text.isEmpty {
                    HStack(spacing: 8) {
                        if let modelLabel = message.modelLabel {
                            Text(modelLabel)
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), weight: .medium))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        if let duration = message.durationSeconds {
                            Text(String(format: "%.1fs", duration))
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5), design: .monospaced))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.text, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 0.5)))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        .buttonStyle(.plain)
                        .help("复制回复")
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct GlobalAgentFleetRow: View {
    let agent: AgentRecord
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let onAsk: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(agent.displayName)
                        .font(.system(size: metrics.drawerBodyFontSize - 0.5, weight: .semibold))
                        .foregroundStyle(theme.primaryInk)
                        .lineLimit(1)
                    if let ws = agent.workspace, !ws.isEmpty, ws != agent.displayName, !metrics.isCompactWidth {
                        Text(ws)
                            .font(.system(size: metrics.drawerCaptionFontSize))
                            .foregroundStyle(theme.secondaryInk)
                            .lineLimit(1)
                    }
                    Text(localizedStatus)
                        .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1), weight: .medium))
                        .foregroundStyle(statusTextColor)
                }
                Text(agent.paneId.map { "\($0) · \(agent.summary)" } ?? agent.summary)
                    .font(.system(size: metrics.drawerCaptionFontSize))
                    .foregroundStyle(theme.secondaryInk)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button("问它", action: onAsk)
                .buttonStyle(.borderless)
                .font(.system(size: metrics.drawerCaptionFontSize, weight: .medium))
                .foregroundStyle(Color.accentColor)
            Button("打开", action: onOpen)
                .buttonStyle(.borderless)
                .font(.system(size: metrics.drawerCaptionFontSize))
                .foregroundStyle(theme.primaryInk.opacity(0.72))
        }
        .padding(.horizontal, metrics.toolbarHorizontalPadding)
        .padding(.vertical, round(max(7, 9.5 * metrics.scale)))
    }

    private var localizedStatus: String {
        let lower = agent.status.lowercased()
        if agent.needsAttention { return "阻塞" }
        if agent.isWorking { return "运行中" }
        if lower == "done" { return "已完成" }
        if lower == "idle" || lower == "ready" { return "空闲" }
        return agent.status
    }

    private var statusDotColor: Color {
        if agent.needsAttention { return .orange }
        if agent.isWorking { return Color.accentColor }
        return theme.secondaryInk.opacity(0.45)
    }

    private var statusTextColor: Color {
        if agent.needsAttention { return .orange }
        if agent.isWorking { return Color.accentColor }
        return theme.secondaryInk
    }
}

enum GlobalAgentMarkdownAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

enum CachedMarkdownBlock: Identifiable, Equatable {
    case heading(id: Int, level: Int, rendered: AttributedString)
    case paragraph(id: Int, rendered: AttributedString)
    case bullet(id: Int, indent: Int, marker: String, isChecked: Bool?, rendered: AttributedString)
    case blockquote(id: Int, rendered: AttributedString)
    case table(id: Int, headers: [AttributedString], alignments: [GlobalAgentMarkdownAlignment], rows: [[AttributedString]])
    case code(id: Int, language: String, content: String)
    case rule(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _): return id
        case .paragraph(let id, _): return id
        case .bullet(let id, _, _, _, _): return id
        case .blockquote(let id, _): return id
        case .table(let id, _, _, _): return id
        case .code(let id, _, _): return id
        case .rule(let id): return id
        }
    }

    var isBullet: Bool {
        if case .bullet = self { return true }
        return false
    }
}

@MainActor
enum GlobalAgentMarkdownCache {
    private static var store: [String: [CachedMarkdownBlock]] = [:]
    private static var order: [String] = []
    private static let limit = 128

    static func blocks(for raw: String) -> [CachedMarkdownBlock] {
        if let hit = store[raw] { return hit }
        let parsed = parse(raw)
        if order.count >= limit, let evicted = order.first {
            order.removeFirst()
            store.removeValue(forKey: evicted)
        }
        store[raw] = parsed
        order.append(raw)
        return parsed
    }

    private static func attributedInline(_ raw: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
    }

    static func parse(_ raw: String) -> [CachedMarkdownBlock] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [CachedMarkdownBlock] = []
        var paraLines: [String] = []
        var nextID = 0

        func flushParagraph() {
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: nextID, rendered: attributedInline(joined)))
                nextID += 1
            }
            paraLines.removeAll()
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = trimmed.hasPrefix("```") ? "```" : "~~~"
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let cur = lines[i]
                    if cur.trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        i += 1
                        break
                    }
                    codeLines.append(cur)
                    i += 1
                }
                blocks.append(.code(id: nextID, language: lang, content: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            // 2. Blank line
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 3. ATX Heading (# .. ######)
            if let (level, headingText) = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: level, rendered: attributedInline(headingText)))
                nextID += 1
                i += 1
                continue
            }

            // 4. GFM Pipe Table (header row + delimiter row + 0+ body rows)
            if i + 1 < lines.count, let parsedTable = parseTable(lines: lines, startingAt: i) {
                flushParagraph()
                blocks.append(
                    .table(
                        id: nextID,
                        headers: parsedTable.headers,
                        alignments: parsedTable.alignments,
                        rows: parsedTable.rows
                    )
                )
                nextID += 1
                i = parsedTable.nextIndex
                continue
            }

            // 5. Horizontal Rule (---, ***, ___)
            if isHorizontalRule(trimmed) {
                flushParagraph()
                blocks.append(.rule(id: nextID))
                nextID += 1
                i += 1
                continue
            }

            // 6. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var inner = String(qt.dropFirst())
                    if inner.hasPrefix(" ") { inner.removeFirst() }
                    quoteLines.append(inner)
                    i += 1
                }
                let joinedQuote = quoteLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joinedQuote.isEmpty {
                    blocks.append(.blockquote(id: nextID, rendered: attributedInline(joinedQuote)))
                    nextID += 1
                }
                continue
            }

            // 7. Unordered list & GFM task list (- / * / +)
            let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
            let indent = min(3, leadingSpaces / 2)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                flushParagraph()
                let rest = String(trimmed.dropFirst(2))
                if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                    blocks.append(.bullet(id: nextID, indent: indent, marker: "", isChecked: true, rendered: attributedInline(String(rest.dropFirst(4)))))
                } else if rest.hasPrefix("[ ] ") {
                    blocks.append(.bullet(id: nextID, indent: indent, marker: "", isChecked: false, rendered: attributedInline(String(rest.dropFirst(4)))))
                } else {
                    blocks.append(.bullet(id: nextID, indent: indent, marker: indent == 0 ? "•" : "◦", isChecked: nil, rendered: attributedInline(rest)))
                }
                nextID += 1
                i += 1
                continue
            }

            // 8. Ordered list (1. )
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber),
               trimmed.index(after: dotIdx) < trimmed.endIndex,
               trimmed[trimmed.index(after: dotIdx)] == " " {
                flushParagraph()
                let num = String(trimmed[...dotIdx])
                let rest = String(trimmed[trimmed.index(dotIdx, offsetBy: 2)...])
                blocks.append(.bullet(id: nextID, indent: indent, marker: num, isChecked: nil, rendered: attributedInline(rest)))
                nextID += 1
                i += 1
                continue
            }

            paraLines.append(line)
            i += 1
        }

        flushParagraph()
        return blocks
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let afterHashes = trimmed.dropFirst(level)
        guard afterHashes.first == " " else { return nil }
        var text = afterHashes.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") {
            let without = text.dropLast()
            if without.isEmpty || without.last == " " || without.last == "#" {
                text = String(without).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func splitTableCells(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }

        var rawCells: [String] = []
        var current = ""
        var inCode = false
        var escaped = false

        for ch in trimmed {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" && !inCode {
                escaped = true
                continue
            }
            if ch == "`" {
                inCode.toggle()
                current.append(ch)
                continue
            }
            if ch == "|" && !inCode {
                rawCells.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if escaped { current.append("\\") }
        rawCells.append(current)

        let hadLeadingPipe = trimmed.hasPrefix("|")
        let hadTrailingPipe = trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|")
        if hadLeadingPipe && !rawCells.isEmpty { rawCells.removeFirst() }
        if hadTrailingPipe && !rawCells.isEmpty { rawCells.removeLast() }

        let cleaned = rawCells.map { $0.trimmingCharacters(in: .whitespaces) }
        if cleaned.isEmpty { return nil }
        if !hadLeadingPipe && !hadTrailingPipe && cleaned.count < 2 { return nil }
        return cleaned
    }

    private static func parseTableAlignments(_ line: String, expectedCount: Int) -> [GlobalAgentMarkdownAlignment]? {
        guard let cells = splitTableCells(line), cells.count == expectedCount else { return nil }
        var alignments: [GlobalAgentMarkdownAlignment] = []
        alignments.reserveCapacity(expectedCount)
        for cell in cells {
            guard !cell.isEmpty else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            var middle = cell[...]
            if startsColon { middle = middle.dropFirst() }
            if endsColon && !middle.isEmpty { middle = middle.dropLast() }
            guard !middle.isEmpty, middle.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func parseTable(
        lines: [String],
        startingAt startIndex: Int
    ) -> (headers: [AttributedString], alignments: [GlobalAgentMarkdownAlignment], rows: [[AttributedString]], nextIndex: Int)? {
        guard startIndex + 1 < lines.count,
              let headerCells = splitTableCells(lines[startIndex]),
              !headerCells.isEmpty,
              let alignments = parseTableAlignments(lines[startIndex + 1], expectedCount: headerCells.count) else {
            return nil
        }
        let colCount = headerCells.count
        let headers = headerCells.map { attributedInline($0) }
        var rows: [[AttributedString]] = []
        var j = startIndex + 2
        while j < lines.count {
            let trimmed = lines[j].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty
                || trimmed.hasPrefix("```")
                || trimmed.hasPrefix("~~~")
                || trimmed.hasPrefix(">")
                || parseHeading(trimmed) != nil
                || !trimmed.contains("|") {
                break
            }
            guard var rawRow = splitTableCells(lines[j]) else { break }
            if rawRow.count < colCount {
                rawRow.append(contentsOf: repeatElement("", count: colCount - rawRow.count))
            } else if rawRow.count > colCount {
                let overflow = rawRow[(colCount - 1)...].joined(separator: " | ")
                rawRow = Array(rawRow.prefix(colCount - 1)) + [overflow]
            }
            rows.append(rawRow.map { attributedInline($0) })
            j += 1
        }
        return (headers, alignments, rows, j)
    }
}

private struct GlobalAgentMarkdownView: View, Equatable {
    let text: String
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let isError: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text
            && lhs.theme.isDark == rhs.theme.isDark
            && lhs.metrics.scale == rhs.metrics.scale
            && lhs.isError == rhs.isError
    }

    var body: some View {
        let blocks = GlobalAgentMarkdownCache.blocks(for: text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, block in
                let prevWasBullet = idx > 0 && blocks[idx - 1].isBullet
                switch block {
                case .heading(_, let level, let rendered):
                    Text(rendered)
                        .font(.system(size: headingSize(level), weight: level <= 1 ? .bold : .semibold))
                        .foregroundStyle(isError ? .orange : (level >= 5 ? theme.secondaryInk : theme.primaryInk))
                        .lineSpacing(2.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, idx == 0 ? 0 : (level <= 2 ? 6 : 4))
                        .padding(.bottom, level <= 2 ? 1 : 0)

                case .paragraph(_, let rendered):
                    Text(rendered)
                        .font(.system(size: metrics.drawerBodyFontSize))
                        .foregroundStyle(isError ? .orange : theme.primaryInk)
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, prevWasBullet ? 4 : 0)

                case .bullet(_, let indent, let marker, let isChecked, let rendered):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let isChecked {
                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                .font(.system(size: max(10.5, metrics.drawerBodyFontSize - 1.5)))
                                .foregroundStyle(isChecked ? Color.accentColor : theme.secondaryInk)
                                .frame(minWidth: 12, alignment: .center)
                        } else {
                            Text(marker)
                                .font(.system(size: metrics.drawerBodyFontSize - 0.5, weight: .semibold))
                                .foregroundStyle(theme.secondaryInk)
                                .frame(minWidth: 10, alignment: .trailing)
                        }
                        Text(rendered)
                            .font(.system(size: metrics.drawerBodyFontSize))
                            .foregroundStyle(isError ? .orange : theme.primaryInk)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(3 + indent * 14))

                case .blockquote(_, let rendered):
                    HStack(alignment: .top, spacing: 9) {
                        RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                            .fill(theme.secondaryInk.opacity(0.38))
                            .frame(width: 2.5)
                        Text(rendered)
                            .font(.system(size: metrics.drawerBodyFontSize - 0.3))
                            .foregroundStyle(theme.secondaryInk)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)

                case .table(_, let headers, let alignments, let rows):
                    GlobalAgentMarkdownTableView(
                        headers: headers,
                        alignments: alignments,
                        rows: rows,
                        theme: theme,
                        metrics: metrics,
                        isError: isError
                    )
                    .padding(.vertical, 2)

                case .rule:
                    Rectangle()
                        .fill(theme.hairline)
                        .frame(height: 0.75)
                        .padding(.vertical, 3)

                case .code(_, let language, let content):
                    VStack(alignment: .leading, spacing: 4) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.system(size: max(9.5, metrics.drawerCaptionFontSize - 1), weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.secondaryInk)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(content)
                                .font(.system(size: max(10.5, metrics.drawerCaptionFontSize), design: .monospaced))
                                .foregroundStyle(theme.primaryInk)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.subtleChipFill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.hairline.opacity(0.65), lineWidth: 0.5)
                    )
                }
            }
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return metrics.drawerBodyFontSize + 3.5
        case 2: return metrics.drawerBodyFontSize + 2.0
        case 3: return metrics.drawerBodyFontSize + 0.8
        default: return metrics.drawerBodyFontSize
        }
    }
}

private struct GlobalAgentMarkdownTableView: View {
    let headers: [AttributedString]
    let alignments: [GlobalAgentMarkdownAlignment]
    let rows: [[AttributedString]]
    let theme: GlobalAgentHUDTheme
    let metrics: GlobalAgentHUDMetrics
    let isError: Bool

    private var cellPadH: CGFloat {
        headers.count >= 5 ? 7 : 9
    }

    private var availableWidth: CGFloat {
        max(180, floor(metrics.cardWidth - metrics.toolbarHorizontalPadding * 2))
    }

    private func computeColumnLayout(headerFontSize: CGFloat, bodyFontSize: CGFloat) -> (widths: [CGFloat], needsScroll: Bool) {
        let count = headers.count
        guard count > 0 else { return ([], false) }

        let minColWidth: CGFloat = count <= 4 ? 46 : (count == 5 ? 44 : 58)
        let naturalCap: CGFloat = count <= 2 ? 260 : (count == 3 ? 210 : (count == 4 ? 190 : 165))

        var natural = Array(repeating: minColWidth, count: count)
        for col in 0..<count {
            var best = estimateTextWidth(headers[col], fontSize: headerFontSize * 1.04) + cellPadH * 2 + 4
            for row in rows where col < row.count {
                let w = estimateTextWidth(row[col], fontSize: bodyFontSize) + cellPadH * 2 + 4
                if w > best { best = w }
            }
            natural[col] = max(minColWidth, min(naturalCap, ceil(best)))
        }

        let naturalSum = natural.reduce(0, +)
        // Fit up to 5-column tables natively in-flow (avoiding nested horizontal ScrollView wheel hijacking);
        // only enable horizontal scrolling for genuinely ultra-wide 6+ column tables.
        let shouldScroll = count >= 6 && naturalSum > availableWidth
        if shouldScroll {
            return (natural, true)
        }

        var fitted = natural
        if naturalSum < availableWidth {
            let extra = availableWidth - naturalSum
            let weights = natural.map { max(1, $0) }
            let weightSum = weights.reduce(0, +)
            for col in 0..<count {
                fitted[col] = floor(natural[col] + extra * (weights[col] / weightSum))
            }
        } else if naturalSum > availableWidth {
            let excess = naturalSum - availableWidth
            let flex = natural.map { max(0, $0 - minColWidth) }
            let flexSum = flex.reduce(0, +)
            if flexSum > 0 {
                for col in 0..<count {
                    let cut = min(flex[col], excess * (flex[col] / flexSum))
                    fitted[col] = floor(natural[col] - cut)
                }
            } else {
                let even = floor(availableWidth / CGFloat(count))
                fitted = Array(repeating: max(32, even), count: count)
            }
        }

        let currentSum = fitted.reduce(0, +)
        let delta = availableWidth - currentSum
        if abs(delta) >= 0.5, let widestIdx = fitted.indices.max(by: { fitted[$0] < fitted[$1] }) {
            fitted[widestIdx] = max(minColWidth, fitted[widestIdx] + delta)
        }
        return (fitted, false)
    }

    private func estimateTextWidth(_ attr: AttributedString, fontSize: CGFloat) -> CGFloat {
        var total: CGFloat = 0
        for scalar in String(attr.characters).unicodeScalars {
            if scalar.value <= 0x7E {
                total += fontSize * 0.62
            } else {
                total += fontSize * 1.06
            }
        }
        return total
    }

    var body: some View {
        let headerFontSize = max(10.5, metrics.drawerBodyFontSize - 1.0)
        let bodyFontSize = max(10.5, metrics.drawerBodyFontSize - 0.5)
        let layout = computeColumnLayout(headerFontSize: headerFontSize, bodyFontSize: bodyFontSize)
        let colWidths = layout.widths
        let totalWidth = colWidths.reduce(0, +)

        let tableView = VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(headers.indices, id: \.self) { col in
                    let align = col < alignments.count ? alignments[col] : .leading
                    let innerW = max(24, colWidths[col] - cellPadH * 2)
                    Text(headers[col])
                        .font(.system(size: headerFontSize, weight: .semibold))
                        .foregroundStyle(isError ? .orange : theme.primaryInk)
                        .multilineTextAlignment(align.textAlignment)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: innerW, alignment: align.frameAlignment)
                        .padding(.horizontal, cellPadH)
                        .padding(.vertical, 6.5)
                }
            }
            .frame(width: totalWidth, alignment: .leading)
            .background(theme.subtleChipFill)

            Rectangle()
                .fill(theme.hairline)
                .frame(width: totalWidth, height: 0.75)

            ForEach(rows.indices, id: \.self) { rowIdx in
                let row = rows[rowIdx]
                HStack(alignment: .top, spacing: 0) {
                    ForEach(headers.indices, id: \.self) { col in
                        let align = col < alignments.count ? alignments[col] : .leading
                        let innerW = max(24, colWidths[col] - cellPadH * 2)
                        let cell = col < row.count ? row[col] : AttributedString("")
                        Text(cell)
                            .font(.system(size: bodyFontSize))
                            .foregroundStyle(isError ? .orange : theme.primaryInk)
                            .multilineTextAlignment(align.textAlignment)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: innerW, alignment: align.frameAlignment)
                            .padding(.horizontal, cellPadH)
                            .padding(.vertical, 6.5)
                    }
                }
                .frame(width: totalWidth, alignment: .leading)
                .background(rowIdx % 2 == 1 ? theme.subtleChipFill.opacity(0.32) : Color.clear)

                if rowIdx + 1 < rows.count {
                    Rectangle()
                        .fill(theme.hairline.opacity(0.65))
                        .frame(width: totalWidth, height: 0.5)
                }
            }
        }
        .frame(width: totalWidth, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.hairline, lineWidth: 0.75)
        )
        .contextMenu {
            Button("复制表格 (Markdown)") {
                let headerLine = "| " + headers.map { String($0.characters) }.joined(separator: " | ") + " |"
                let sepLine = "| " + headers.map { _ in "---" }.joined(separator: " | ") + " |"
                let bodyLines = rows.map { row in
                    "| " + headers.indices.map { c in c < row.count ? String(row[c].characters) : "" }.joined(separator: " | ") + " |"
                }
                let md = ([headerLine, sepLine] + bodyLines).joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(md, forType: .string)
            }
        }

        if layout.needsScroll {
            ScrollView(.horizontal, showsIndicators: true) {
                tableView
            }
        } else {
            tableView
        }
    }
}

// MARK: - IME-Safe Composer with Native Placeholder (Vanishes Immediately on First Marked Keystroke)

final class GlobalAgentTextView: NSTextView {
    var imagePasteboard: NSPasteboard = .general
    var onSend: (() -> Void)?
    var onSteerSend: (() -> Void)?
    var onStop: (() -> Void)?
    var onEscape: (() -> Void)?
    var onAttachments: (([TerminalImageSource]) -> Void)?
    var activateAppOnInteraction: Bool = false
    var placeholderText: String = "" { didSet { if oldValue != placeholderText { needsDisplay = true } } }
    var placeholderColor: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }

    static let draggedAttachmentTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .string]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerAttachmentDragTypes()
    }

    override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        registerAttachmentDragTypes()
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerAttachmentDragTypes()
    }

    private func registerAttachmentDragTypes() {
        registerForDraggedTypes(registeredDraggedTypes + Self.draggedAttachmentTypes)
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff] + super.readablePasteboardTypes
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), MacChatAttachmentReader.hasImages(imagePasteboard) {
            return isEditable && onAttachments != nil
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        let sources = MacChatAttachmentReader.sources(from: imagePasteboard)
        if sources.isEmpty {
            super.paste(sender)
        } else {
            onAttachments?(sources)
        }
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let sources = MacChatAttachmentReader.sources(from: pboard)
        guard !sources.isEmpty else { return super.readSelection(from: pboard, type: type) }
        onAttachments?(sources)
        return true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        MacChatAttachmentReader.sources(from: sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        MacChatAttachmentReader.sources(from: sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let sources = MacChatAttachmentReader.sources(from: sender)
        guard !sources.isEmpty else { return super.performDragOperation(sender) }
        onAttachments?(sources)
        return true
    }

    /// Placeholder is drawn ONLY when both committed text AND IME marked composition text are empty.
    var shouldDrawPlaceholder: Bool {
        string.isEmpty && !hasMarkedText() && !placeholderText.isEmpty
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard shouldDrawPlaceholder else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 16),
            .foregroundColor: placeholderColor,
        ]
        let origin = textContainerOrigin
        let pad = textContainer?.lineFragmentPadding ?? 5
        let rect = NSRect(
            x: origin.x + pad,
            y: origin.y,
            width: max(0, bounds.width - origin.x - pad * 2),
            height: max(0, bounds.height - origin.y)
        )
        (placeholderText as NSString).draw(in: rect, withAttributes: attrs)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if activateAppOnInteraction {
            activateHostWindowIfNeeded()
        }
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        if activateAppOnInteraction {
            activateHostWindowIfNeeded()
        }
        return super.becomeFirstResponder()
    }

    private func activateHostWindowIfNeeded() {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if let win = window, !win.isKeyWindow {
            win.makeKey()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, !hasMarkedText() {
            onEscape?()
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if modifiers == .command, event.charactersIgnoringModifiers == ".", !hasMarkedText() {
            onStop?()
            return
        }
        let isReturn = [36, 76].contains(event.keyCode)
        guard isReturn, !hasMarkedText() else {
            super.keyDown(with: event)
            return
        }
        if modifiers.isEmpty {
            onSend?()
        } else if modifiers == .command {
            if let onSteerSend {
                onSteerSend()
            } else {
                onSend?()
            }
        } else {
            super.keyDown(with: event)
        }
    }
}

private struct GlobalAgentComposerView: NSViewRepresentable {
    @Binding var text: String
    let focusNonce: Int
    let fontSize: CGFloat
    let placeholder: String
    let placeholderColor: NSColor
    var activateAppOnInteraction: Bool = false
    var textContainerTopInset: CGFloat = 2
    var lineFragmentPadding: CGFloat? = nil
    let onSend: () -> Void
    let onSteerSend: () -> Void
    let onStop: () -> Void
    let onEscape: () -> Void
    let onAttachments: ([TerminalImageSource]) -> Void
    var onEndEditing: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let textView = GlobalAgentTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .systemFont(ofSize: fontSize, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 0, height: textContainerTopInset)
        if let lineFragmentPadding {
            textView.textContainer?.lineFragmentPadding = lineFragmentPadding
        }
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.activateAppOnInteraction = activateAppOnInteraction
        textView.placeholderText = placeholder
        textView.placeholderColor = placeholderColor
        textView.onSend = onSend
        textView.onSteerSend = onSteerSend
        textView.onStop = onStop
        textView.onEscape = onEscape
        textView.onAttachments = onAttachments

        scroll.documentView = textView
        context.coordinator.textView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.activateAppOnInteraction = activateAppOnInteraction
        textView.onSend = onSend
        textView.onSteerSend = onSteerSend
        textView.onStop = onStop
        textView.onEscape = onEscape
        textView.onAttachments = onAttachments
        textView.placeholderText = placeholder
        textView.placeholderColor = placeholderColor
        if textView.font?.pointSize != fontSize {
            textView.font = .systemFont(ofSize: fontSize, weight: .regular)
            textView.typingAttributes[.font] = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            textView.needsDisplay = true
        }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
            textView.needsDisplay = true
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            let shouldActivate = activateAppOnInteraction
            DispatchQueue.main.async {
                if shouldActivate {
                    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                    textView.window?.makeKey()
                }
                textView.window?.makeFirstResponder(textView)
                textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GlobalAgentComposerView
        weak var textView: GlobalAgentTextView?
        var lastFocusNonce: Int = -1

        init(parent: GlobalAgentComposerView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, !tv.hasMarkedText() else { return }
            if parent.text != tv.string {
                parent.text = tv.string
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.onEndEditing?()
        }
    }
}

// MARK: - Native macOS Vibrancy & Liquid Glass Surfaces

/// Native AppKit `NSVisualEffectView` wrapper providing real macOS frosted vibrancy.
struct MacVibrancyBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.material != material { view.material = material }
        if view.blendingMode != blendingMode { view.blendingMode = blendingMode }
        if view.state != .active { view.state = .active }
    }
}

/// Applies genuine macOS 26 Tahoe Liquid Glass (`.glassEffect`) with a native `NSVisualEffectView`
/// + specular Fresnel rim highlight fallback on macOS 13–15, paired with restrained two-layer
/// native elevation (tight contact shadow + airy ambient halo) that stays well inside the
/// transparent NSPanel shadow margins.
struct MacGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isDark: Bool
    let blendingMode: NSVisualEffectView.BlendingMode
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let contactColor = Color.black.opacity(isDark ? 0.24 : 0.05)
        let contactRadius = isDark
            ? GlobalAgentHUDMetrics.contactShadowRadiusDark
            : GlobalAgentHUDMetrics.contactShadowRadiusLight
        let contactY = isDark
            ? GlobalAgentHUDMetrics.contactShadowOffsetYDark
            : GlobalAgentHUDMetrics.contactShadowOffsetYLight
        let ambientColor = Color.black.opacity(isDark ? 0.24 : 0.065)
        let ambientRadius = isDark
            ? GlobalAgentHUDMetrics.ambientShadowRadiusDark
            : GlobalAgentHUDMetrics.ambientShadowRadiusLight
        let ambientY = isDark
            ? GlobalAgentHUDMetrics.ambientShadowOffsetYDark
            : GlobalAgentHUDMetrics.ambientShadowOffsetYLight
        let rimGradient = LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.18), Color.white.opacity(0.05)]
                : [Color.white.opacity(0.86), Color.black.opacity(0.07)],
            startPoint: .top,
            endPoint: .bottom
        )

        if #available(macOS 26.0, *) {
            if !isDark, blendingMode == .behindWindow, let tint {
                content
                    .background(shape.fill(tint))
                    .glassEffect(.regular, in: shape)
                    .overlay(shape.strokeBorder(rimGradient, lineWidth: 0.5))
                    .shadow(color: contactColor, radius: contactRadius, x: 0, y: contactY)
                    .shadow(color: ambientColor, radius: ambientRadius, x: 0, y: ambientY)
            } else {
                let glass: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
                content
                    .glassEffect(glass, in: shape)
                    .overlay(shape.strokeBorder(rimGradient, lineWidth: 0.5))
                    .shadow(color: contactColor, radius: contactRadius, x: 0, y: contactY)
                    .shadow(color: ambientColor, radius: ambientRadius, x: 0, y: ambientY)
            }
        } else {
            content
                .background(
                    ZStack {
                        MacVibrancyBackdrop(material: .hudWindow, blendingMode: blendingMode)
                        if let tint {
                            tint
                        } else {
                            Color(nsColor: .windowBackgroundColor).opacity(isDark ? 0.36 : 0.56)
                        }
                    }
                    .clipShape(shape)
                    .shadow(color: contactColor, radius: contactRadius, x: 0, y: contactY)
                    .shadow(color: ambientColor, radius: ambientRadius, x: 0, y: ambientY)
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [Color.white.opacity(0.22), Color.white.opacity(0.06)]
                                : [Color.white.opacity(0.88), Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
        }
    }
}

// MARK: - Menu Bar Popover Embedded Global Assistant Components

/// Isolated `✨` toolbar trigger observing only coarse drawer/unread signals so streaming deltas never
/// re-render the surrounding menu bar session list.
struct GlobalAgentHeaderToggleButton: View {
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    @ObservedObject var modeState: ControlCenterModeState
    let launchMode: GlobalAgentLaunchMode
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var isActive: Bool {
        modeState.mode == .globalChat
    }

    private var tooltip: String {
        if launchMode == .popover {
            return isActive ? "返回会话列表" : "在菜单栏打开全局对话"
        }
        let badge = GlobalHotKeyPreset.current.badge
        return badge.isEmpty ? "全局 Agent 对话" : "全局 Agent 对话（\(badge)）"
    }

    var body: some View {
        let accent = GlobalAgentHUDTheme(isDark: colorScheme == .dark).accentInk
        let showDot = !isActive && (drawerSignal.hasUnreadReply || drawerSignal.isStreaming || drawerSignal.hasBackgroundTaskRunning)
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isActive ? accent : (isHovered ? Color.primary : Color.primary.opacity(0.76)))
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                isActive
                                    ? accent.opacity(0.16)
                                    : Color.primary.opacity(isHovered ? (colorScheme == .dark ? 0.12 : 0.07) : 0)
                            )
                    )
                    .contentShape(Rectangle())
                if showDot {
                    Circle()
                        .fill(drawerSignal.hasUnreadReply ? accent : Color.green)
                        .frame(width: 5, height: 5)
                        .offset(x: -4, y: 5)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltip)
        .accessibilityLabel("全局 Agent 对话")
    }
}

/// Compact model picker button for the menu bar Popover chat header.
struct GlobalAgentCompactModelMenu: View {
    let runtime: GlobalAgentRuntime
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HUDModelPickerButton(
            runtime: runtime,
            theme: GlobalAgentHUDTheme(isDark: colorScheme == .dark),
            metrics: GlobalAgentHUDMetrics(scale: 0.74)
        )
    }
}

/// Live status caption for the menu bar Popover chat header (only visible while streaming or waiting).
struct GlobalAgentPopoverStatusCaption: View {
    @ObservedObject var runtime: GlobalAgentRuntime

    var body: some View {
        if let status = runtime.activeStatusText {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else if runtime.hasBackgroundTaskRunning {
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("后台等待中…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// Plain reference box so hidden-mode scroll tracking never triggers SwiftUI re-renders.
@MainActor
private final class PopoverChatScrollTracker {
    var needsScrollOnReveal = false
}

/// Zero-size bridge inside ScrollViewReader that observes mode switches without forcing
/// GlobalAgentPopoverChatPane to re-diff all message rows when toggling Sessions <-> Chat.
private struct PopoverChatRevealScrollBridge: View {
    @ObservedObject var modeState: ControlCenterModeState
    let runtime: GlobalAgentRuntime
    let tracker: PopoverChatScrollTracker
    let scrollToBottom: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: modeState.mode) { next in
                guard next == .globalChat else { return }
                runtime.markRepliesRead()
                if tracker.needsScrollOnReveal {
                    tracker.needsScrollOnReveal = false
                    scrollToBottom()
                }
            }
    }
}

/// Inline Global Assistant conversation stream tailored to the menu bar Popover's narrow width.
struct GlobalAgentPopoverChatPane: View {
    private static let bottomAnchorID = "popover-chat-bottom-anchor"
    private static let initialMessageWindow = 16

    @ObservedObject var runtime: GlobalAgentRuntime
    let modeState: ControlCenterModeState
    var bottomContentInset: CGFloat = 12
    let onSubmitPrompt: (String) -> Void
    let onPopOutToTerminal: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var scrollTracker = PopoverChatScrollTracker()
    @State private var showFullHistory = false

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }
    private var metrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: 0.72) }

    private var hiddenMessageCount: Int {
        showFullHistory ? 0 : max(0, runtime.messages.count - Self.initialMessageWindow)
    }

    private var visibleMessages: ArraySlice<GlobalAgentMessage> {
        if hiddenMessageCount > 0 {
            return runtime.messages.suffix(Self.initialMessageWindow)
        }
        return runtime.messages[...]
    }

    var body: some View {
        Group {
            if runtime.messages.isEmpty && runtime.lastError == nil && runtime.interactiveGatePrompt == nil {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    chatScrollView
                        .background(
                            PopoverChatRevealScrollBridge(
                                modeState: modeState,
                                runtime: runtime,
                                tracker: scrollTracker,
                                scrollToBottom: { scrollToBottom(proxy) }
                            )
                        )
                        .onAppear {
                            runtime.markRepliesRead()
                            if #available(macOS 15.0, *), runtime.messages.count >= 4 {
                                // defaultScrollAnchor(.bottom) already places the viewport at bottom on first layout.
                            } else {
                                scrollToBottom(proxy)
                            }
                        }
                        .onChange(of: runtime.messages.count) { _ in
                            if modeState.mode == .globalChat {
                                runtime.markRepliesRead()
                                scrollToBottom(proxy)
                            } else {
                                scrollTracker.needsScrollOnReveal = true
                            }
                        }
                        .onChange(of: runtime.messages.last?.text.count) { _ in
                            guard runtime.isStreaming else { return }
                            if modeState.mode == .globalChat {
                                scrollToBottom(proxy)
                            } else {
                                scrollTracker.needsScrollOnReveal = true
                            }
                        }
                        .onChange(of: runtime.messages.last?.toolSteps.count) { _ in
                            guard runtime.isStreaming else { return }
                            if modeState.mode == .globalChat {
                                scrollToBottom(proxy)
                            } else {
                                scrollTracker.needsScrollOnReveal = true
                            }
                        }
                }
            }
        }
        .onAppear {
            runtime.markRepliesRead()
            runtime.refreshEnvironmentIfNeeded()
        }
    }

    @ViewBuilder
    private var chatScrollView: some View {
        let base = ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                if let gate = runtime.interactiveGatePrompt {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "terminal")
                            .foregroundStyle(.orange)
                            .font(.system(size: 11))
                        Text(gate)
                            .font(.system(size: 11))
                            .foregroundStyle(theme.primaryInk)
                        Spacer(minLength: 4)
                        Button("打开终端", action: onPopOutToTerminal)
                            .buttonStyle(.borderless)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if let error = runtime.lastError, runtime.messages.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.system(size: 11))
                            .padding(.top, 2)
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(theme.primaryInk)
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if hiddenMessageCount > 0 {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            showFullHistory = true
                        } label: {
                            Text("查看更早的 \(hiddenMessageCount) 条消息")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.secondaryInk)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 2)
                }
                ForEach(visibleMessages) { message in
                    GlobalAgentMessageRow(
                        message: message,
                        activeStatusText: message.isStreaming ? runtime.activeStatusText : nil,
                        theme: theme,
                        metrics: metrics
                    )
                    .equatable()
                    .id(message.id)
                }
                Color.clear
                    .frame(height: max(1, bottomContentInset))
                    .id(Self.bottomAnchorID)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
        }
        if #available(macOS 15.0, *), runtime.messages.count >= 4 {
            base.defaultScrollAnchor(.bottom)
        } else {
            base
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("全局助手")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 6) {
                quickPrompt("总结全部 Agent 进度", prompt: "帮我汇总当前所有运行中 Agent 的进度、产出和待处理事项。")
                quickPrompt("检查阻塞或超时会话", prompt: "检查当前所有电脑中是否有卡住超时、报错或等待确认的会话，列出具体设备、pane 和原因。")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func quickPrompt(_ label: String, prompt: String) -> some View {
        Button {
            onSubmitPrompt(prompt)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                Text(label)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard !runtime.messages.isEmpty else { return }
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
    }
}

/// Isolated bottom-left Sessions <-> Global Chat toggle button so flipping modes never
/// invalidates the surrounding composer well or NSTextView.
private struct PopoverModeToggleButton: View {
    @ObservedObject var modeState: ControlCenterModeState
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    let accentInk: Color
    let onToggleChat: () -> Void

    private var isChatVisible: Bool {
        modeState.mode == .globalChat
    }

    var body: some View {
        Button(action: onToggleChat) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: isChatVisible ? "list.bullet" : "sparkles")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isChatVisible || drawerSignal.isStreaming ? accentInk : Color.primary.opacity(0.62))
                    .frame(width: 26, height: 24)
                if !isChatVisible && (drawerSignal.hasUnreadReply || drawerSignal.hasBackgroundTaskRunning) {
                    Circle()
                        .fill(drawerSignal.hasUnreadReply ? accentInk : Color.green)
                        .frame(width: 5, height: 5)
                        .offset(x: -2, y: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isChatVisible ? "返回会话列表" : "查看全局对话")
    }
}

/// Always-ready recessed composer well seamlessly integrated at the bottom of the menu bar Popover
/// (same-material neutral tint, clean split below the session list, zero bright floating card).
struct GlobalAgentPopoverComposerBar: View {
    let model: ControlCenterModel
    let runtime: GlobalAgentRuntime
    @ObservedObject var draftState: GlobalAgentDraftState
    @ObservedObject var drawerSignal: GlobalAgentDrawerSignal
    let modeState: ControlCenterModeState
    let onToggleChat: () -> Void
    let onSend: () -> Void
    let onSteerSend: () -> Void
    let onEditQueuedItem: (UUID) -> Void
    let onSteerQueuedItem: (UUID) -> Void
    let onEscape: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var theme: GlobalAgentHUDTheme { GlobalAgentHUDTheme(isDark: colorScheme == .dark) }
    private var compactMetrics: GlobalAgentHUDMetrics { GlobalAgentHUDMetrics(scale: 0.70) }

    private var composerHeight: CGFloat {
        let lineHeight: CGFloat = 18.5
        let newlineCount = draftState.text.filter { $0 == "\n" }.count
        let approxWrapped = max(1, Int(ceil(Double(max(1, draftState.text.count)) / 27.0)))
        let lines = min(5, max(1, max(newlineCount + 1, approxWrapped)))
        return max(24, CGFloat(lines) * lineHeight + 5)
    }

    private var placeholderText: String {
        if drawerSignal.isStreaming {
            return "Enter 排队 · ⌘Enter 插队"
        }
        if drawerSignal.hasBackgroundTaskRunning {
            return "后台等待结果，可继续发指令…"
        }
        return "问问全局助手…"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let isDark = colorScheme == .dark
        let rimGradient = LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.28), Color.white.opacity(0.10)]
                : [Color.white.opacity(0.92), Color.black.opacity(0.08)],
            startPoint: .top,
            endPoint: .bottom
        )
        VStack(alignment: .leading, spacing: 0) {
            HUDQueueStrip(
                queueState: runtime.queueState,
                theme: theme,
                metrics: compactMetrics,
                topCornerRadius: 14,
                onSteerItem: onSteerQueuedItem,
                onEditItem: onEditQueuedItem,
                onRemoveItem: { _ = runtime.removeQueuedItem(id: $0) },
                onResumeQueue: { runtime.resumeQueue(context: model.makeGlobalAgentTurnContext()) },
                onClearQueue: { runtime.clearQueue() },
                onQueueCountChange: { _ in }
            )

            HUDAttachmentStrip(
                draftState: draftState,
                theme: theme,
                metrics: compactMetrics,
                onPresenceChange: { _ in }
            )

            GlobalAgentComposerView(
                text: $draftState.text,
                focusNonce: draftState.focusNonce,
                fontSize: 13,
                placeholder: placeholderText,
                placeholderColor: isDark ? .secondaryLabelColor : theme.placeholderNSColor,
                activateAppOnInteraction: true,
                textContainerTopInset: 2,
                lineFragmentPadding: 2,
                onSend: onSend,
                onSteerSend: onSteerSend,
                onStop: { runtime.stop() },
                onEscape: onEscape,
                onAttachments: { sources in
                    stageAttachmentsIntoDraft(
                        sources,
                        draftState: draftState,
                        workspaceURL: runtime.attachmentsWorkspaceURL
                    )
                }
            )
            .frame(height: composerHeight)
            .padding(.horizontal, 11)
            .padding(.top, draftState.attachments.isEmpty ? 7 : 3)

            HStack(alignment: .center, spacing: 6) {
                PopoverModeToggleButton(
                    modeState: modeState,
                    drawerSignal: drawerSignal,
                    accentInk: theme.accentInk,
                    onToggleChat: onToggleChat
                )

                Spacer(minLength: 4)

                GlobalAgentCompactModelMenu(runtime: runtime)

                HUDSendStopButton(
                    runtime: runtime,
                    draftState: draftState,
                    theme: theme,
                    metrics: compactMetrics,
                    onSend: onSend
                )
            }
            .padding(.horizontal, 9)
            .padding(.top, 2)
            .padding(.bottom, 7)
        }
        .background {
            if isDark {
                shape
                    .fill(Color(red: 0.16, green: 0.175, blue: 0.21).opacity(0.68))
            } else if #available(macOS 26.0, *) {
                shape
                    .fill(Color.white.opacity(0.76))
                    .glassEffect(.regular, in: shape)
            } else {
                shape.fill(Color.white.opacity(0.78))
            }
        }
        .overlay(
            shape.strokeBorder(rimGradient, lineWidth: isDark ? 0.75 : 0.5)
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.18 : 0.06),
            radius: isDark ? 6 : 6,
            x: 0,
            y: 2
        )
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 10)
    }
}
