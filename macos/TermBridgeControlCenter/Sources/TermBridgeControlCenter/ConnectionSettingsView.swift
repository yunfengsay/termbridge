import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ConnectionSettingsView: View {
    @ObservedObject var model: ControlCenterModel
    @ObservedObject private var lanServices = MacLANServices.shared
    @State private var category: Int
    @State private var hoveredCategory: Int?

    init(model: ControlCenterModel, initialCategory: Int = 0) {
        self.model = model
        _category = State(initialValue: initialCategory)
    }
    @State private var editingID: UUID?
    @State private var name = ""
    @State private var relay = ""
    @State private var direct = true
    @State private var useTLS = false
    @State private var port = "7400"
    @State private var checking = false
    @State private var probeTask: Task<Void, Never>?
    @State private var probeID = UUID()
    @State private var connectionResult: String?
    @State private var connectionFailed = false
    @State private var host = ""
    @State private var secret = ""
    @State private var fingerprint = ""
    @State private var pairing = ""
    @State private var message: String?
    @State private var removeID: UUID?
    @State private var guardedRemoveID: UUID?
    @State private var guardedRemoveRisk: ControlCenterModel.RemovalRisk = .safe
    @State private var showAdvancedTLS = false
    @AppStorage("agentNotificationsEnabled") private var notifications = true
    @AppStorage("session.defaultUI") private var sessionUI = "auto"
    @AppStorage(SessionWindowMode.defaultsKey) private var windowMode = SessionWindowMode.standalone.rawValue
    @AppStorage(GlobalHotKeyPreset.defaultsKey) private var globalHotKeyPreset = GlobalHotKeyPreset.optionShiftSpace.rawValue
    @AppStorage(GlobalAgentLaunchMode.defaultsKey) private var globalLaunchMode = GlobalAgentLaunchMode.floating.rawValue
    @AppStorage(GlobalAgentPermissionMode.defaultsKey) private var globalPermissionMode = GlobalAgentPermissionMode.yolo.rawValue
    @AppStorage(MacTerminalAppearanceSettings.presetDefaultsKey) private var terminalThemePreset = MacTerminalThemePreset.auto.rawValue
    @AppStorage(MacTerminalAppearanceSettings.translucentDefaultsKey) private var terminalLiquidGlass = true
    @AppStorage(MacTerminalAppearanceSettings.opacityDefaultsKey) private var terminalOpacity = MacTerminalOpacityLevel.balanced.rawValue
    @Environment(\.colorScheme) private var colorScheme

    private struct SidebarDestination: Identifiable {
        let id: Int
        let title: String
        let symbol: String
    }

    private struct SidebarGroup: Identifiable {
        let id: String
        let title: String
        let items: [SidebarDestination]
    }

    private var sidebarGroups: [SidebarGroup] {
        [
            SidebarGroup(id: "network", title: "网络与设备", items: [
                SidebarDestination(id: 0, title: "连接与拓扑", symbol: "point.3.connected.trianglepath.dotted"),
                SidebarDestination(id: 5, title: "内网服务", symbol: "antenna.radiowaves.left.and.right"),
                SidebarDestination(id: 3, title: "Peer 权限", symbol: "laptopcomputer.and.iphone"),
            ]),
            SidebarGroup(id: "workspace", title: "工作区与工具", items: [
                SidebarDestination(id: 7, title: "通用与助手", symbol: "sparkles"),
                SidebarDestination(id: 1, title: "命令行与 Host", symbol: "terminal"),
                SidebarDestination(id: 4, title: "Chrome 扩展", symbol: "globe"),
            ]),
            SidebarGroup(id: "system", title: "系统", items: [
                SidebarDestination(id: 2, title: "软件更新", symbol: "arrow.triangle.2.circlepath"),
                SidebarDestination(id: 6, title: "诊断日志", symbol: "waveform.path.ecg"),
            ]),
        ]
    }

    private var appVersionShort: String {
        SettingsAppIdentity.shortVersion
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebarRail
            Rectangle()
                .fill(SettingsPalette.hairline(colorScheme))
                .frame(width: 0.75)
            SettingsPageHost(selection: category, content: settingsPage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 710, idealWidth: 920, maxWidth: .infinity, minHeight: 560, idealHeight: 680, maxHeight: .infinity)
        .background(SettingsPalette.canvasBackground(colorScheme))
        .onAppear {
            if editingID == nil, let active = model.activeProfile {
                edit(active)
            }
        }
    }

    // MARK: - Sidebar Navigation Rail

    private var sidebarRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header (Meso-inspired calm identity)
            HStack(spacing: 10) {
                appIconBadge
                VStack(alignment: .leading, spacing: 1) {
                    Text("TermBridge")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("版本 \(appVersionShort)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(sidebarGroups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 2)

                            ForEach(group.items) { item in
                                sidebarRow(item)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }

            Spacer(minLength: 0)

            // Quiet connection summary footer
            if let active = model.activeProfile {
                Rectangle()
                    .fill(SettingsPalette.hairline(colorScheme))
                    .frame(height: 0.75)
                HStack(spacing: 8) {
                    Image(systemName: model.phoneHubOnline ? "checkmark.circle.fill" : "network")
                        .font(.system(size: 11.5))
                        .foregroundStyle(model.phoneHubOnline ? SettingsPalette.positive(colorScheme) : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(TopologyDevicePresentation.cleanDeviceTitle(active.displayName, role: .host))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(model.phoneHubStatus)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            Rectangle()
                .fill(SettingsPalette.hairline(colorScheme))
                .frame(height: 0.75)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.66))
                        .frame(width: 16, alignment: .center)
                    Text("退出 TermBridge")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.76))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("退出 TermBridge（也可在顶部菜单栏图标上右键退出）")
        }
        .frame(width: 196)
        .background(SettingsPalette.sidebarBackground(colorScheme))
    }

    private var appIconBadge: some View {
        SettingsAppIconBadge(size: 28)
    }

    private func sidebarBadge(for id: Int) -> (String, SettingsStatusLabel.Tone)? {
        switch id {
        case 0:
            return model.profiles.isEmpty ? nil : ("\(model.profiles.count)", .neutral)
        case 5:
            let running = lanServices.relay.phase == .ready || lanServices.sharing.phase == .ready
            return running ? ("运行中", .positive) : nil
        default:
            return nil
        }
    }

    private func sidebarRow(_ item: SidebarDestination) -> some View {
        let selected = category == item.id
        let hovering = hoveredCategory == item.id
        let accent = SettingsPalette.accentInk(colorScheme)
        let badge = sidebarBadge(for: item.id)

        return Button {
            category = item.id
        } label: {
            HStack(spacing: 9) {
                SettingsIconTile(
                    symbol: item.symbol,
                    highlighted: selected,
                    size: 24,
                    iconSize: 11.5
                )
                Text(item.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? accent : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    SettingsStatusLabel(text: badge.0, tone: selected ? .active : badge.1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        selected
                            ? SettingsPalette.selectedRowFill(colorScheme)
                            : hovering ? SettingsPalette.hoverFill(colorScheme) : Color.clear
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { over in
            hoveredCategory = over ? item.id : (hoveredCategory == item.id ? nil : hoveredCategory)
        }
    }

    // MARK: - Cached Page Routing

    private func settingsPage(_ category: Int) -> AnyView {
        switch category {
        case 7: return AnyView(generalAndAssistantPage)
        case 6: return AnyView(DiagnosticsSettingsView())
        case 5: return AnyView(LANSettingsView(service: .shared, model: model))
        case 4: return AnyView(BrowserSettingsView())
        case 3: return AnyView(MacPeerSettingsView(service: model.peer, profiles: model.profiles))
        case 2: return AnyView(AppUpdateSettingsPage(updater: .shared))
        case 1: return AnyView(CLISettingsView(installer: .shared, model: model))
        default: return AnyView(connectionsAndTopologyPage)
        }
    }

    // MARK: - Page 0: Connections & Spatial Topology

    private var connectionsAndTopologyPage: some View {
        SettingsPageScaffold(
            title: "连接与拓扑",
            subtitle: "实时查看本机与远端设备拓扑，管理内网直连或中转连接。",
            headerTrailing: {
                Button {
                    reset()
                } label: {
                    Label("添加连接", systemImage: "plus")
                }
                .controlSize(.regular)
            }
        ) {
            if model.loadingConnections {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在读取钥匙串连接…内网服务可独立运行。请解锁 Mac 并处理钥匙串提示。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SettingsPalette.subtleFill(colorScheme))
                )
            }

            VStack(alignment: .leading, spacing: 20) {
                // Hero Spatial Hardware Topology Canvas
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("当前连接拓扑")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.activeProfileID != nil {
                            SettingsStatusLabel(
                                text: model.phoneHubStatus,
                                tone: model.phoneHubOnline ? .positive : .neutral
                            )
                        }
                    }
                    .padding(.horizontal, 2)

                    ConnectionTopologyView(model: model)
                }

                // Saved Connection Sources (Meso-style scannable device list)
                SettingsCardSection(
                    "连接源",
                    headerTrailing: {
                        HStack(spacing: 8) {
                            Button("导入 TB 命令行配置") { importCLI() }
                                .controlSize(.small)
                            Button("选择配置文件…") { chooseCLIFile() }
                                .controlSize(.small)
                        }
                    }
                ) {
                    localSourceRow
                    ForEach(model.profiles) { profile in
                        SettingsRowDivider(leadingInset: 56)
                        profileSourceRow(profile)
                    }
                }

                if let message {
                    SettingsCallout(text: message, tone: .neutral)
                        .accessibilityIdentifier("connection-settings-message")
                }

                // Connection Editor Card
                connectionEditorCard

                if let currentProfile = editingProfile, !currentProfile.alternateRoutes.isEmpty {
                    SettingsCardSection("可用通道（已按 Host ID 合并）") {
                        ForEach(Array(currentProfile.allRoutes.enumerated()), id: \.offset) { index, route in
                            if index > 0 { SettingsRowDivider(leadingInset: 16) }
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(route.channelLabel)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(.primary)
                                    Text(route.endpointSummary)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if index == 0 {
                                    SettingsStatusLabel(text: "当前使用", tone: .active)
                                } else {
                                    Button("切换到此通道") { switchRoute(route, for: currentProfile.id) }
                                        .controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                }

                // Quick Mobile Pairing Code Card
                SettingsCardSection(
                    "从手机相同的配对码添加",
                    footer: "支持粘贴 tb1_ 配对码或配对链接，解析后自动填充到上方配置表单。"
                ) {
                    HStack(spacing: 10) {
                        SettingsIconTile(symbol: "qrcode", size: 28, iconSize: 13)
                        SecureField("粘贴 tb1_ 配对码或配对链接", text: $pairing)
                            .textFieldStyle(.roundedBorder)
                        Button("解析配对码") {
                            do {
                                edit(try PairingCode.parse(pairing))
                                editingID = nil
                                pairing = ""
                                message = "已解析，请保存并连接"
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                        .disabled(pairing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                if let error = model.settingsError {
                    SettingsCallout(text: error, tone: .error)
                }
            }
            .disabled(model.loadingConnections || checking)
        }
        .onDisappear { cancelProbe() }
        .onAppear { model.refreshNotificationPreferences() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshNotificationPreferences()
        }
        .confirmationDialog(
            removalConfirmationTitle,
            isPresented: Binding(get: { removeID != nil }, set: { if !$0 { removeID = nil } })
        ) {
            Button("删除连接", role: .destructive) {
                if let id = removeID {
                    do {
                        try model.removeProfile(id)
                        reset()
                    } catch {
                        message = error.localizedDescription
                    }
                }
                removeID = nil
            }
        }
        .alert(
            guardedRemovalTitle,
            isPresented: Binding(get: { guardedRemoveID != nil }, set: { if !$0 { guardedRemoveID = nil } })
        ) {
            Button("保留连接", role: .cancel) { guardedRemoveID = nil }
            Button("仍要删除", role: .destructive) {
                if let id = guardedRemoveID {
                    do {
                        try model.removeProfile(id, force: true)
                        reset()
                    } catch {
                        message = error.localizedDescription
                    }
                }
                guardedRemoveID = nil
            }
        } message: {
            Text(guardedRemovalMessage)
        }
    }

    private var localSourceRow: some View {
        let localHost = TopologyDevicePresentation.cleanDeviceTitle(MachineIdentity.computerName, role: .host)
        return HStack(spacing: 12) {
            SettingsIconTile(symbol: "desktopcomputer", size: 30, iconSize: 13.5)
            VStack(alignment: .leading, spacing: 2) {
                Text("本机")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(localHost)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            SettingsStatusLabel(text: "始终可用", tone: .neutral)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func profileSourceRow(_ profile: ConnectionSettings) -> some View {
        let isEditing = editingID == profile.id
        let isActive = model.activeProfileID == profile.id
        let accent = SettingsPalette.accentInk(colorScheme)
        let title = MacConnectionCatalog.tabTitle(profile, in: model.profiles)
        let routeSummary = profileRouteSummary(profile)

        return Button {
            edit(profile)
        } label: {
            HStack(spacing: 12) {
                SettingsIconTile(
                    symbol: profile.isDirectConnection ? "network" : "icloud",
                    highlighted: isEditing || isActive,
                    size: 30,
                    iconSize: 13.5
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: isEditing ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(routeSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                if isActive {
                    SettingsStatusLabel(
                        text: model.phoneHubOnline ? "已连接" : "当前连接",
                        tone: model.phoneHubOnline ? .positive : .active
                    )
                }
                if isEditing {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(accent)
                } else {
                    Text("编辑")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isEditing ? SettingsPalette.selectedRowFill(colorScheme) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func profileRouteSummary(_ profile: ConnectionSettings) -> String {
        "\(profile.originLabel) · \(profile.routeSummary) · \(profile.primaryRoute.endpointSummary)"
    }

    private var connectionEditorCard: some View {
        let sectionTitle = "\(editingID == nil ? "添加" : "编辑")连接"
        return SettingsCardSection(
            nil,
            footer: direct
                ? "输入 IP、端口和密码即可直连（连接密码可在服务端复制）；Host ID 可留空，连接后自动发现 Mac。"
                : "填写中转服务器地址与连接密码；Host ID 可留空，连接后自动发现 Mac。",
            headerTrailing: {
                if editingID != nil {
                    Button("新建空白连接") { reset() }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                // Header inside card so accessibility tree always exposes exact "添加连接" / "编辑连接"
                HStack {
                    Text(sectionTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .accessibilityLabel(sectionTitle)
                    Spacer()
                    SettingsSegmentedPicker(
                        options: [
                            .init(value: true, title: "内网直连"),
                            .init(value: false, title: "服务器地址"),
                        ],
                        selection: Binding(get: { direct }, set: switchMode)
                    )
                    .frame(width: 196)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider(leadingInset: 0)

                VStack(alignment: .leading, spacing: 12) {
                    if let currentProfile = editingProfile {
                        editorFieldRow("来源") {
                            HStack(spacing: 8) {
                                Text(currentProfile.originLabel)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 0)
                            }
                        }
                    }

                    editorFieldRow("名称") {
                        TextField("例如 Mac mini · 局域网", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }

                    if direct {
                        editorFieldRow("内网地址") {
                            HStack(spacing: 10) {
                                TextField("内网 IP 或主机名", text: $relay)
                                    .textFieldStyle(.roundedBorder)
                                Text("端口")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                TextField("7400", text: $port)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 78)
                            }
                        }
                    } else {
                        editorFieldRow("服务器地址") {
                            TextField("wss://relay.example.com", text: $relay)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    editorFieldRow("Host ID") {
                        TextField("留空后自动发现 Mac", text: $host)
                            .textFieldStyle(.roundedBorder)
                    }

                    editorFieldRow("连接密码") {
                        SecureField("输入连接密码", text: $secret)
                            .textFieldStyle(.roundedBorder)
                    }

                    if direct {
                        DisclosureGroup("高级连接选项", isExpanded: $showAdvancedTLS) {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("兼容旧版 TLS 服务", isOn: $useTLS)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                if useTLS {
                                    HStack(spacing: 8) {
                                        TextField("已记住的 TLS 指纹", text: $fingerprint)
                                            .textFieldStyle(.roundedBorder)
                                        Button("重新识别证书") {
                                            fingerprint = ""
                                            connectionResult = "下次测试或连接时重新识别证书。"
                                            connectionFailed = false
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                            .padding(.top, 8)
                        }
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    } else {
                        editorFieldRow("TLS 指纹") {
                            TextField("可选", text: $fingerprint)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                SettingsRowDivider(leadingInset: 0)

                // Footer Action Bar
                HStack(spacing: 10) {
                    Button("测试连接") { testConnection(saveAfter: false) }
                        .disabled(checking)
                        .accessibilityIdentifier("test-connection")
                    Button("保存") { saveOnly() }
                        .accessibilityIdentifier("save-connection")
                    Button("保存并连接") { testConnection(saveAfter: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(checking)
                        .keyboardShortcut(.defaultAction)

                    if checking {
                        ProgressView().controlSize(.small)
                    }

                    Spacer(minLength: 8)

                    if let editingID {
                        Button("删除连接", role: .destructive) { requestRemoval(of: editingID) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if let connectionResult {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsCallout(
                            text: connectionResult,
                            tone: connectionFailed ? .error : .positive
                        )
                        .accessibilityIdentifier("connection-test-result")

                        if connectionFailed {
                            HStack(spacing: 10) {
                                if canRecoverStaleHostID {
                                    Button("清空 ID 并自动发现") {
                                        host = ""
                                        testConnection(saveAfter: true)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("settings-clear-host-id-rediscover")
                                }
                                Spacer()
                                Button("查看诊断日志") { category = 6 }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
            }
        }
    }

    private func editorFieldRow<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .trailing)
            field()
        }
    }

    // MARK: - Page 7: General, Session UI, Global Assistant & Notifications

    private var generalAndAssistantPage: some View {
        SettingsPageScaffold(
            title: "通用与助手",
            subtitle: "配置开机启动、会话窗口组织、全局悬浮助手及系统通知偏好。"
        ) {
            SettingsCardSection(
                "启动与会话窗口",
                footer: "「自动选择」会为支持的 Agent 打开对话，其它会话打开终端。已打开的窗口可通过「显示」菜单随时在对话与终端之间就地切换，草稿与连接均会保留。"
            ) {
                LoginLaunchSettingsView()
                SettingsRowDivider(leadingInset: 56)
                SessionWindowModePicker(selection: $windowMode)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .onChange(of: windowMode) { _ in model.applySessionWindowMode() }
                SettingsRowDivider(leadingInset: 56)
                SettingsFormRow(
                    "默认会话界面",
                    subtitle: "控制新打开的 Agent 或终端会话默认呈现的视图",
                    icon: "macwindow"
                ) {
                    Picker("默认会话界面", selection: $sessionUI) {
                        Text("自动选择").tag("auto")
                        Text("对话优先").tag("chat")
                        Text("终端优先").tag("terminal")
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                SettingsRowDivider(leadingInset: 56)
                SettingsFormRow(
                    "终端外观主题",
                    subtitle: "即时切换所有会话窗口配色，「跟随系统」在浅色模式下与侧栏保持一致",
                    icon: "paintbrush"
                ) {
                    Picker("终端外观主题", selection: $terminalThemePreset) {
                        ForEach(MacTerminalThemePreset.allCases) { preset in
                            Text(preset.label).tag(preset.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .onChange(of: terminalThemePreset) { _ in
                        NotificationCenter.default.post(name: MacTerminalAppearanceSettings.changedNotification, object: nil)
                    }
                }
                SettingsRowDivider(leadingInset: 56)
                SettingsFormRow(
                    "液态半透明玻璃",
                    subtitle: "开启窗口背后毛玻璃透传，柔和呈现终端背景",
                    icon: "sparkles.rectangle.stack"
                ) {
                    HStack(spacing: 10) {
                        if terminalLiquidGlass {
                            Picker("背景透明度", selection: $terminalOpacity) {
                                ForEach(MacTerminalOpacityLevel.allCases.filter { $0 != .solid }) { level in
                                    Text(level.label).tag(level.rawValue)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 112)
                            .onChange(of: terminalOpacity) { _ in
                                NotificationCenter.default.post(name: MacTerminalAppearanceSettings.changedNotification, object: nil)
                            }
                        }
                        Toggle("", isOn: $terminalLiquidGlass)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: terminalLiquidGlass) { _ in
                                NotificationCenter.default.post(name: MacTerminalAppearanceSettings.changedNotification, object: nil)
                            }
                    }
                }
            }

            SettingsCardSection(
                "全局助手",
                footer: "保留可长时间常驻桌面的独立悬浮窗（快捷键随时呼出，按 ⌘W 或 Esc 收起），同时菜单栏底部常驻快捷输入框与内联对话，两者共享草稿与对话流。YOLO 模式默认跳过工具审批确认，切换后在下一轮对话生效。"
            ) {
                SettingsFormRow(
                    "菜单栏星标图标",
                    subtitle: "控制点击菜单栏顶部星标图标时打开独立悬浮窗或切换内联对话",
                    icon: "sparkles"
                ) {
                    Picker("菜单栏入口方式", selection: $globalLaunchMode) {
                        ForEach(GlobalAgentLaunchMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize(horizontal: true, vertical: false)
                }

                SettingsRowDivider(leadingInset: 56)

                SettingsFormRow(
                    "全局悬浮对话快捷键",
                    subtitle: "在任意应用中呼出或收起独立悬浮对话框",
                    icon: "command"
                ) {
                    Picker("全局悬浮对话快捷键", selection: $globalHotKeyPreset) {
                        ForEach(GlobalHotKeyPreset.allCases) { preset in
                            Text(preset.label).tag(preset.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: globalHotKeyPreset) { _ in model.reloadGlobalHotKey() }
                }

                SettingsRowDivider(leadingInset: 56)

                SettingsFormRow(
                    "全局助手权限模式",
                    subtitle: "决定全局助手调用本地命令行与工具时的确认策略",
                    icon: "shield.lefthalf.filled"
                ) {
                    Picker("全局助手权限模式", selection: $globalPermissionMode) {
                        ForEach(GlobalAgentPermissionMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: globalPermissionMode) { raw in
                        if let mode = GlobalAgentPermissionMode(rawValue: raw) {
                            model.globalAgent.setPermissionMode(mode)
                        }
                    }
                }
            }

            SettingsCardSection(
                "通知与安全",
                footer: "连接密码仅保存在本机 macOS 钥匙串中。关闭终端窗口只会断开画面连接，远端会话仍持续运行。"
            ) {
                SettingsFormRow(
                    "Agent 完成或需要处理时通知",
                    subtitle: "跨设备任务完成、阻塞等待确认或执行出错时推送系统提醒",
                    icon: "bell.badge"
                ) {
                    Toggle("", isOn: $notifications)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel("Agent 完成或需要处理时通知")
                        .onChange(of: notifications) { _ in model.refreshNotificationPreferences() }
                }

                SettingsRowDivider(leadingInset: 56)

                NotificationPermissionView(coordinator: model.notifications)
            }
        }
        .onAppear { model.refreshNotificationPreferences() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshNotificationPreferences()
        }
    }

    // MARK: - Profile Actions

    private func edit(_ profile: ConnectionSettings) {
        cancelProbe(); connectionResult = nil
        editingID = profile.id; name = profile.hostName; relay = profile.relayURL
        let url = URL(string: profile.relayURL)
        direct = profile.isDirectConnection
        useTLS = url?.scheme?.lowercased() == "wss"
        if direct { relay = url?.host ?? ""; port = String(url?.port ?? 7400) }
        host = profile.hostID; secret = profile.secret; fingerprint = profile.tlsFingerprint; message = nil
    }

    private func switchMode(_ value: Bool) {
        cancelProbe(); connectionResult = nil
        if value, LANConnection.isDirectEndpoint(relay), let url = URL(string: relay) {
            useTLS = url.scheme?.lowercased() == "wss"
            relay = url.host ?? ""; port = String(url.port ?? 7400)
        } else if !value, let endpoint = try? LANConnection.endpoint(address: relay, port: port, useTLS: useTLS) {
            relay = endpoint
        }
        direct = value
    }

    private func importCLI(from file: URL? = nil) {
        do {
            edit(try model.importCLIConnection(from: file))
            message = "已导入并选中连接。可在下方配置表单检查和修改。"
        } catch {
            message = error.localizedDescription
        }
    }

    private func chooseCLIFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 TB 命令行配置"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importCLI(from: url)
    }

    private func reset() {
        cancelProbe(); connectionResult = nil
        editingID = nil; name = ""; relay = ""; direct = true; useTLS = false; port = "7400"; host = ""
        secret = ""; fingerprint = ""; pairing = ""; message = nil
    }

    private func cancelProbe() {
        probeID = UUID(); probeTask?.cancel(); probeTask = nil; checking = false
    }

    private func testConnection(saveAfter: Bool) {
        cancelProbe(); connectionFailed = false; connectionResult = nil
        var candidate: ConnectionSettings
        do {
            candidate = try makeCandidate()
            if saveAfter {
                candidate = try model.saveProfile(candidate, connect: false)
                editingID = candidate.id; message = "连接配置已保存，正在尝试连接。"
            }
        } catch {
            connectionFailed = true; connectionResult = error.localizedDescription; return
        }
        checking = true
        let token = probeID
        probeTask = Task { @MainActor in
            defer { if probeID == token { checking = false; probeTask = nil } }
            do {
                let verified = try await MacConnectionTest.run(
                    candidate,
                    discoverCertificate: direct,
                    excludeHostID: model.localHostID
                ) { stage in
                    if probeID == token { connectionResult = stage }
                }
                guard !Task.isCancelled, probeID == token else { return }
                fingerprint = verified.tlsFingerprint; host = verified.hostID
                if !verified.hostName.isEmpty { name = verified.hostName }
                connectionResult = "连接成功：密码验证通过，\(verified.displayName) 已响应。"
                if saveAfter { persist(verified) }
            } catch {
                guard !Task.isCancelled, probeID == token else { return }
                connectionFailed = true
                connectionResult = (saveAfter ? "配置已保存；" : "") + error.localizedDescription
            }
        }
    }

    private var editingProfile: ConnectionSettings? {
        editingID.flatMap { id in model.profiles.first(where: { $0.id == id }) }
    }

    private var canRecoverStaleHostID: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && ConnectionFailure.isTargetHostUnavailable(connectionResult ?? "")
    }

    private var removalConfirmationTitle: String {
        guard let id = removeID, let target = model.profiles.first(where: { $0.id == id }) else {
            return "删除此连接？远端会话会继续运行。"
        }
        return "删除「\(target.displayName)」（\(target.originLabel)）？远端会话会继续运行。"
    }

    private var guardedRemovalTitle: String {
        switch guardedRemoveRisk {
        case .lastConnection: return "这是唯一的远端连接源"
        case .lastReachableConnection: return "这是当前唯一可用的连接"
        case .lastManualConnection: return "这是唯一的手动配对连接"
        case .safe: return "确认删除连接"
        }
    }

    private var guardedRemovalMessage: String {
        let targetName = guardedRemoveID.flatMap { id in model.profiles.first(where: { $0.id == id })?.displayName } ?? "此连接"
        switch guardedRemoveRisk {
        case .lastConnection:
            return "删除「\(targetName)」后将没有任何远端连接，需重新配对才能连接远端电脑。确定要删除吗？"
        case .lastReachableConnection:
            return "「\(targetName)」当前在线，其余连接尚未就绪。删除后可能立即失去远端连接，确定仍要删除吗？"
        case .lastManualConnection:
            return "其余条目均为自动发现连接。删除「\(targetName)」后将不再保留手动配对源，确定仍要删除吗？"
        case .safe:
            return "远端会话会继续运行。"
        }
    }

    private func requestRemoval(of id: UUID) {
        let risk = model.removalRisk(for: id)
        if risk == .safe {
            removeID = id
        } else {
            guardedRemoveRisk = risk
            guardedRemoveID = id
        }
    }

    private func switchRoute(_ route: ConnectionRoute, for id: UUID) {
        do {
            let updated = try model.switchProfileRoute(id, to: route)
            edit(updated)
            message = "已切换为\(updated.channelLabel)。"
        } catch {
            message = error.localizedDescription
        }
    }

    private func makeCandidate() throws -> ConnectionSettings {
        let endpoint = direct ? try LANConnection.endpoint(address: relay, port: port, useTLS: useTLS) : relay
        let existingAlternates = editingProfile?.alternateRoutes ?? []
        let candidate = ConnectionSettings(
            profileID: editingID ?? UUID(),
            relayURL: endpoint,
            hostID: host,
            secret: secret,
            tlsFingerprint: direct && !useTLS ? "" : fingerprint,
            hostName: name,
            mode: direct ? .direct : .relay,
            origin: .manual,
            alternateRoutes: existingAlternates
        ).normalized()
        let error = candidate.validationError ?? (direct && !(1...256).contains(secret.count) ? "连接密码须为 1–256 个字符，请在服务端复制连接密码。" : nil)
        if let error { throw NSError(domain: "Connection", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
        return candidate
    }

    private func saveOnly() {
        cancelProbe()
        do {
            let saved = try model.saveProfile(makeCandidate(), connect: false)
            editingID = saved.id; connectionFailed = false; connectionResult = "连接配置已保存。"; message = nil
        } catch {
            connectionFailed = true; connectionResult = error.localizedDescription
        }
    }

    private func persist(_ candidate: ConnectionSettings) {
        do {
            editingID = try model.saveProfile(candidate).id
            fingerprint = candidate.tlsFingerprint
            message = "连接已保存"
        } catch {
            connectionFailed = true; connectionResult = error.localizedDescription
        }
    }
}

/// The session window switch. Each option's one-line description sits under
/// its own segment and both are always shown, so switching never changes the
/// height of the page; the details are in the tooltips.
struct SessionWindowModePicker: View {
    @Binding var selection: String
    private static let width: CGFloat = 300
    private static let modes = SessionWindowMode.allCases

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIconTile(symbol: "sidebar.squares.left", size: 28, iconSize: 13)
            VStack(alignment: .leading, spacing: 2) {
                Text("会话窗口")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("多会话窗口组织方式")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            VStack(spacing: 4) {
                EqualSegments(
                    labels: Self.modes.map(\.title),
                    tooltips: Self.modes.map { $0.detail + "\n切换时，已打开的会话直接合并或拆回，不会重连。" },
                    selection: Binding(
                        get: { Self.modes.firstIndex { $0.rawValue == selection } ?? 0 },
                        set: { selection = Self.modes[$0].rawValue }
                    )
                )
                .frame(width: Self.width)
                .accessibilityIdentifier("session-window-mode")
                HStack(spacing: 0) {
                    ForEach(Self.modes) { mode in
                        Text(mode.summary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .help(mode.detail)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(width: Self.width)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// AppKit's segmented control with equal segments at the width it is given.
/// SwiftUI's segmented picker keeps its natural width, so text placed under
/// it cannot line up with each segment.
private struct EqualSegments: NSViewRepresentable {
    let labels: [String]
    let tooltips: [String]
    @Binding var selection: Int

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: labels,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (index, tooltip) in tooltips.enumerated() { control.setToolTip(tooltip, forSegment: index) }
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if control.selectedSegment != selection { control.selectedSegment = selection }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject {
        var selection: Binding<Int>
        init(selection: Binding<Int>) { self.selection = selection }
        @objc func changed(_ sender: NSSegmentedControl) { selection.wrappedValue = sender.selectedSegment }
    }
}

private struct NotificationPermissionView: View {
    @ObservedObject var coordinator: MacNotificationCoordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                SettingsIconTile(symbol: "gearshape", size: 28, iconSize: 13)
                VStack(alignment: .leading, spacing: 2) {
                    Text("系统通知权限")
                        .font(.system(size: 13, weight: .medium))
                    Text(coordinator.permissionStatus)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("打开系统设置") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            if let error = coordinator.deliveryError {
                SettingsCallout(text: error, tone: .warning)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
    }
}
