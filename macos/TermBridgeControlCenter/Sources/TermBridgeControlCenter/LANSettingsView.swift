import SwiftUI

struct LANSettingsView: View {
    @ObservedObject var service: MacLANServices
    @ObservedObject var model: ControlCenterModel
    @State private var addresses: [LANAddress] = []
    @State private var route = LANSharingRoute.local
    @State private var localAddress = ""
    @State private var localPort = "7400"
    @State private var localPassword = ""
    @State private var remoteAddress = ""
    @State private var remotePort = "7400"
    @State private var remotePassword = ""
    @State private var loaded = false
    @State private var showRelayConfiguration = true
    @State private var showSharingConfiguration = true
    @State private var pairingCode: String?
    @State private var showPairing = false
    @State private var error: String?
    @AppStorage("lan.startWithApp") private var startWithApp = false
    @Environment(\.colorScheme) private var colorScheme

    private var relayInput: LANEndpointConfiguration {
        .init(address: localAddress.trimmingCharacters(in: .whitespacesAndNewlines), port: Int(localPort) ?? 0, password: localPassword)
    }
    private var sharingInput: LANEndpointConfiguration {
        .init(address: remoteAddress.trimmingCharacters(in: .whitespacesAndNewlines), port: Int(remotePort) ?? 0, password: remotePassword)
    }
    private var relayValidation: String? {
        guard service.relay.phase == .stopped else { return nil }
        if !LANAddress.isUsable(relayInput.address) { return "请选择其他设备可以访问的本机 IP。" }
        if !(1024...65535).contains(relayInput.port) { return "端口须为 1024–65535。" }
        if localPassword.count > 256 { return "密码最多 256 个字符。" }
        return nil
    }
    private var sharingValidation: String? {
        guard service.sharing.phase == .stopped else { return nil }
        if route == .local {
            return service.relay.phase == .ready ? nil : "先开启下方的本机中转服务，或选择另一台中转机。"
        }
        if !MacLANService.validRelayAddress(sharingInput.address) { return "填写中转机 IP 或主机名，不含 ws:// 和端口。" }
        if !(1024...65535).contains(sharingInput.port) { return "端口须为 1024–65535。" }
        if !(1...256).contains(remotePassword.count) { return "请输入中转机的连接密码。" }
        return nil
    }

    var body: some View {
        SettingsPageScaffold(
            title: "内网服务",
            subtitle: "共享本机会话与提供独立中转可同时开启；连接其他电脑仍在「连接与拓扑」中添加。"
        ) {
            // Section 1: Local Host Sharing
            SettingsCardSection("共享本机会话") {
                HStack(alignment: .center, spacing: 12) {
                    SettingsIconTile(
                        symbol: "macmini",
                        highlighted: service.sharing.phase == .ready,
                        size: 30,
                        iconSize: 13.5
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许其他设备访问这台 Mac")
                            .font(.system(size: 13, weight: .semibold))
                        statusLine(service.sharing)
                    }
                    Spacer(minLength: 12)
                    Toggle("", isOn: Binding(
                        get: { service.sharing.phase != .stopped },
                        set: { if $0 { service.startSharing(route: route, endpoint: sharingInput) } else { service.stopSharing() } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(service.sharing.phase == .stopping || (service.sharing.phase == .stopped && sharingValidation != nil))
                    .accessibilityLabel("允许其他设备访问这台 Mac")
                    .accessibilityIdentifier("lan-sharing-enabled")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider(leadingInset: 58)

                SettingsFormRow(
                    "通过哪里访问",
                    subtitle: "选择走本机中转入口或接入另一台中转服务器",
                    icon: "arrow.triangle.branch"
                ) {
                    Picker("通过哪里访问", selection: $route) {
                        ForEach(LANSharingRoute.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 210)
                    .disabled(service.sharing.phase != .stopped)
                    .accessibilityIdentifier("lan-sharing-route")
                }

                if route == .remote {
                    SettingsRowDivider(leadingInset: 16)
                    DisclosureGroup(service.sharing.profile?.relayURL ?? "中转连接设置", isExpanded: $showSharingConfiguration) {
                        VStack(alignment: .leading, spacing: 10) {
                            lanFieldRow("中转机地址") {
                                HStack(spacing: 8) {
                                    TextField("中转机 IP / 主机名", text: $remoteAddress)
                                        .textFieldStyle(.roundedBorder)
                                        .accessibilityIdentifier("lan-remote-address")
                                        .disabled(service.sharing.phase != .stopped)
                                    Text("端口")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    TextField("7400", text: $remotePort)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 74)
                                        .disabled(service.sharing.phase != .stopped)
                                }
                            }
                            lanFieldRow("中转密码") {
                                SecureField("输入中转连接密码", text: $remotePassword)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 260)
                                    .disabled(service.sharing.phase != .stopped)
                                Spacer(minLength: 0)
                            }
                            Text("本机主动接入，不需要固定 IP。停止共享后可修改连接设置。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 10)
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                } else if service.sharing.phase == .stopped {
                    Text("使用下方的本机中转入口；停止共享后，中转仍可供其他电脑使用。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if let sharingValidation {
                    SettingsCallout(text: sharingValidation, tone: .neutral)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }

                connectionDetails(service.sharing, title: "访问这台 Mac")
            }

            // Section 2: Local Relay Server
            SettingsCardSection("为其他设备提供中转") {
                HStack(alignment: .center, spacing: 12) {
                    SettingsIconTile(
                        symbol: "antenna.radiowaves.left.and.right",
                        highlighted: service.relay.phase == .ready,
                        size: 30,
                        iconSize: 13.5
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开启本机中转服务")
                            .font(.system(size: 13, weight: .semibold))
                        statusLine(service.relay)
                    }
                    Spacer(minLength: 12)
                    Toggle("", isOn: Binding(
                        get: { service.relay.phase != .stopped },
                        set: { if $0 { service.startRelay(relayInput) } else { service.stopRelay() } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(service.relay.phase == .stopping || service.sharingUsesLocalRelay || (service.relay.phase == .stopped && relayValidation != nil))
                    .accessibilityLabel("开启本机中转服务")
                    .accessibilityIdentifier("lan-relay-enabled")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider(leadingInset: 16)

                DisclosureGroup(service.relay.profile?.relayURL ?? "中转监听设置", isExpanded: $showRelayConfiguration) {
                    VStack(alignment: .leading, spacing: 10) {
                        lanFieldRow("监听 IP") {
                            HStack(spacing: 8) {
                                Picker("监听 IP", selection: $localAddress) {
                                    Text("请选择").tag("")
                                    if !localAddress.isEmpty && !addresses.contains(where: { $0.address == localAddress }) {
                                        Text(localAddress).tag(localAddress)
                                    }
                                    ForEach(addresses) { Text("\($0.address) · \($0.interface)").tag($0.address) }
                                }
                                .labelsHidden()
                                .disabled(service.relay.phase != .stopped)

                                if service.relay.phase == .stopped {
                                    Button("刷新 IP", action: refreshAddresses)
                                        .controlSize(.small)
                                }
                            }
                        }

                        lanFieldRow("监听端口") {
                            TextField("7400", text: $localPort)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 96)
                                .disabled(service.relay.phase != .stopped)
                            Spacer(minLength: 0)
                        }

                        lanFieldRow("中转密码") {
                            SecureField("留空则自动生成随机密码", text: $localPassword)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 260)
                                .disabled(service.relay.phase != .stopped)
                            Spacer(minLength: 0)
                        }

                        Text("其他电脑使用这里的地址、端口和密码接入。停止中转后可修改监听设置。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 10)
                }
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                if service.sharingUsesLocalRelay {
                    SettingsCallout(
                        text: "本机共享正在使用此入口。停止中转前，请先停止共享或改用另一台中转机。",
                        tone: .neutral
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }

                if let relayValidation {
                    SettingsCallout(text: relayValidation, tone: .neutral)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }

                connectionDetails(service.relay, title: "添加电脑或客户端")
            }

            if let message = service.message {
                SettingsCallout(text: message, tone: .warning)
            }
            if let error {
                SettingsCallout(text: error, tone: .error)
            }

            // Section 3: Live Spatial Topology (only when active)
            if service.relay.phase != .stopped || service.sharing.phase != .stopped {
                VStack(alignment: .leading, spacing: 10) {
                    Text("实时连接拓扑")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 2)

                    if let topology = service.relay.topology {
                        topologyBlock(
                            "本机提供的中转",
                            topology: topology,
                            worker: service.relay,
                            localHostID: service.sharing.localHostID ?? model.localHostID
                        )
                    }
                    if let topology = service.sharing.topology, !service.sharingUsesLocalRelay || service.relay.topology == nil {
                        topologyBlock(
                            "本机共享的连接",
                            topology: topology,
                            worker: service.sharing,
                            localHostID: service.sharing.localHostID ?? model.localHostID
                        )
                    }
                    if service.relay.topology == nil && service.sharing.topology == nil {
                        SettingsCallout(
                            text: "尚未收到实时拓扑；连接恢复后自动刷新。旧版中转可能不提供拓扑。",
                            tone: .neutral
                        )
                    }
                }
            }

            // Section 4: Auto-start
            SettingsCardSection(
                "自动启动",
                footer: "关闭窗口后服务继续运行；退出 App 会停止由它开启的共享和中转服务。已有 tb serve 进程继续独立运行。"
            ) {
                LoginLaunchSettingsView()
                SettingsRowDivider(leadingInset: 56)
                SettingsFormRow(
                    "打开 App 时恢复已开启的服务",
                    subtitle: "启动 TermBridge 时自动恢复上次运行的共享或中转服务",
                    icon: "arrow.clockwise.circle"
                ) {
                    Toggle("", isOn: $startWithApp)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel("打开 App 时恢复已开启的服务")
                        .accessibilityIdentifier("lan-start-with-app")
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: service.relay.phase) { phase in
            if phase == .ready { localPassword = service.relay.profile?.secret ?? localPassword }
            if phase == .ready || phase == .stopped { showRelayConfiguration = phase == .stopped }
        }
        .onChange(of: service.sharing.phase) { phase in
            if phase == .ready || phase == .stopped { showSharingConfiguration = phase == .stopped }
        }
        .sheet(isPresented: $showPairing) {
            if let pairingCode {
                CLIPairingSheet(code: pairingCode, title: "内网连接", detail: "在手机或另一台电脑扫码添加连接。设备需要能访问中转地址。")
            }
        }
    }

    private func lanFieldRow<Field: View>(_ label: String, @ViewBuilder field: () -> Field) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            field()
        }
    }

    @ViewBuilder
    private func statusLine(_ worker: MacLANService) -> some View {
        HStack(spacing: 6) {
            if worker.busy || worker.phase == .reconnecting {
                ProgressView().controlSize(.mini)
            }
            Text(worker.message)
                .font(.system(size: 11.5))
                .foregroundStyle(worker.phase == .ready ? SettingsPalette.positive(colorScheme) : .secondary)
        }
        .accessibilityIdentifier(worker === service.relay ? "lan-relay-status" : "lan-sharing-status")
    }

    @ViewBuilder
    private func connectionDetails(_ worker: MacLANService, title: String) -> some View {
        if let profile = worker.profile {
            SettingsRowDivider(leadingInset: 16)
            DisclosureGroup(title) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("地址")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(profile.relayURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 8) {
                        Button("复制连接密码") { copy(profile.secret) }
                            .controlSize(.small)
                        Button("显示配对二维码") { pairingCode = worker.pairing; showPairing = true }
                            .controlSize(.small)
                        Button("复制配对码") { if let code = worker.pairing { copy(code) } }
                            .controlSize(.small)
                        Button("在此 App 连接") { connect(profile.hostID, worker: worker) }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.top, 8)
            }
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
    }

    private func topologyBlock(_ title: String, topology: RelayTopology, worker: MacLANService, localHostID: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)
            RelayTopologyView(topology: topology, localHostID: localHostID, relayEndpoint: worker.profile?.relayURL) { connect($0, worker: worker) }
        }
    }

    private func load() {
        guard !loaded else { return }; loaded = true
        showRelayConfiguration = service.relay.phase == .stopped
        showSharingConfiguration = service.sharing.phase == .stopped
        if let relay = service.configuration.relay { localAddress = relay.address; localPort = String(relay.port); localPassword = relay.password }
        if let host = service.configuration.sharing {
            route = host.route
            if route == .remote { remoteAddress = host.endpoint.address; remotePort = String(host.endpoint.port); remotePassword = host.endpoint.password }
        }
        refreshAddresses()
    }

    private func refreshAddresses() {
        addresses = LANAddress.available()
        if localAddress.isEmpty { localAddress = addresses.first?.address ?? "" }
    }

    private func connect(_ host: String, worker: MacLANService) {
        guard let profile = worker.profile else { return }
        do { try model.connectTopologyHost(host, using: profile, topology: worker.topology); error = nil }
        catch { self.error = "保存连接失败：\(error.localizedDescription)" }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
