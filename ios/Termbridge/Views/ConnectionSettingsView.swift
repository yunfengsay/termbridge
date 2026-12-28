import SwiftUI

struct ConnectionSettingsView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject private var liveActivity = AgentLiveActivityManager.shared
  @AppStorage(SessionUIPreference.defaultsKey) private var sessionUI = SessionUIPreference.auto.rawValue
  @AppStorage(ThemePreference.defaultsKey) private var themePreference = ThemePreference.system.rawValue
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalTheme = TerminalThemePreset.auto.rawValue
  @AppStorage(GlobalBrainBackend.defaultsKey) private var globalBackend = GlobalBrainBackend.cloud.rawValue
  @AppStorage(GlobalBrainBackend.localModelDefaultsKey) private var globalLocalModel = LocalBrainModelOption.autoFollowMac.id
  @AppStorage("voice.provider") private var voiceProvider = "auto"
  @State private var profileID: UUID
  @State private var relayURL: String
  @State private var hostID: String
  @State private var hostName: String
  @State private var secret: String
  @State private var fingerprint: String
  @State private var profiles: [ConnectionSettings]
  @State private var error: String?
  @State private var showingPairing = false
  @State private var direct = false
  @State private var useTLS = false
  @State private var port = "7400"
  @State private var checking = false
  @State private var pendingTrust: ConnectionSettings?
  @State private var probeTask: Task<Void, Never>?
  @State private var otaTriggeredBundleID: String?
  @State private var otaInstallFeedback: String?

  let canCancel: Bool
  var otaUpdate: IOSOtaUpdateInfo? = nil
  var otaApps: [IOSOtaUpdateInfo] = []
  var isCheckingOta: Bool = false
  var otaStatusText: String? = nil
  var onCheckOta: (() -> Void)? = nil
  let onSave: () -> Void

  init(
    canCancel: Bool,
    settings: ConnectionSettings? = nil,
    otaUpdate: IOSOtaUpdateInfo? = nil,
    otaApps: [IOSOtaUpdateInfo] = [],
    isCheckingOta: Bool = false,
    otaStatusText: String? = nil,
    onCheckOta: (() -> Void)? = nil,
    onSave: @escaping () -> Void
  ) {
    let settings = settings ?? SettingsStore.load()
    _profileID = State(
      initialValue: settings.profileID == ConnectionSettings.defaults.profileID
        ? UUID() : settings.profileID)
    let url = URL(string: settings.relayURL)
    let lan = SettingsStore.profiles().isEmpty || settings.isDirectConnection
    _direct = State(initialValue: lan)
    _useTLS = State(initialValue: !SettingsStore.profiles().isEmpty && url?.scheme?.lowercased() == "wss")
    _port = State(initialValue: String(url?.port ?? 7400))
    _relayURL = State(initialValue: lan ? (SettingsStore.profiles().isEmpty ? "" : url?.host ?? "") : settings.relayURL)
    _hostID = State(initialValue: settings.hostID)
    _hostName = State(initialValue: settings.hostName)
    _secret = State(initialValue: settings.secret)
    _fingerprint = State(initialValue: settings.tlsFingerprint)
    _profiles = State(initialValue: SettingsStore.profiles())
    self.canCancel = canCancel
    self.otaUpdate = otaUpdate
    self.otaApps = otaApps
    self.isCheckingOta = isCheckingOta
    self.otaStatusText = otaStatusText
    self.onCheckOta = onCheckOta
    self.onSave = onSave
  }

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalTheme).resolve(for: colorScheme)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Picker(
            "主题",
            selection: Binding(
              get: { terminalTheme },
              set: { next in
                terminalTheme = next
                themePreference = ThemePreference.system.rawValue
              }
            )
          ) {
            ForEach(TerminalThemePreset.allCases) { preset in
              Text(preset.title).tag(preset.rawValue)
            }
          }
          .accessibilityIdentifier("appearance-theme-preference")
          Picker("默认会话视图", selection: $sessionUI) {
            ForEach(SessionUIPreference.allCases) { preference in
              Text(preference.title).tag(preference.rawValue)
            }
          }
          .accessibilityIdentifier("default-session-ui")
          Picker(
            "灵动岛",
            selection: Binding(
              get: { liveActivity.mode },
              set: { liveActivity.setMode($0) }
            )
          ) {
            ForEach(AgentLiveActivityMode.allCases) { option in
              Text(option.title).tag(option)
            }
          }
          .accessibilityIdentifier("live-activity-mode")
          if liveActivity.isEnabled && !liveActivity.systemActivitiesEnabled {
            Button("系统已关闭实时活动，点击前往开启", systemImage: "gearshape") {
              if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
              }
            }
            .font(.footnote)
            .foregroundStyle(.orange)
          }
        } header: { Text("界面") } footer: {
          Text("仅变化提醒（默认）：只在任务完成或需要审批时出现，2 分钟后自动收起，任务正常执行中不常驻、不费电。")
        }
        .listRowBackground(theme.appSurface)
        .onAppear { liveActivity.refreshAuthorizationStatus() }

        Section {
          HStack {
            Text("当前版本")
            Spacer()
            Text(currentAppVersionLabel)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
          if let otaUpdate {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text("OTA v\(otaUpdate.version) (Build \(otaUpdate.build))")
                  .font(.subheadline.weight(.medium))
                Spacer()
                if let sizeLabel = otaUpdate.sizeLabel {
                  Text(sizeLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
              }
              if let notes = otaUpdate.notes, !notes.isEmpty {
                Text(notes)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
              Button {
                triggerOtaInstall(otaUpdate)
              } label: {
                Label(
                  otaTriggeredBundleID == otaUpdate.bundleID
                    ? "已提交系统安装（返回桌面查看进度）"
                    : (otaUpdate.isNewer(thanBuild: currentBuildNumber) ? "立即安装新版（外网 OTA）" : "重新安装此 OTA 版本"),
                  systemImage: otaTriggeredBundleID == otaUpdate.bundleID
                    ? "checkmark.circle.fill"
                    : "arrow.down.circle.fill"
                )
                .frame(maxWidth: .infinity)
              }
              .buttonStyle(.borderedProminent)
              .padding(.top, 2)
              if let otaInstallFeedback, otaTriggeredBundleID == otaUpdate.bundleID {
                Text(otaInstallFeedback)
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            .padding(.vertical, 2)
          }
          if let onCheckOta {
            Button {
              onCheckOta()
            } label: {
              HStack {
                Label(isCheckingOta ? "正在检查…" : "检查外网 OTA 更新", systemImage: "arrow.clockwise")
                Spacer()
                if isCheckingOta {
                  ProgressView()
                }
              }
            }
            .disabled(isCheckingOta)
          }
          if let otaStatusText {
            Text(otaStatusText)
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } header: { Text("应用更新") }
        .listRowBackground(theme.appSurface)

        if !otherOtaApps.isEmpty {
          Section {
            ForEach(otherOtaApps) { app in
              HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(app.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                  HStack(spacing: 6) {
                    Text("v\(app.version) (\(app.build))")
                    if let size = app.sizeLabel { Text("· \(size)") }
                    let age = app.relativeUploadedText()
                    if !age.isEmpty { Text("· \(age)") }
                  }
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  if let notes = app.notes, !notes.isEmpty {
                    Text(notes)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(2)
                  }
                }
                Spacer(minLength: 8)
                Button(otaTriggeredBundleID == app.bundleID ? "已触发" : "安装") {
                  triggerOtaInstall(app)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
              }
              .padding(.vertical, 2)
            }
            if let otaInstallFeedback, otaTriggeredBundleID != currentBundleID {
              Text(otaInstallFeedback)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          } header: { Text("我的测试 App（外网 OTA）") }
          .listRowBackground(theme.appSurface)
        }

        Section {
          Picker("对话引擎", selection: $globalBackend) {
            ForEach(GlobalBrainBackend.allCases) { backend in
              Text(backend.title).tag(backend.rawValue)
            }
          }
          .accessibilityIdentifier("global-brain-backend")
          if globalBackend == GlobalBrainBackend.localAgy.rawValue {
            Picker("本机 Agy 模型", selection: $globalLocalModel) {
              ForEach(LocalBrainModelOption.curatedDefaults) { option in
                Text(option.label).tag(option.id)
              }
            }
            .accessibilityIdentifier("global-local-agy-model")
          }
          Picker("语音通话模型", selection: $voiceProvider) {
            Text("自动").tag("auto")
            Text("Qwen Omni").tag("bailian")
            Text("豆包").tag("volcengine")
          }
          .accessibilityIdentifier("voice-provider-preference")
        } header: { Text("Global 助手") } footer: {
          Text("切换为「本机 Agy」后，Global 对话直接由 Mac 本机 agy 执行；若本机 Agy 断开或不可用会直接报错，不会静默回退云端。")
        }
        .listRowBackground(theme.appSurface)

        if !profiles.isEmpty {
          Section("Mac profiles") {
            ForEach(profiles) { profile in
              Button { select(profile) } label: {
                HStack {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(profile.displayName).foregroundStyle(.primary)
                    Text(
                      profile.hostID.isEmpty
                        ? profile.routeSummary
                        : "\(profile.routeSummary) · \(profile.hostID)"
                    )
                      .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  }
                  Spacer()
                  if profile.profileID == profileID {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                  }
                }
              }
              .swipeActions {
                Button("Delete", systemImage: "trash", role: .destructive) {
                  delete(profile)
                }
              }
            }
          }
          .listRowBackground(theme.appSurface)
        }

        if let currentProfile = editingProfile, !currentProfile.alternateRoutes.isEmpty {
          Section {
            ForEach(Array(currentProfile.allRoutes.enumerated()), id: \.offset) { index, route in
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text(route.channelLabel)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                  Text(route.relayURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                Spacer()
                if index == 0 {
                  Text("默认")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                  Button("设为默认") {
                    switchPrimaryRoute(of: currentProfile, to: route)
                  }
                  .font(.caption)
                }
              }
              .swipeActions {
                if index > 0 {
                  Button("移除", role: .destructive) {
                    removeAlternateRoute(of: currentProfile, route: route)
                  }
                }
              }
            }
          } header: { Text("连接通道") } footer: {
            Text("同一局域网时自动优先内网直连，离开内网自动切换中继。")
          }
          .listRowBackground(theme.appSurface)
        }

        Section {
          Button("扫码或导入配对码", systemImage: "qrcode.viewfinder") {
            showingPairing = true
          }
          Button("新增连接", systemImage: "plus") { clearEditor() }
        } footer: {
          Text("配对码包含连接所需的信息。新增连接不会覆盖其他 Mac。")
        }
        .listRowBackground(theme.appSurface)

        Section("Profile") {
          TextField("Mac name", text: $hostName)
          Picker("连接方式", selection: Binding(get: { direct }, set: switchMode)) {
            Text("内网直连").tag(true)
            Text("服务器地址").tag(false)
          }
          TextField(direct ? "内网 IP，例如 192.168.1.20" : "wss://服务器地址", text: $relayURL)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
          if direct { TextField("端口", text: $port).keyboardType(.numberPad) }
          TextField("Host ID (optional while pairing)", text: $hostID)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        .listRowBackground(theme.appSurface)

        Section {
          SecureField("Shared secret", text: $secret)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          if direct {
            DisclosureGroup("高级连接选项") {
              Toggle("兼容旧版 TLS 服务", isOn: $useTLS)
              if useTLS { fingerprintField }
            }
          } else { fingerprintField }
        } header: { Text("Security") } footer: {
          Text("Secrets are stored per profile in this device’s Keychain.")
        }
        .listRowBackground(theme.appSurface)

        if relayURL.lowercased().hasPrefix("ws://") {
          Section {
            Label("Plain ws:// exposes terminal traffic. Use it only on a trusted LAN.",
              systemImage: "exclamationmark.shield.fill").foregroundStyle(.orange)
          }
          .listRowBackground(theme.appSurface)
        }
        if let error {
          Section { Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red) }
            .listRowBackground(theme.appSurface)
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.appBackground)
      .disabled(checking || pendingTrust != nil)
      .onDisappear { probeTask?.cancel() }
      .alert("确认内网 Mac 的证书", isPresented: Binding(get: { pendingTrust != nil }, set: { if !$0 { pendingTrust = nil } })) {
        Button("核对一致，连接") { if let candidate = pendingTrust { persist(candidate) }; pendingTrust = nil }
        Button("取消", role: .cancel) { pendingTrust = nil }
      } message: {
        Text("请与 Mac 内网服务页面的 SHA-256 指纹核对：\n\n\(pendingTrust?.relayURL ?? "")\n\(pendingTrust?.tlsFingerprint ?? "")")
      }
      .navigationTitle("设置")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(theme.appChrome, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
      .toolbar {
        if canCancel {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(checking ? "读取证书…" : "保存并连接", action: save).fontWeight(.semibold).disabled(checking)
        }
      }
      .interactiveDismissDisabled(!canCancel)
      .sheet(isPresented: $showingPairing) {
        PairingImportView {
          profiles = SettingsStore.profiles()
          loadActive()
          onSave()
          showingPairing = false
          DispatchQueue.main.async { dismiss() }
        }
      }
    }
    .preferredColorScheme(TerminalThemePreset.from(rawValue: terminalTheme).preferredColorScheme)
    .tint(TerminalThemePreset.from(rawValue: terminalTheme) == .auto ? Color(uiColor: .systemBlue) : TerminalThemePreset.from(rawValue: terminalTheme).accentColor)
  }

  private var currentBundleID: String {
    Bundle.main.bundleIdentifier ?? "com.termbridge.ios"
  }

  private var otherOtaApps: [IOSOtaUpdateInfo] {
    otaApps.filter { $0.bundleID != currentBundleID }
  }

  private func triggerOtaInstall(_ app: IOSOtaUpdateInfo) {
    otaTriggeredBundleID = app.bundleID
    otaInstallFeedback = "正在拉起 iOS 系统安装「\(app.title)」…"
    if let itms = app.itmsURL {
      UIApplication.shared.open(itms, options: [:]) { accepted in
        DispatchQueue.main.async {
          if accepted {
            otaInstallFeedback = "已提交系统后台下载「\(app.title)」，请确认弹窗后返回桌面查看图标进度。"
          } else if let web = app.installURL {
            otaInstallFeedback = "系统未直接接管，已打开 Safari 安装页。"
            UIApplication.shared.open(web)
          } else {
            otaInstallFeedback = "无法拉起系统安装，请重新检查外网 OTA。"
          }
        }
      }
    } else if let web = app.installURL {
      otaInstallFeedback = "已打开 Safari 安装页。"
      UIApplication.shared.open(web)
    }
  }

  private var currentBuildNumber: String {
    Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
  }

  private var currentAppVersionLabel: String {
    let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    return "v\(ver) (Build \(currentBuildNumber))"
  }

  private var editingProfile: ConnectionSettings? {
    profiles.first { $0.profileID == profileID }
  }

  private func select(_ profile: ConnectionSettings) {
    guard SettingsStore.select(profile.profileID) else { return }
    RouteSelectionCache.shared.reset()
    populate(profile)
    onSave()
  }

  private func switchPrimaryRoute(of profile: ConnectionSettings, to route: ConnectionRoute) {
    let switched = profile.switchingRoute(to: route)
    SettingsStore.save(switched)
    RouteSelectionCache.shared.reset()
    profiles = SettingsStore.profiles()
    populate(switched)
    onSave()
  }

  private func removeAlternateRoute(of profile: ConnectionSettings, route: ConnectionRoute) {
    let updated = profile.removingAlternateRoute(route)
    SettingsStore.save(updated)
    RouteSelectionCache.shared.reset()
    profiles = SettingsStore.profiles()
    populate(updated)
    onSave()
  }

  private func delete(_ profile: ConnectionSettings) {
    let selected = SettingsStore.remove(profile.profileID)
    profiles = SettingsStore.profiles()
    if let selected { populate(selected) } else { clearEditor() }
    onSave()
  }

  private func clearEditor() {
    profileID = UUID()
    relayURL = ""; direct = true; useTLS = false; port = "7400"
    hostID = ""
    hostName = ""
    secret = ""
    fingerprint = ""
    error = nil
  }

  private func loadActive() {
    let active = SettingsStore.load()
    populate(active)
  }

  private func populate(_ settings: ConnectionSettings) {
    profileID = settings.profileID
    let url = URL(string: settings.relayURL)
    direct = settings.isDirectConnection
    useTLS = url?.scheme?.lowercased() == "wss"
    relayURL = direct ? url?.host ?? "" : settings.relayURL
    port = String(url?.port ?? 7400)
    hostID = settings.hostID
    hostName = settings.hostName
    secret = settings.secret
    fingerprint = settings.tlsFingerprint
    error = nil
  }

  private func save() {
    let endpoint: String
    do { endpoint = direct ? try LANConnection.endpoint(address: relayURL, port: port, useTLS: useTLS) : relayURL }
    catch { self.error = error.localizedDescription; return }
    let existingAlternates = editingProfile?.alternateRoutes ?? []
    let settings = ConnectionSettings(
      profileID: profileID, relayURL: endpoint, hostID: hostID, secret: secret,
      tlsFingerprint: direct && !useTLS ? "" : fingerprint, hostName: hostName, mode: direct ? .direct : .relay,
      alternateRoutes: existingAlternates)
    if let validation = settings.validationError { error = validation; return }
    if direct && !(1...256).contains(secret.count) { error = "连接密码须为 1–256 个字符。"; return }
    guard direct && useTLS && settings.normalizedFingerprint.isEmpty else { persist(settings); return }
    checking = true
    probeTask = Task { @MainActor in
      defer { checking = false }
      do {
        let pin = try await LANConnection.probe(endpoint)
        guard !Task.isCancelled else { return }
        var trusted = settings; trusted.tlsFingerprint = pin; pendingTrust = trusted
      } catch { if !Task.isCancelled { self.error = "无法读取证书，请确认 IP、端口和 Mac 内网服务已开启。" } }
    }
  }
  private func switchMode(_ value: Bool) {
    if value, LANConnection.isDirectEndpoint(relayURL), let url = URL(string: relayURL) {
      useTLS = url.scheme?.lowercased() == "wss"
      relayURL = url.host ?? ""; port = String(url.port ?? 7400)
    } else if !value, let endpoint = try? LANConnection.endpoint(address: relayURL, port: port, useTLS: useTLS) {
      relayURL = endpoint
    }
    direct = value
  }
  private var fingerprintField: some View {
    TextField("TLS SHA-256 fingerprint", text: $fingerprint, axis: .vertical)
      .font(.system(.footnote, design: .monospaced))
      .textInputAutocapitalization(.never).autocorrectionDisabled()
  }
  private func persist(_ settings: ConnectionSettings) {
    SettingsStore.save(settings)
    RouteSelectionCache.shared.reset()
    profiles = SettingsStore.profiles()
    error = nil
    onSave()
    dismiss()
  }
}
