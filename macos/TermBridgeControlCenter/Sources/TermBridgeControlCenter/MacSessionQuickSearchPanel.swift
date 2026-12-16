import AppKit
import SwiftUI

/// Pure keyboard & selection state for the Cmd+Shift+P quick-search palette.
/// Tested directly without requiring a visible AppKit window.
@MainActor
final class SessionQuickSearchState: ObservableObject {
    @Published var query = "" {
        didSet {
            if query != oldValue {
                recomputeResults(resetSelection: true)
                scrollToTopToken &+= 1
            }
        }
    }
    @Published private(set) var results: [SessionSearchMatch] = []
    @Published var selectedID: String?
    @Published var hostTitle = "本机"
    @Published var focusNonce: Int = 0
    @Published var isSyncingCorpus = false
    /// Incremented ONLY when opening the panel or resetting/editing the query so the list snaps cleanly to top.
    @Published private(set) var scrollToTopToken: Int = 0
    /// Incremented ONLY on keyboard Up/Down navigation; hover selection must NEVER auto-scroll the list.
    @Published private(set) var scrollToSelectionToken: Int = 0
    private var index = SessionQuickSearchIndex(agents: [])
    private var hoverGuardOrigin: NSPoint?
    private var hoverUnlocked = true

    var selectedMatch: SessionSearchMatch? {
        if let selectedID, let hit = results.first(where: { $0.id == selectedID }) {
            return hit
        }
        return results.first
    }

    /// Suppresses initial `.onHover` firing when the panel opens directly underneath
    /// a stationary cursor until the pointer actually moves.
    func armHoverGuard(mouseLocation: NSPoint) {
        hoverGuardOrigin = mouseLocation
        hoverUnlocked = false
    }

    func shouldAcceptHover(currentMouseLocation: NSPoint) -> Bool {
        if hoverUnlocked { return true }
        guard let origin = hoverGuardOrigin else {
            hoverUnlocked = true
            return true
        }
        let distance = hypot(currentMouseLocation.x - origin.x, currentMouseLocation.y - origin.y)
        if distance >= 4.0 {
            hoverUnlocked = true
            return true
        }
        return false
    }

    func selectByHover(_ id: String) {
        guard selectedID != id else { return }
        selectedID = id
    }

    func reload(agents: [AgentRecord], herdrContents: [String: String], hostTitle: String, resetQuery: Bool = false) {
        self.hostTitle = hostTitle
        self.index = SessionQuickSearchIndex(agents: agents, herdrContents: herdrContents)
        if resetQuery {
            query = ""
            recomputeResults(resetSelection: true)
            scrollToTopToken &+= 1
        } else {
            recomputeResults(resetSelection: false)
        }
    }

    func updateCorpus(agents: [AgentRecord], herdrContents: [String: String], hostTitle: String) {
        self.hostTitle = hostTitle
        self.index = SessionQuickSearchIndex(agents: agents, herdrContents: herdrContents)
        recomputeResults(resetSelection: false)
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { selectedID = nil; return }
        let currentIdx = selectedID.flatMap { id in results.firstIndex(where: { $0.id == id }) } ?? 0
        let count = results.count
        let nextIdx = ((currentIdx + delta) % count + count) % count
        selectedID = results[nextIdx].id
        scrollToSelectionToken &+= 1
    }

    private func recomputeResults(resetSelection: Bool) {
        let next = index.search(query, limit: 40)
        results = next
        if resetSelection || selectedID == nil || !next.contains(where: { $0.id == selectedID }) {
            selectedID = next.first?.id
        }
    }
}

/// Borderless floating NSPanel for Cmd+Shift+P with key/IME focus and click-outside dismissal.
private final class QuickSearchFloatingPanel: NSPanel {
    var onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func performClose(_ sender: Any?) {
        onDismiss?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if (flags == .command && key == "w") || (flags == [.command, .shift] && key == "p") {
                onDismiss?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Manages the floating Cmd+Shift+P quick-search command palette anchored over TermBridge.
@MainActor
final class SessionQuickSearchPanelController: NSObject, NSWindowDelegate {
    private static let cardWidth: CGFloat = 600
    private static let shadowHorizontal: CGFloat = 56
    private static let shadowTop: CGFloat = 44
    private static let shadowBottom: CGFloat = 72
    private static let maxPanelContentHeight: CGFloat = 456

    let state = SessionQuickSearchState()
    private var panel: QuickSearchFloatingPanel?
    private weak var model: ControlCenterModel?
    private weak var previousKeyWindow: NSWindow?
    private var isDismissing = false

    init(model: ControlCenterModel) {
        self.model = model
        super.init()
    }

    var isVisible: Bool {
        panel?.isVisible == true && !isDismissing
    }

    func toggle() {
        if isVisible {
            dismiss(restorePreviousWindow: true)
        } else {
            present()
        }
    }

    func present() {
        guard let model else { return }
        let anchorWindow = resolveAnchorWindow()
        previousKeyWindow = anchorWindow

        let snapshot = model.quickSearchCorpus()
        state.armHoverGuard(mouseLocation: NSEvent.mouseLocation)
        state.reload(
            agents: snapshot.agents,
            herdrContents: snapshot.herdrContents,
            hostTitle: snapshot.hostTitle,
            resetQuery: true
        )
        model.refreshQuickSearchCorpusAsync()

        let panel = ensurePanel()
        let settings = MacTerminalAppearanceSettings.load()
        panel.appearance = settings.preset.windowAppearance
        position(panel, relativeTo: anchorWindow)

        isDismissing = false
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        if !reduceMotion, let layer = panel.contentView?.layer {
            let bounds = panel.contentView?.bounds ?? .zero
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            layer.transform = CATransform3DConcat(
                CATransform3DMakeScale(0.975, 0.975, 1),
                CATransform3DMakeTranslation(0, 8, 0)
            )
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        state.focusNonce &+= 1

        let duration: TimeInterval = reduceMotion ? 0.10 : 0.18
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            panel.animator().alphaValue = 1
            panel.contentView?.layer?.transform = CATransform3DIdentity
        }
    }

    func dismiss(restorePreviousWindow: Bool = false) {
        guard let panel, panel.isVisible, !isDismissing else { return }
        isDismissing = true
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration: TimeInterval = reduceMotion ? 0.08 : 0.12
        let targetRestore = restorePreviousWindow ? previousKeyWindow : nil

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
            if !reduceMotion {
                panel.contentView?.layer?.transform = CATransform3DConcat(
                    CATransform3DMakeScale(0.985, 0.985, 1),
                    CATransform3DMakeTranslation(0, 5, 0)
                )
            }
        }, completionHandler: { [weak self, weak panel, weak targetRestore] in
            Task { @MainActor in
                panel?.orderOut(nil)
                panel?.alphaValue = 1
                panel?.contentView?.layer?.transform = CATransform3DIdentity
                self?.isDismissing = false
                if let targetRestore, targetRestore.isVisible {
                    targetRestore.makeKeyAndOrderFront(nil)
                }
            }
        })
    }

    func windowDidResignKey(_ notification: Notification) {
        if isVisible {
            dismiss(restorePreviousWindow: false)
        }
    }

    func applyUpdatedCorpus(agents: [AgentRecord], herdrContents: [String: String], hostTitle: String) {
        state.updateCorpus(agents: agents, herdrContents: herdrContents, hostTitle: hostTitle)
    }

    func setCorpusSyncing(_ syncing: Bool) {
        state.isSyncingCorpus = syncing
    }

    private func confirmSelection(_ match: SessionSearchMatch? = nil) {
        guard let chosen = match ?? state.selectedMatch, let model else { return }
        dismiss(restorePreviousWindow: false)
        model.openFromQuickSearch(chosen.agent)
    }

    private func ensurePanel() -> QuickSearchFloatingPanel {
        if let panel { return panel }
        let totalWidth = Self.cardWidth + Self.shadowHorizontal * 2
        let totalHeight = Self.maxPanelContentHeight + Self.shadowTop + Self.shadowBottom
        let created = QuickSearchFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.becomesKeyOnlyIfNeeded = false
        created.level = .floating
        created.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.hidesOnDeactivate = true
        created.isReleasedWhenClosed = false
        created.delegate = self
        created.onDismiss = { [weak self] in self?.dismiss(restorePreviousWindow: true) }

        let rootView = SessionQuickSearchPaletteView(
            state: state,
            cardWidth: Self.cardWidth,
            shadowHorizontal: Self.shadowHorizontal,
            shadowTop: Self.shadowTop,
            shadowBottom: Self.shadowBottom,
            onSelect: { [weak self] match in self?.confirmSelection(match) },
            onDismiss: { [weak self] in self?.dismiss(restorePreviousWindow: true) }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.masksToBounds = false
        hosting.frame = NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
        created.contentView = hosting
        self.panel = created
        return created
    }

    private func resolveAnchorWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, key !== panel, key.isVisible, key.frame.width >= 320 {
            return key
        }
        return NSApp.orderedWindows.first { win in
            win !== panel && win.isVisible && win.frame.width >= 320 && !(win is QuickSearchFloatingPanel)
        }
    }

    private func position(_ panel: NSPanel, relativeTo anchor: NSWindow?) {
        let panelSize = panel.frame.size
        let screen = anchor?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let cardTopY: CGFloat
        let centerX: CGFloat
        if let anchor {
            centerX = anchor.frame.midX
            let topDrop = min(132, max(64, anchor.frame.height * 0.14))
            cardTopY = anchor.frame.maxY - topDrop
        } else {
            centerX = visible.midX
            cardTopY = visible.maxY - visible.height * 0.18
        }

        let desiredOriginX = round(centerX - panelSize.width / 2)
        let desiredCardTopY = cardTopY
        let desiredOriginY = round(desiredCardTopY + Self.shadowTop - panelSize.height)

        let minX = visible.minX - Self.shadowHorizontal + 12
        let maxX = visible.maxX + Self.shadowHorizontal - panelSize.width - 12
        let clampedX = min(max(desiredOriginX, minX), max(minX, maxX))

        let minY = visible.minY - Self.shadowBottom + 12
        let maxY = visible.maxY + Self.shadowTop - panelSize.height - 12
        let clampedY = min(max(desiredOriginY, minY), max(minY, maxY))

        panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
    }
}

struct SessionQuickSearchPaletteView: View {
    @ObservedObject var state: SessionQuickSearchState
    let cardWidth: CGFloat
    let shadowHorizontal: CGFloat
    let shadowTop: CGFloat
    let shadowBottom: CGFloat
    let onSelect: (SessionSearchMatch) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var lastHoverID: String?

    private var isDark: Bool { colorScheme == .dark }

    private var listHeight: CGFloat {
        guard !state.results.isEmpty else { return 76 }
        let visible = Array(state.results.prefix(8))
        let rowsHeight = visible.reduce(CGFloat(0)) { total, item in
            total + (item.snippet == nil ? 34 : 50)
        }
        let spacing = CGFloat(max(0, visible.count - 1)) * 2
        return min(364, max(46, rowsHeight + spacing + 12))
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }
            VStack(spacing: 0) {
                cardSurface
                    .frame(width: cardWidth)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, shadowHorizontal)
            .padding(.top, shadowTop)
            .padding(.bottom, shadowBottom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.clear)
    }

    private var cardSurface: some View {
        VStack(spacing: 0) {
            searchHeader
            hairlineDivider
            resultsBody
                .frame(height: listHeight)
            hairlineDivider
            footerBar
        }
        .modifier(
            MacGlassCardModifier(
                cornerRadius: 16,
                isDark: isDark,
                blendingMode: .behindWindow,
                tint: isDark
                    ? Color(red: 0.10, green: 0.115, blue: 0.145).opacity(0.66)
                    : Color(red: 0.96, green: 0.975, blue: 1.0).opacity(0.82)
            )
        )
    }

    private var searchHeader: some View {
        HStack(spacing: 11) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.primary.opacity(isDark ? 0.62 : 0.56))
                .frame(width: 18)

            QuickSearchInputField(
                text: $state.query,
                focusNonce: state.focusNonce,
                placeholder: "搜索对话标题或终端内容…",
                isDark: isDark,
                onMoveUp: { state.moveSelection(by: -1) },
                onMoveDown: { state.moveSelection(by: 1) },
                onSubmit: {
                    if let selected = state.selectedMatch { onSelect(selected) }
                },
                onEscape: onDismiss
            )
            .frame(height: 24)

            if !state.query.isEmpty {
                Button {
                    state.query = ""
                    state.focusNonce &+= 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.primary.opacity(isDark ? 0.56 : 0.48))
                }
                .buttonStyle(.plain)
                .help("清空搜索")
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    private var resultsBody: some View {
        Group {
            if state.results.isEmpty {
                VStack(spacing: 6) {
                    if state.isSyncingCorpus && !state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在索引终端内容…")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "当前没有活跃会话" : "未找到匹配的对话")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 2) {
                            ForEach(state.results) { match in
                                QuickSearchResultRow(
                                    match: match,
                                    isSelected: match.id == state.selectedMatch?.id,
                                    isDark: isDark
                                )
                                .id(match.id)
                                .contentShape(Rectangle())
                                .onTapGesture { onSelect(match) }
                                .onHover { hovering in
                                    guard hovering,
                                          lastHoverID != match.id,
                                          state.shouldAcceptHover(currentMouseLocation: NSEvent.mouseLocation)
                                    else { return }
                                    lastHoverID = match.id
                                    state.selectByHover(match.id)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: state.scrollToTopToken) { _ in
                        lastHoverID = nil
                        if let firstID = state.results.first?.id {
                            proxy.scrollTo(firstID, anchor: .top)
                        }
                    }
                    .onChange(of: state.scrollToSelectionToken) { _ in
                        guard let next = state.selectedID else { return }
                        withAnimation(.easeOut(duration: 0.08)) {
                            proxy.scrollTo(next, anchor: nil)
                        }
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Text(footerCountText)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Color.primary.opacity(isDark ? 0.72 : 0.66))
            Spacer()
            HStack(spacing: 12) {
                keyHint("↑↓", "选择")
                keyHint("↵", "打开")
                keyHint("Esc", "关闭")
            }
            .foregroundStyle(Color.primary.opacity(isDark ? 0.56 : 0.54))
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
    }

    private var footerCountText: String {
        let count = state.results.count
        let trimmed = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return state.isSyncingCorpus ? "\(state.hostTitle) · \(count) 个对话 · 索引中…" : "\(state.hostTitle) · \(count) 个对话"
        }
        return state.isSyncingCorpus ? "\(count) 个匹配 · 索引中…" : "\(count) 个匹配"
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            Text(label)
                .font(.system(size: 10.5))
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10))
            .frame(height: 0.5)
    }
}

private struct QuickSearchResultRow: View {
    let match: SessionSearchMatch
    let isSelected: Bool
    let isDark: Bool

    var body: some View {
        HStack(alignment: match.snippet == nil ? .center : .top, spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 6.5, height: 6.5)
                .padding(.top, match.snippet == nil ? 0 : 6)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(highlightedText(match.title, ranges: match.titleHighlights, isPrimary: true))
                        .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if !match.workspaceTitle.isEmpty {
                            Text(match.workspaceTitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.primary.opacity(isDark ? 0.68 : 0.62))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 160, alignment: .trailing)
                        }
                        if let agentLabel = distinctAgentLabel {
                            Text(agentLabel)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.primary.opacity(isDark ? 0.52 : 0.48))
                                .fixedSize()
                        }
                    }
                }

                if let snippet = match.snippet {
                    Text(highlightedText(snippet, ranges: match.snippetHighlights, isPrimary: false))
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, match.snippet == nil ? 8 : 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selectionFill)
        )
    }

    private var distinctAgentLabel: String? {
        guard let raw = match.agent.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if match.title.localizedCaseInsensitiveCompare(raw) == .orderedSame { return nil }
        return raw
    }

    private var statusColor: Color {
        if match.agent.needsAttention {
            return isDark ? Color(red: 1.0, green: 0.42, blue: 0.38) : Color(red: 0.88, green: 0.22, blue: 0.18)
        }
        if match.agent.isWorking {
            return isDark ? Color(red: 0.36, green: 0.68, blue: 1.0) : Color(red: 0.04, green: 0.45, blue: 0.96)
        }
        return Color.primary.opacity(isDark ? 0.36 : 0.30)
    }

    private var selectionFill: Color {
        guard isSelected else { return .clear }
        return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private func highlightedText(
        _ source: String,
        ranges: [Range<String.Index>],
        isPrimary: Bool
    ) -> AttributedString {
        var attributed = AttributedString(source)
        attributed.foregroundColor = isPrimary
            ? Color.primary
            : Color.primary.opacity(isDark ? 0.72 : 0.66)
        let highlightInk = isDark
            ? Color(red: 0.56, green: 0.80, blue: 1.0)
            : Color(red: 0.04, green: 0.35, blue: 0.86)
        let highlightBG = isDark
            ? Color(red: 0.25, green: 0.55, blue: 1.0).opacity(0.24)
            : Color(red: 0.05, green: 0.44, blue: 0.96).opacity(0.12)
        for range in ranges {
            guard let attrRange = Range(range, in: attributed) else { continue }
            attributed[attrRange].foregroundColor = highlightInk
            attributed[attrRange].backgroundColor = highlightBG
            attributed[attrRange].inlinePresentationIntent = .stronglyEmphasized
        }
        return attributed
    }
}

/// AppKit NSTextField wrapper that preserves Chinese IME composition while routing
/// Up/Down/Ctrl+P/Ctrl+N/Enter/Escape cleanly to the palette.
private struct QuickSearchInputField: NSViewRepresentable {
    @Binding var text: String
    let focusNonce: Int
    let placeholder: String
    let isDark: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16, weight: .regular)
        field.textColor = .labelColor
        applyPlaceholder(to: field)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingHead
        field.delegate = context.coordinator
        field.setAccessibilityLabel("快捷搜索会话")
        field.setAccessibilityIdentifier("quick-search-input")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        applyPlaceholder(to: field)
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
                }
            }
        }
    }

    private func applyPlaceholder(to field: NSTextField) {
        let color = NSColor.labelColor.withAlphaComponent(isDark ? 0.42 : 0.38)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: color,
            ]
        )
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickSearchInputField
        var lastFocusNonce: Int = -1

        init(parent: QuickSearchInputField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let next = field.stringValue
            if parent.text != next {
                parent.text = next
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Respect active IME composition (e.g. Chinese pinyin candidate window).
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertLineBreak(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}
