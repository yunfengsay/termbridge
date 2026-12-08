import AppKit
import SwiftUI

enum ControlCenterMode: Equatable {
    case sessions
    case globalChat
}

/// Isolated mode state so toggling between Sessions and Global Chat never invalidates
/// ControlCenterModel observers, the outer vibrancy shell, header, or composer NSTextView.
@MainActor
final class ControlCenterModeState: ObservableObject {
    @Published var mode: ControlCenterMode

    init(initialMode: ControlCenterMode = .sessions) {
        self.mode = initialMode
    }
}

struct ControlCenterView: View {
    let model: ControlCenterModel
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var previewModeState: ControlCenterModeState
    private let usesPreviewModeState: Bool
    let usesTranslucentBackdrop: Bool
    let onClosePopover: (() -> Void)?

    init(
        model: ControlCenterModel,
        initialMode: ControlCenterMode? = nil,
        usesTranslucentBackdrop: Bool = false,
        onClosePopover: (() -> Void)? = nil
    ) {
        self.model = model
        self.usesPreviewModeState = (initialMode != nil)
        _previewModeState = StateObject(wrappedValue: ControlCenterModeState(initialMode: initialMode ?? .sessions))
        self.usesTranslucentBackdrop = usesTranslucentBackdrop
        self.onClosePopover = onClosePopover
    }

    private var activeModeState: ControlCenterModeState {
        usesPreviewModeState ? previewModeState : model.popoverModeState
    }

    private func setMode(_ next: ControlCenterMode) {
        if activeModeState.mode != next {
            activeModeState.mode = next
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ControlCenterHeaderView(
                model: model,
                modeState: activeModeState,
                onSetMode: setMode,
                onClosePopover: onClosePopover
            )

            ControlCenterModePageHost(
                modeState: activeModeState,
                makePage: { mode in
                    switch mode {
                    case .sessions:
                        return AnyView(
                            ControlCenterSessionsPage(
                                model: model,
                                onClosePopover: onClosePopover
                            )
                        )
                    case .globalChat:
                        return AnyView(
                            ControlCenterGlobalChatPage(
                                model: model,
                                modeState: activeModeState,
                                onSetMode: setMode,
                                onClosePopover: onClosePopover
                            )
                        )
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.6)

            GlobalAgentPopoverComposerBar(
                model: model,
                runtime: model.globalAgent,
                draftState: model.globalAgentDraft,
                drawerSignal: model.globalAgent.drawerSignal,
                modeState: activeModeState,
                onToggleChat: {
                    let next: ControlCenterMode = (activeModeState.mode == .globalChat) ? .sessions : .globalChat
                    setMode(next)
                    if next == .globalChat {
                        model.globalAgent.markRepliesRead()
                    }
                },
                onSend: {
                    if model.sendGlobalAgentDraft() {
                        setMode(.globalChat)
                    }
                },
                onSteerSend: {
                    if model.steerGlobalAgentDraft() {
                        setMode(.globalChat)
                    }
                },
                onEditQueuedItem: { model.editQueuedGlobalAgentItem($0) },
                onSteerQueuedItem: {
                    model.steerQueuedGlobalAgentItem($0)
                    setMode(.globalChat)
                },
                onEscape: {
                    if activeModeState.mode == .globalChat {
                        setMode(.sessions)
                    } else if let onClosePopover {
                        onClosePopover()
                    } else {
                        NSApp.keyWindow?.orderOut(nil)
                    }
                }
            )
        }
        .frame(width: 410, height: 560)
        .background {
            if usesTranslucentBackdrop {
                // Keep state = .active vibrancy plus a luminous frosted veil so Light Mode never
                // turns murky gray over dark terminals/IDEs or when the panel is unfocused.
                ZStack {
                    MacVibrancyBackdrop(material: .popover, blendingMode: .behindWindow)
                    if colorScheme == .dark {
                        Color(red: 0.11, green: 0.12, blue: 0.14).opacity(0.42)
                    } else {
                        Color(red: 0.97, green: 0.98, blue: 0.995).opacity(0.78)
                    }
                }
                .ignoresSafeArea()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .overlay {
            if usesTranslucentBackdrop {
                RoundedRectangle(cornerRadius: MacMenuBarController.panelCornerRadius, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Persistent AppKit page switcher that keeps both Sessions and Global Chat NSHostingViews warm
/// after first visit so toggling modes is a < 3ms `isHidden` flip with preserved scroll positions.
private struct ControlCenterModePageHost: View {
    @ObservedObject var modeState: ControlCenterModeState
    let makePage: (ControlCenterMode) -> AnyView

    var body: some View {
        ControlCenterModePageRepresentable(selection: modeState.mode, makePage: makePage)
    }
}

private struct ControlCenterModePageRepresentable: NSViewRepresentable {
    let selection: ControlCenterMode
    let makePage: (ControlCenterMode) -> AnyView

    func makeNSView(context: Context) -> ControlCenterModePageContainer {
        let container = ControlCenterModePageContainer()
        container.show(selection, makePage: makePage)
        return container
    }

    func updateNSView(_ container: ControlCenterModePageContainer, context: Context) {
        container.show(selection, makePage: makePage)
    }
}

private final class ControlCenterModePageContainer: NSView {
    private var pages: [ControlCenterMode: NSHostingView<AnyView>] = [:]
    private var selected: ControlCenterMode?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func layout() {
        super.layout()
        if let selected, let active = pages[selected], active.frame != bounds {
            active.frame = bounds
        }
    }

    func show(_ selection: ControlCenterMode, makePage: (ControlCenterMode) -> AnyView) {
        if pages[selection] == nil {
            let host = NSHostingView(rootView: makePage(selection))
            // Sever intrinsic-size feedback between inner ScrollViews and the outer panel hosting view.
            host.sizingOptions = []
            host.wantsLayer = true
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

private struct ControlCenterHeaderView: View {
    let model: ControlCenterModel
    let modeState: ControlCenterModeState
    let onSetMode: (ControlCenterMode) -> Void
    let onClosePopover: (() -> Void)?

    @State private var showTopology = false
    @AppStorage(SessionWindowMode.defaultsKey) private var windowMode = SessionWindowMode.standalone.rawValue
    @AppStorage(GlobalAgentLaunchMode.defaultsKey) private var globalLaunchModeRaw = GlobalAgentLaunchMode.floating.rawValue

    private var globalLaunchMode: GlobalAgentLaunchMode {
        GlobalAgentLaunchMode(rawValue: globalLaunchModeRaw) ?? .floating
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text("TermBridge")
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                GlobalAgentHeaderToggleButton(
                    drawerSignal: model.globalAgent.drawerSignal,
                    modeState: modeState,
                    launchMode: globalLaunchMode,
                    action: handleGlobalAgentToolbarTap
                )
                Button { showTopology.toggle() } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless).help("连接拓扑").accessibilityLabel("连接拓扑")
                .popover(isPresented: $showTopology) { ConnectionTopologyView(model: model).padding(20).frame(width: 600) }
                Button(action: model.openDesktop) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }.buttonStyle(.borderless).help("打开当前 Host 的远程桌面")
                    .accessibilityLabel("远程桌面")
                Button(action: model.openProxyBrowser) {
                    Image(systemName: "safari")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }.buttonStyle(.borderless).help("打开当前 Host 的代理浏览器（⌘⇧B）")
                    .accessibilityLabel("代理浏览器")
                Button(action: newSession) {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("在当前 Host 新建 Agent 会话（⌘N）")
                .accessibilityLabel("新建对话")
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 13)
                    .padding(.horizontal, 2)
                Button {
                    if windowMode == SessionWindowMode.navigator.rawValue { model.showSessionNavigator() }
                    else { model.openAppWindow("sessions") }
                    onClosePopover?()
                } label: {
                    Image(systemName: windowMode == SessionWindowMode.navigator.rawValue ? "sidebar.left" : "macwindow")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help(windowMode == SessionWindowMode.navigator.rawValue ? "打开会话导航窗口" : "Open Sessions window")
                Button {
                    model.openAppWindow("connection-settings")
                    onClosePopover?()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }.buttonStyle(.borderless).help("连接设置")
                Button(action: model.refresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13.5))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func handleGlobalAgentToolbarTap() {
        switch globalLaunchMode {
        case .popover:
            let next: ControlCenterMode = (modeState.mode == .globalChat) ? .sessions : .globalChat
            onSetMode(next)
            if next == .globalChat {
                model.globalAgent.markRepliesRead()
            }
        case .floating:
            onClosePopover?()
            model.toggleGlobalAgent()
        }
    }

    private func newSession() {
        model.prepareNewSession()
        model.openAppWindow("new-session")
        onClosePopover?()
    }
}

private struct ControlCenterGlobalChatPage: View {
    let model: ControlCenterModel
    let modeState: ControlCenterModeState
    let onSetMode: (ControlCenterMode) -> Void
    let onClosePopover: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            globalChatSubheader
            Divider()
            GlobalAgentPopoverChatPane(
                runtime: model.globalAgent,
                modeState: modeState,
                bottomContentInset: 8,
                onSubmitPrompt: { prompt in
                    _ = model.submitGlobalAgentPrompt(prompt)
                },
                onPopOutToTerminal: {
                    model.popOutGlobalAgentToFloatingPanel(tab: .terminal)
                    onSetMode(.sessions)
                    onClosePopover?()
                }
            )
        }
    }

    private var globalChatSubheader: some View {
        HStack(spacing: 8) {
            Button {
                onSetMode(.sessions)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text("会话列表")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Color.primary.opacity(0.74))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回 Agent 会话列表")

            GlobalAgentPopoverStatusCaption(runtime: model.globalAgent)

            Spacer(minLength: 4)

            Button {
                model.globalAgent.newConversation()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.74))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("新对话")
            .accessibilityLabel("新对话")

            Button {
                model.popOutGlobalAgentToFloatingPanel(tab: .chat)
                onSetMode(.sessions)
                onClosePopover?()
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.74))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("弹出为独立悬浮窗")
            .accessibilityLabel("弹出为独立悬浮窗")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}

private struct ControlCenterSessionsPage: View {
    @ObservedObject var model: ControlCenterModel
    let onClosePopover: (() -> Void)?
    @State private var activeOnly = false

    private var visibleAgents: [AgentRecord] {
        activeOnly ? model.agents.filter { $0.needsAttention || $0.isWorking } : model.agents
    }

    private var activeCount: Int {
        model.agents.filter { $0.needsAttention || $0.isWorking }.count
    }

    private var attentionCount: Int {
        model.agents.filter(\.needsAttention).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hostTabs
            Divider()
            content
        }
    }

    private var hostTabs: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    hostTab("本机", id: nil, detail: "这台 Mac 的会话")
                    ForEach(model.profiles) { profile in
                        let idPart = profile.hostID.isEmpty ? "自动发现" : profile.hostID
                        hostTab(
                            MacConnectionCatalog.tabTitle(profile, in: model.profiles),
                            id: profile.id,
                            detail: "\(profile.originLabel) · \(profile.routeSummary) · \(idPart)"
                        )
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .padding(.vertical, 9)
            }
            Button {
                activeOnly.toggle()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: activeOnly ? "eye.fill" : "eye")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(activeOnly ? Color.accentColor : Color.primary.opacity(0.68))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                    if !activeOnly && activeCount > 0 {
                        Circle()
                            .fill(attentionCount > 0 ? Color.red : Color.blue)
                            .frame(width: 5, height: 5)
                            .offset(x: -4, y: 5)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(activeOnly ? "显示全部会话" : "仅看工作中或待处理会话")
            .accessibilityLabel(activeOnly ? "显示全部会话" : "仅看活跃会话")
            Button {
                model.openAppWindow("connection-settings")
                onClosePopover?()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("添加连接源")
            .padding(.trailing, 10)
        }
    }

    private func hostTab(_ name: String, id: UUID?, detail: String) -> some View {
        Button { model.selectProfile(id) } label: {
            Text(name).font(.system(size: 12, weight: model.activeProfileID == id ? .semibold : .regular))
                .lineLimit(1).padding(.horizontal, 12).padding(.vertical, 7)
                .background(model.activeProfileID == id ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.07))
                .clipShape(Capsule())
        }.buttonStyle(.plain).help(detail).accessibilityAddTraits(model.activeProfileID == id ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            VStack(alignment: .leading, spacing: 12) {
                RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.12)).frame(height: 52)
                RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.08)).frame(height: 52)
                RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.06)).frame(height: 52)
            }
            .padding(18)
            .frame(maxHeight: .infinity, alignment: .top)
        case .error(let message):
            errorState(message: message)
        case .ready where model.agents.isEmpty:
            emptyState(icon: "bubble.left.and.bubble.right", title: "还没有会话",
                       detail: nil, canCreate: true)
        case .ready where visibleAgents.isEmpty:
            VStack(alignment: .leading, spacing: 10) {
                Text("当前没有运行中或待处理的会话")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                Button("显示全部") { activeOnly = false }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .ready:
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleAgents) { agent in
                        AgentRow(agent: agent, open: { model.open(agent) }, copy: { model.copySessionId(agent) })
                        Divider().padding(.leading, 44)
                    }
                }
            }
        }
    }

    private func newSession() {
        model.prepareNewSession()
        model.openAppWindow("new-session")
        onClosePopover?()
    }

    private func errorState(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(message).font(.system(size: 15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if model.canClearHostIDAndRediscover {
                HStack(spacing: 8) {
                    Button("清空 ID 并自动发现") {
                        _ = try? model.clearActiveHostIDAndRediscover()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("clear-host-id-rediscover")
                    Button("连接设置") {
                        model.openAppWindow("connection-settings")
                        onClosePopover?()
                    }
                }
                .padding(.top, 4)
            } else if model.localOnlyRelayNotice {
                Button("切换到本机") {
                    model.selectProfile(nil)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            } else if model.activeProfileID == nil {
                Text("Start tb host to restore live Agent status.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            } else {
                Button("打开连接设置") {
                    model.openAppWindow("connection-settings")
                    onClosePopover?()
                }
                .padding(.top, 4)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func emptyState(icon: String, title: String, detail: String?, canCreate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Color.accentColor.opacity(0.75))
            Text(title).font(.system(size: 16, weight: .semibold))
            if let detail, !detail.isEmpty {
                Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if canCreate {
                Button("新建对话", action: newSession).buttonStyle(.borderedProminent).padding(.top, 6)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct AgentRow: View {
    let agent: AgentRecord
    let open: () -> Void
    let copy: () -> Void

    private var primaryTitle: String {
        agent.blockedActionTitle ?? agent.displayName
    }

    private var statusTagText: String {
        agent.blockedKindLabel ?? agent.status.uppercased()
    }

    private var secondarySummary: String {
        if agent.blockedActionTitle != nil {
            let liveContext = agent.preview?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let liveContext, !liveContext.isEmpty, liveContext != agent.blockedActionTitle {
                return "\(agent.displayName) · \(liveContext)"
            }
            if let path = agent.compactPath {
                return "\(agent.displayName) · \(path)"
            }
            return agent.displayName
        }
        return agent.summary
    }

    private var agentRuntimeTag: String? {
        guard let raw = agent.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.caseInsensitiveCompare(primaryTitle) == .orderedSame { return nil }
        return raw
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 11) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 8, height: 8)
                        .padding(.top, 7)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(primaryTitle)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            if let runtime = agentRuntimeTag {
                                Text(runtime)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            Text(statusTagText)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(statusTextColor)
                                .fixedSize()
                            Spacer(minLength: 4)
                            if let pct = agent.clampedProgress {
                                Text("\(pct)%")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        if let pct = agent.clampedProgress {
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.08))
                                    Capsule()
                                        .fill(agent.needsAttention ? Color.red : Color.blue)
                                        .frame(width: max(2, proxy.size.width * CGFloat(pct) / 100.0))
                                }
                            }
                            .frame(height: 2)
                        }
                        Text(secondarySummary)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Terminal")
            // A persistent Menu installs an NSPopUpButton whose item updates
            // can invalidate lazy row layout again on macOS 26. Keep both
            // actions as independent buttons, with no popup adaptor in the list.
            Button(action: copy) {
                Image(systemName: "doc.on.doc")
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.plain)
            .help("Copy session ID")
            .accessibilityLabel("Copy session ID")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusDotColor: Color {
        if agent.needsAttention { return .red }
        if agent.isWorking { return .blue }
        if agent.status.lowercased() == "done" { return .secondary.opacity(0.45) }
        return .secondary.opacity(0.35)
    }

    private var statusTextColor: Color {
        if agent.needsAttention { return .red }
        if agent.isWorking { return .blue }
        return .secondary
    }
}
