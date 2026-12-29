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
    let isStandaloneWindow: Bool
    let onClosePopover: (() -> Void)?

    init(
        model: ControlCenterModel,
        initialMode: ControlCenterMode? = nil,
        usesTranslucentBackdrop: Bool = true,
        isStandaloneWindow: Bool = false,
        onClosePopover: (() -> Void)? = nil
    ) {
        self.model = model
        self.usesPreviewModeState = (initialMode != nil)
        _previewModeState = StateObject(wrappedValue: ControlCenterModeState(initialMode: initialMode ?? .sessions))
        self.usesTranslucentBackdrop = usesTranslucentBackdrop
        self.isStandaloneWindow = isStandaloneWindow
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
                isStandaloneWindow: isStandaloneWindow,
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
        .frame(width: 410)
        .frame(minHeight: 560, idealHeight: 560, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: isStandaloneWindow ? .top : [])
        .background {
            if usesTranslucentBackdrop {
                ControlCenterGlassBackdrop(isDark: colorScheme == .dark)
                    .ignoresSafeArea()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .overlay {
            if usesTranslucentBackdrop && !isStandaloneWindow {
                RoundedRectangle(cornerRadius: MacMenuBarController.panelCornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.20), Color.white.opacity(0.06)]
                                : [Color.white.opacity(0.92), Color.black.opacity(0.10)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Luminous Liquid Glass backdrop shared by the standalone Control Center window and menu bar popover.
private struct ControlCenterGlassBackdrop: View {
    let isDark: Bool

    var body: some View {
        ZStack {
            MacVibrancyBackdrop(
                material: isDark ? .hudWindow : .popover,
                blendingMode: .behindWindow
            )
            if isDark {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.09, blue: 0.115).opacity(0.52),
                        Color(red: 0.05, green: 0.06, blue: 0.085).opacity(0.62),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.64),
                        Color(red: 0.96, green: 0.975, blue: 0.995).opacity(0.54),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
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
    let isStandaloneWindow: Bool
    let onSetMode: (ControlCenterMode) -> Void
    let onClosePopover: (() -> Void)?

    @State private var showTopology = false
    @State private var showMoreMenu = false
    @AppStorage(SessionWindowMode.defaultsKey) private var windowMode = SessionWindowMode.standalone.rawValue
    @AppStorage(GlobalAgentLaunchMode.defaultsKey) private var globalLaunchModeRaw = GlobalAgentLaunchMode.floating.rawValue

    private var globalLaunchMode: GlobalAgentLaunchMode {
        GlobalAgentLaunchMode(rawValue: globalLaunchModeRaw) ?? .floating
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text("TermBridge")
                .font(.system(size: isStandaloneWindow ? 14.5 : 16, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                GlobalAgentHeaderToggleButton(
                    drawerSignal: model.globalAgent.drawerSignal,
                    modeState: modeState,
                    launchMode: globalLaunchMode,
                    action: handleGlobalAgentToolbarTap
                )
                HeaderGlassIconButton(
                    systemName: "display",
                    help: "打开当前 Host 的远程桌面",
                    accessibilityLabel: "远程桌面",
                    action: model.openDesktop
                )
                HeaderGlassIconButton(
                    systemName: "safari",
                    help: "打开当前 Host 的代理浏览器（⌘⇧B）",
                    accessibilityLabel: "代理浏览器",
                    action: model.openProxyBrowser
                )
                HeaderGlassIconButton(
                    systemName: "plus.bubble",
                    help: "在当前 Host 新建 Agent 会话（⌘N）",
                    accessibilityLabel: "新建对话",
                    action: newSession
                )
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1, height: 12)
                    .padding(.horizontal, 3)
                HeaderGlassIconButton(
                    systemName: windowMode == SessionWindowMode.navigator.rawValue ? "sidebar.left" : "macwindow",
                    help: windowMode == SessionWindowMode.navigator.rawValue ? "打开会话导航窗口" : "打开独立会话窗口",
                    accessibilityLabel: "会话窗口"
                ) {
                    if windowMode == SessionWindowMode.navigator.rawValue { model.showSessionNavigator() }
                    else { model.openAppWindow("sessions") }
                    onClosePopover?()
                }
                HeaderGlassIconButton(
                    systemName: "gearshape",
                    help: "连接设置",
                    accessibilityLabel: "连接设置"
                ) {
                    model.openAppWindow("connection-settings")
                    onClosePopover?()
                }
                HeaderGlassIconButton(
                    systemName: "ellipsis",
                    help: "更多操作（连接拓扑 / 刷新）",
                    accessibilityLabel: "更多操作"
                ) {
                    showMoreMenu.toggle()
                }
                .popover(isPresented: $showMoreMenu, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Button {
                            showMoreMenu = false
                            DispatchQueue.main.async { showTopology = true }
                        } label: {
                            Label("连接拓扑", systemImage: "point.3.connected.trianglepath.dotted")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            showMoreMenu = false
                            model.refresh()
                        } label: {
                            Label("刷新会话列表", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .font(.system(size: 12.5))
                    .padding(6)
                    .frame(width: 156)
                }
                .popover(isPresented: $showTopology, arrowEdge: .bottom) {
                    ConnectionTopologyView(model: model).padding(20).frame(width: 600)
                }
            }
        }
        .padding(.leading, isStandaloneWindow ? 76 : 14)
        .padding(.trailing, 12)
        .padding(.top, isStandaloneWindow ? 4 : 12)
        .padding(.bottom, isStandaloneWindow ? 6 : 8)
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

private struct HeaderGlassIconButton: View {
    let systemName: String
    let help: String
    let accessibilityLabel: String
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isHovered ? Color.primary : Color.primary.opacity(0.76))
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(isHovered ? (colorScheme == .dark ? 0.12 : 0.07) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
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

private struct ControlCenterProjectSection: Identifiable {
    let id: String
    let title: String
    let project: ProjectRecord?
    let agents: [AgentRecord]
    var attentionCount: Int { agents.filter(\.needsAttention).count }
    var workingCount: Int { agents.filter(\.isWorking).count }
}

private struct ControlCenterSessionsPage: View {
    @ObservedObject var model: ControlCenterModel
    let onClosePopover: (() -> Void)?
    @State private var activeOnly = false
    @AppStorage("controlCenter.groupByProject") private var groupByProject = true
    @AppStorage("controlCenter.collapsedProjects") private var collapsedProjectsRaw = ""
    @State private var showNewProjectPopover = false
    @State private var newProjectDraft = MacProjectDraft()

    private var visibleAgents: [AgentRecord] {
        activeOnly ? model.agents.filter { $0.needsAttention || $0.isWorking } : model.agents
    }

    private var activeProjects: [ProjectRecord] {
        model.projects.filter { !$0.archived }
    }

    private var showsGroupedLayout: Bool {
        groupByProject && !activeProjects.isEmpty
    }

    private var assignment: MacProjectAssignmentResult {
        ProjectRecord.assignAgents(projects: activeProjects, agents: visibleAgents)
    }

    private var fullAssignment: MacProjectAssignmentResult {
        ProjectRecord.assignAgents(projects: activeProjects, agents: model.agents)
    }

    private var groupedSections: [ControlCenterProjectSection] {
        let map = assignment
        let ordered = ProjectRecord.sortedForDisplay(activeProjects, assigned: map.byProjectID)
        var sections: [ControlCenterProjectSection] = []
        for project in ordered {
            let members = AgentRecord.prioritized(map.byProjectID[project.id] ?? [])
            if members.isEmpty && activeOnly { continue }
            sections.append(ControlCenterProjectSection(
                id: project.id,
                title: project.name,
                project: project,
                agents: members
            ))
        }
        let unassigned = AgentRecord.prioritized(map.unassigned)
        if !unassigned.isEmpty {
            sections.append(ControlCenterProjectSection(
                id: "__unassigned__",
                title: SessionDirectory.unassignedProjectGroupTitle,
                project: nil,
                agents: unassigned
            ))
        }
        return sections
    }

    private var collapsedSectionIDs: Set<String> {
        Set(collapsedProjectsRaw.split(separator: ",").map(String.init))
    }

    private func isCollapsed(_ sectionID: String) -> Bool {
        collapsedSectionIDs.contains(sectionID)
    }

    private func toggleCollapsed(_ sectionID: String) {
        var ids = collapsedSectionIDs
        if ids.contains(sectionID) { ids.remove(sectionID) }
        else { ids.insert(sectionID) }
        collapsedProjectsRaw = ids.sorted().joined(separator: ",")
    }

    private var activeCount: Int {
        model.agents.filter { $0.needsAttention || $0.isWorking }.count
    }

    private var attentionCount: Int {
        model.agents.filter(\.needsAttention).count
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hostTabs
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                .frame(height: 0.5)
                .padding(.horizontal, 14)
            content
            if model.activeProfileID == nil && model.quotaState.hasAnyData {
                Rectangle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                    .frame(height: 0.5)
                    .padding(.horizontal, 14)
                MacQuotaStripView(
                    state: model.quotaState,
                    onRefresh: { model.refreshQuotaNow() },
                    horizontalPadding: 16
                )
            }
        }
    }

    private var hostTabs: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    HostTabCapsule(
                        name: "本机",
                        selected: model.activeProfileID == nil,
                        detail: "这台 Mac 的会话"
                    ) { model.selectProfile(nil) }
                    ForEach(model.profiles) { profile in
                        let idPart = profile.hostID.isEmpty ? "自动发现" : profile.hostID
                        HostTabCapsule(
                            name: MacConnectionCatalog.tabTitle(profile, in: model.profiles),
                            selected: model.activeProfileID == profile.id,
                            detail: "\(profile.originLabel) · \(profile.routeSummary) · \(idPart)"
                        ) { model.selectProfile(profile.id) }
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 28)
                .padding(.vertical, 7)
            }
            .mask(
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 28)
                }
            )
            if !activeProjects.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        groupByProject.toggle()
                    }
                } label: {
                    Image(systemName: groupByProject ? "rectangle.3.group" : "list.bullet")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(groupByProject ? Color.accentColor : Color.primary.opacity(0.68))
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(groupByProject ? Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(groupByProject ? "切换为平铺列表" : "按项目分组显示")
                .accessibilityLabel(groupByProject ? "切换为平铺列表" : "按项目分组显示")
            }
            Button {
                model.loadProjectSuggestions()
                newProjectDraft = MacProjectDraft()
                showNewProjectPopover = true
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(showNewProjectPopover ? Color.accentColor : Color.primary.opacity(0.68))
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(showNewProjectPopover ? Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("新建分组")
            .accessibilityLabel("新建分组")
            .popover(isPresented: $showNewProjectPopover, arrowEdge: .bottom) {
                MacProjectEditorPopover(
                    draft: newProjectDraft,
                    isLocalHost: model.activeProfileID == nil,
                    availableAgents: model.agents,
                    availableDirectories: model.availableProjectDirectories,
                    availableWorkspaces: model.availableProjectWorkspaces,
                    onSave: { model.saveProject($0) },
                    onDismiss: { showNewProjectPopover = false }
                )
            }
            Button {
                activeOnly.toggle()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: activeOnly ? "eye.fill" : "eye")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(activeOnly ? Color.accentColor : Color.primary.opacity(0.68))
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(activeOnly ? Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12) : Color.clear)
                        )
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
            HeaderGlassIconButton(
                systemName: "plus",
                help: "添加连接源",
                accessibilityLabel: "添加连接源"
            ) {
                model.openAppWindow("connection-settings")
                onClosePopover?()
            }
            .padding(.trailing, 10)
        }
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
                LazyVStack(spacing: 1) {
                    if showsGroupedLayout {
                        let owners = fullAssignment.ownerBySessionID
                        ForEach(Array(groupedSections.enumerated()), id: \.element.id) { sectionIdx, section in
                            let collapsed = isCollapsed(section.id)
                            ProjectGroupSectionHeader(
                                section: section,
                                isCollapsed: collapsed,
                                model: model,
                                onToggle: {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        toggleCollapsed(section.id)
                                    }
                                },
                                onNewSession: { cwd in
                                    model.prepareNewSession(initialDirectory: cwd)
                                    model.openAppWindow("new-session")
                                    onClosePopover?()
                                }
                            )
                            .padding(.top, sectionIdx == 0 ? 2 : 8)

                            if !collapsed {
                                ForEach(Array(section.agents.enumerated()), id: \.element.id) { index, agent in
                                    AgentRow(
                                        agent: agent,
                                        indented: true,
                                        projects: activeProjects,
                                        currentProjectID: owners[agent.sessionId],
                                        open: { model.open(agent) },
                                        copy: { model.copySessionId(agent) },
                                        onMoveToProject: { model.moveSession(agent.sessionId, toProjectID: $0) },
                                        onCreateProjectWithSession: {
                                            model.loadProjectSuggestions()
                                            newProjectDraft = MacProjectDraft(
                                                name: agent.workspace ?? agent.displayName,
                                                cwd: agent.compactPath ?? "",
                                                workspace: agent.workspace ?? "",
                                                sessionIds: [agent.sessionId]
                                            )
                                            showNewProjectPopover = true
                                        }
                                    )
                                    if index + 1 < section.agents.count {
                                        Rectangle()
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.04))
                                            .frame(height: 0.5)
                                            .padding(.leading, 42)
                                            .padding(.trailing, 16)
                                    }
                                }
                            }
                        }
                    } else {
                        let owners = fullAssignment.ownerBySessionID
                        ForEach(Array(visibleAgents.enumerated()), id: \.element.id) { index, agent in
                            AgentRow(
                                agent: agent,
                                indented: false,
                                projects: activeProjects,
                                currentProjectID: owners[agent.sessionId],
                                open: { model.open(agent) },
                                copy: { model.copySessionId(agent) },
                                onMoveToProject: { model.moveSession(agent.sessionId, toProjectID: $0) },
                                onCreateProjectWithSession: {
                                    model.loadProjectSuggestions()
                                    newProjectDraft = MacProjectDraft(
                                        name: agent.workspace ?? agent.displayName,
                                        cwd: agent.compactPath ?? "",
                                        workspace: agent.workspace ?? "",
                                        sessionIds: [agent.sessionId]
                                    )
                                    showNewProjectPopover = true
                                }
                            )
                            if index + 1 < visibleAgents.count {
                                Rectangle()
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045))
                                    .frame(height: 0.5)
                                    .padding(.leading, 34)
                                    .padding(.trailing, 16)
                            }
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            .mask(
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 20)
                }
            )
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

private struct HostTabCapsule: View {
    let name: String
    let selected: Bool
    let detail: String
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(name)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(
                    selected
                        ? Color.primary
                        : Color.primary.opacity(isHovered ? 0.85 : 0.62)
                )
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background { pillBackground }
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var pillBackground: some View {
        let isDark = colorScheme == .dark
        if selected {
            if #available(macOS 26.0, *) {
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.84))
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.07),
                            lineWidth: 0.5
                        )
                    )
                    .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.06), radius: 3, x: 0, y: 1)
            } else {
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.16) : Color.white.opacity(0.88))
                    .overlay(
                        Capsule().strokeBorder(
                            isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.08),
                            lineWidth: 0.5
                        )
                    )
                    .shadow(color: Color.black.opacity(isDark ? 0.20 : 0.06), radius: 3, x: 0, y: 1)
            }
        } else if isHovered {
            Capsule().fill(Color.primary.opacity(isDark ? 0.09 : 0.055))
        } else {
            Color.clear
        }
    }
}

/// Borderless, typographic macOS section header for one project group in the Control Center list.
/// Hover reveals quick `+` (new session in project cwd) and `⋯` (anchored edit/pin/delete popover).
private struct ProjectGroupSectionHeader: View {
    let section: ControlCenterProjectSection
    let isCollapsed: Bool
    let model: ControlCenterModel
    let onToggle: () -> Void
    let onNewSession: (String?) -> Void

    @State private var isHovered = false
    @State private var showEditPopover = false
    @Environment(\.colorScheme) private var colorScheme

    private var iconName: String {
        if let project = section.project {
            return ProjectRecord.sfSymbolName(for: project.icon)
        }
        return "tray"
    }

    private var iconColor: Color {
        if let project = section.project {
            return MacProjectAccentPalette.color(for: project.color, scheme: colorScheme)
        }
        return Color.secondary.opacity(0.75)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary.opacity(0.65))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .frame(width: 10)
                    Image(systemName: iconName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(iconColor)
                        .frame(width: 14)
                    Text(section.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.80))
                        .lineLimit(1)
                    if isCollapsed || section.agents.isEmpty {
                        Text("\(section.agents.count)")
                            .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary.opacity(0.60))
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ZStack(alignment: .trailing) {
                HStack(spacing: 5) {
                    if section.attentionCount > 0 {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(colorScheme == .dark ? Color(red: 1.0, green: 0.45, blue: 0.42) : .red)
                                .frame(width: 5, height: 5)
                            Text("\(section.attentionCount)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(colorScheme == .dark ? Color(red: 1.0, green: 0.50, blue: 0.46) : .red)
                        }
                    } else if section.workingCount > 0 {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(colorScheme == .dark ? Color(red: 0.42, green: 0.74, blue: 1.0) : .blue)
                                .frame(width: 5, height: 5)
                            Text("\(section.workingCount)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(colorScheme == .dark ? Color(red: 0.48, green: 0.78, blue: 1.0) : Color.accentColor)
                        }
                    }
                }
                .opacity(isHovered && section.project != nil ? 0 : 1)

                if let project = section.project {
                    HStack(spacing: 2) {
                        Button {
                            onNewSession(project.cwd)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("在「\(project.name)」新建对话")

                        Button {
                            model.loadProjectSuggestions()
                            showEditPopover = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("编辑「\(project.name)」分组")
                        .popover(isPresented: $showEditPopover, arrowEdge: .bottom) {
                            MacProjectEditorPopover(
                                draft: MacProjectDraft(project: project),
                                isLocalHost: model.activeProfileID == nil,
                                availableAgents: model.agents,
                                availableDirectories: model.availableProjectDirectories,
                                availableWorkspaces: model.availableProjectWorkspaces,
                                onSave: { model.saveProject($0) },
                                onDelete: { model.deleteProject(id: $0) },
                                onDismiss: { showEditPopover = false }
                            )
                        }
                    }
                    .opacity(isHovered || showEditPopover ? 0.92 : 0)
                    .allowsHitTesting(isHovered || showEditPopover)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? (colorScheme == .dark ? 0.055 : 0.032) : 0))
                .padding(.horizontal, 6)
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            if let project = section.project {
                Button("编辑分组…") {
                    model.loadProjectSuggestions()
                    showEditPopover = true
                }
                Button(project.pinned ? "取消置顶" : "置顶分组") {
                    model.toggleProjectPinned(project)
                }
                Button("在此分组新建对话") {
                    onNewSession(project.cwd)
                }
                Divider()
                Button("删除分组", role: .destructive) {
                    model.deleteProject(id: project.id)
                }
            }
        }
    }
}

private struct AgentRow: View {
    let agent: AgentRecord
    let indented: Bool
    let projects: [ProjectRecord]
    let currentProjectID: String?
    let open: () -> Void
    let copy: () -> Void
    let onMoveToProject: (String?) -> Void
    let onCreateProjectWithSession: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var primaryTitle: String {
        agent.blockedActionTitle ?? agent.displayName
    }

    private var activeStatusLabel: String? {
        if let blocked = agent.blockedKindLabel, !blocked.isEmpty {
            return blocked
        }
        if agent.needsAttention {
            return "待确认"
        }
        if agent.isWorking {
            return "工作中"
        }
        return nil
    }

    private var secondarySummary: String {
        let raw: String
        if agent.blockedActionTitle != nil {
            let liveContext = agent.preview?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let liveContext, !liveContext.isEmpty, liveContext != agent.blockedActionTitle {
                raw = "\(agent.displayName) · \(liveContext)"
            } else if let path = agent.compactPath {
                raw = "\(agent.displayName) · \(path)"
            } else {
                raw = agent.displayName
            }
        } else {
            raw = agent.summary
        }
        return Self.cleanPreview(raw)
    }

    private static func cleanPreview(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["▸ ", "↳ ", "• ", "● "] {
            if result.hasPrefix(prefix) {
                result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    private var agentRuntimeTag: String? {
        guard let raw = agent.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.caseInsensitiveCompare(primaryTitle) == .orderedSame { return nil }
        return raw
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                    .padding(.top, 5.5)
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(primaryTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.94))
                            .lineLimit(1)
                        if let runtime = agentRuntimeTag {
                            Text(runtime)
                                .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(.secondary.opacity(0.68))
                                .fixedSize()
                        }
                        Spacer(minLength: 4)
                        ZStack(alignment: .trailing) {
                            Group {
                                if let pct = agent.clampedProgress {
                                    Text("\(pct)%")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(statusTextColor)
                                        .fixedSize()
                                } else if let statusLabel = activeStatusLabel {
                                    Text(statusLabel)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(statusTextColor)
                                        .fixedSize()
                                }
                            }
                            .opacity(isHovered ? 0 : 1)

                            // Hover-only copy trigger placed in the trailing status slot so resting
                            // status labels align flush with the right edge with zero dead gutter.
                            Button(action: copy) {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 18, alignment: .trailing)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(isHovered ? 0.85 : 0)
                            .allowsHitTesting(isHovered)
                            .help("复制会话 ID")
                            .accessibilityLabel("复制会话 ID")
                        }
                    }
                    if let pct = agent.clampedProgress {
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(statusDotColor)
                                    .frame(width: max(2, proxy.size.width * CGFloat(pct) / 100.0))
                            }
                        }
                        .frame(height: 2)
                    }
                    if !secondarySummary.isEmpty {
                        Text(secondarySummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开会话")
        .padding(.leading, indented ? 18 : 10)
        .padding(.trailing, 10)
        .padding(.vertical, 8.5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? (colorScheme == .dark ? 0.08 : 0.045) : 0))
        )
        .padding(.horizontal, 6)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            Button("打开会话", action: open)
            Menu("移动到分组") {
                ForEach(projects) { project in
                    Button {
                        onMoveToProject(project.id)
                    } label: {
                        HStack {
                            Image(systemName: currentProjectID == project.id ? "checkmark" : ProjectRecord.sfSymbolName(for: project.icon))
                            Text(project.name)
                        }
                    }
                }
                if currentProjectID != nil {
                    Divider()
                    Button("移出分组") {
                        onMoveToProject(nil)
                    }
                }
                Divider()
                Button("新建分组并加入…", action: onCreateProjectWithSession)
            }
            Divider()
            Button("复制会话 ID", action: copy)
        }
    }

    private var statusDotColor: Color {
        if agent.needsAttention {
            return colorScheme == .dark ? Color(red: 1.0, green: 0.45, blue: 0.42) : .red
        }
        if agent.isWorking {
            return colorScheme == .dark ? Color(red: 0.42, green: 0.74, blue: 1.0) : .blue
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.26 : 0.18)
    }

    private var statusTextColor: Color {
        if agent.needsAttention {
            return colorScheme == .dark ? Color(red: 1.0, green: 0.50, blue: 0.46) : .red
        }
        if agent.isWorking {
            return colorScheme == .dark ? Color(red: 0.48, green: 0.78, blue: 1.0) : Color.accentColor
        }
        return .secondary
    }
}
