import SwiftUI
import WebKit

private final class DesktopControls: ObservableObject {
  struct Display: Identifiable { let id: Int; let name: String }
  @Published var displays: [Display] = []
  @Published var displayID = 0
  @Published var connected = false
  @Published var retry = false
  @Published var autoReconnecting = false
  @Published var reconnectAttempt = 0
  @Published var fps = 60
  @Published var qualityPreset: RemoteDesktopQualityPreset = .smooth
  @Published var streamWidth = 0
  @Published var streamHeight = 0
  @Published var zoom = 100
  @Published var drag = false
  @Published var scroll = true
  @Published var backend = "auto"
  @Published var video = false
  @Published var codec: String?
  @Published var telemetry = RemoteDesktopTelemetry.parse(status: "正在连接桌面…", codec: nil, isVideo: false)
  @Published var needsLogin = false
  @Published var needsUsername = true
  @Published var loginNotice: String?
  @Published var status = "正在连接桌面…"
  var qualityTier: RemoteDesktopQualityTier { RemoteDesktopQualityTier.resolve(fps) }
  var send: ((String, Any?) -> Void)?

  func update(_ value: [String: Any]) {
    displays = (value["displays"] as? [[String: Any]] ?? []).compactMap { d in
      guard let id = d["id"] as? Int, let name = d["name"] as? String else { return nil }
      return Display(id: id, name: name)
    }
    backend = value["backend"] as? String ?? "auto"
    displayID = value["displayId"] as? Int ?? 0
    connected = value["connected"] as? Bool ?? false
    retry = value["retry"] as? Bool ?? false
    if connected {
      autoReconnecting = false
      reconnectAttempt = 0
    }
    if retry { needsLogin = false }
    let rawFps = value["fps"] as? Int ?? 60
    fps = RemoteDesktopQualityTier.resolve(rawFps).fps
    qualityPreset = RemoteDesktopQualityPreset.resolve(
      rawPreset: value["quality"] as? String,
      fallbackFPS: fps
    )
    streamWidth = value["width"] as? Int ?? streamWidth
    streamHeight = value["height"] as? Int ?? streamHeight
    zoom = value["zoom"] as? Int ?? 100
    drag = value["drag"] as? Bool ?? false
    scroll = value["scroll"] as? Bool ?? true
    video = value["video"] as? Bool ?? false
    codec = value["codec"] as? String
    status = value["status"] as? String ?? ""
    telemetry = RemoteDesktopTelemetry.parse(
      status: status,
      codec: codec,
      isVideo: video,
      width: streamWidth,
      height: streamHeight
    )
  }
}

struct RemoteDesktopScreen: View {
  let settings: ConnectionSettings
  @StateObject private var controls = DesktopControls()
  @State private var showKeyboard = false
  @State private var text = ""
  @State private var username = ""
  @State private var password = ""
  @State private var rememberPassword = true
  @State private var forceLandscape = false
  @State private var showLandscapeHUD = true
  @FocusState private var typing: Bool
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    GeometryReader { proxy in
      let isLandscape = proxy.size.width > proxy.size.height
      ZStack {
        RemoteDesktopWebView(settings: settings, active: scenePhase == .active, controls: controls)
          .background(Color(uiColor: .systemBackground))
          .ignoresSafeArea(edges: isLandscape ? .all : [])

        if !controls.connected && (controls.retry || controls.autoReconnecting) {
          reconnectOverlay
        }

        if isLandscape {
          landscapeOverlay
        }
      }
      .safeAreaInset(edge: .top, spacing: 0) {
        if !isLandscape {
          topSpaceBar
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if !isLandscape {
          portraitBottomBar
        }
      }
      .toolbar(isLandscape ? .hidden : .visible, for: .navigationBar)
      .statusBarHidden(isLandscape)
      .onChange(of: isLandscape) { _, nowLandscape in
        if nowLandscape { showLandscapeHUD = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
          controls.send?("fit", nil)
        }
      }
    }
    .sheet(isPresented: $controls.needsLogin) {
      NavigationStack {
        Form {
          Section {
            if controls.needsUsername { TextField("Mac 用户名", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled() }
            SecureField("密码", text: $password)
            Toggle("记住密码", isOn: $rememberPassword)
          } footer: { Text("验证成功后保存在此设备的钥匙串中，仅用于这台 Mac 的当前连接。") }
        }
        .navigationTitle("登录 Mac").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("取消") { controls.needsLogin = false; password = ""; username = ""; controls.send?("cancelLogin", nil) }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("登录") {
              controls.send?("credentials", ["username": username.trimmingCharacters(in: .whitespacesAndNewlines), "password": password, "remember": rememberPassword])
              controls.needsLogin = false; password = ""; username = ""
            }.disabled(password.isEmpty)
          }
        }
      }.presentationDetents([.medium]).interactiveDismissDisabled()
    }
    .alert("桌面密码", isPresented: Binding(get: { controls.loginNotice != nil }, set: { if !$0 { controls.loginNotice = nil } })) {
      Button("好") { controls.loginNotice = nil }
    } message: { Text(controls.loginNotice ?? "") }
    .onDisappear {
      password = ""; username = ""
      if forceLandscape {
        forceLandscape = false
        AppOrientationController.requestPortraitAndUnlock()
      } else {
        AppOrientationController.unlockAll()
      }
    }
    .onChange(of: scenePhase) { _, phase in if phase != .active { controls.needsLogin = false; password = ""; username = "" } }
    .navigationTitle("查看桌面")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarLeading) { Button("完成") { dismiss() } }
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button {
          toggleLandscape(currentlyLandscape: false)
        } label: {
          Image(systemName: "rectangle.landscape.rotate")
        }
        .accessibilityLabel("横屏查看")
        Button {
          controls.send?("reconnect", nil)
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .accessibilityLabel("重新连接")
      }
    }
    .onChange(of: controls.connected) { _, connected in if !connected { showKeyboard = false; typing = false; text = ""; password = ""; username = "" } }
    .tint(Color(uiColor: .systemBlue))
  }

  private func toggleLandscape(currentlyLandscape: Bool) {
    if currentlyLandscape || forceLandscape {
      forceLandscape = false
      AppOrientationController.requestPortraitAndUnlock()
    } else {
      forceLandscape = true
      AppOrientationController.requestLandscape()
    }
  }

  private var topSpaceBar: some View {
    HStack(spacing: 20) {
      Menu {
        Picker("显示器", selection: Binding(get: { controls.displayID }, set: { controls.send?("display", $0) })) {
          ForEach(controls.displays) { display in Text(display.name).tag(display.id) }
        }
      } label: {
        Label(controls.displays.first { $0.id == controls.displayID }?.name ?? "显示器", systemImage: "display")
          .lineLimit(1)
      }
      .disabled(!controls.connected || controls.displays.isEmpty)
      Spacer(minLength: 8)
      Button("上一个桌面", systemImage: "chevron.left") { controls.send?("previous", nil) }.labelStyle(.iconOnly)
      Button("所有桌面", systemImage: "rectangle.3.group") { controls.send?("overview", nil) }.labelStyle(.iconOnly)
      Button("下一个桌面", systemImage: "chevron.right") { controls.send?("next", nil) }.labelStyle(.iconOnly)
    }
    .disabled(!controls.connected)
    .padding(.horizontal, 20).frame(minHeight: 48).background(.bar)
  }

  private var portraitBottomBar: some View {
    VStack(spacing: 10) {
      if showKeyboard {
        keyboardInputRow
      }
      HStack(spacing: 14) {
        Button { controls.send?("drag", nil) } label: {
          Label("拖动", systemImage: controls.drag ? "hand.draw.fill" : "hand.draw")
        }.disabled(!controls.connected).accessibilityValue(controls.drag ? "开启" : "关闭")
        Button("\(controls.zoom)%") { controls.send?("fit", nil) }.disabled(!controls.connected)
          .accessibilityLabel("适合屏幕，当前 \(controls.zoom)%")
        Menu {
          Picker(
            "画质与流量模式",
            selection: Binding(
              get: { controls.qualityPreset },
              set: { controls.send?("quality", $0.rawValue) }
            )
          ) {
            ForEach(RemoteDesktopQualityPreset.allCases) { preset in
              Text(preset.menuTitle).tag(preset)
            }
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "speedometer")
            Text(controls.qualityPreset.shortLabel)
              .font(.caption.monospacedDigit().weight(.medium))
          }
        }
        .disabled(!controls.connected)
        .accessibilityLabel("切换画质与流量模式")
        Spacer(minLength: 0)
        Button("横屏", systemImage: "rectangle.landscape.rotate") {
          toggleLandscape(currentlyLandscape: false)
        }
        .labelStyle(.iconOnly)
        .accessibilityLabel("横屏查看")
        Button("键盘", systemImage: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
          showKeyboard.toggle(); typing = showKeyboard
        }.labelStyle(.iconOnly).disabled(!controls.connected)
        moreActionsMenu
      }.frame(minHeight: 32)
      if controls.connected {
        HStack(spacing: 8) {
          Circle().fill(Color.blue).frame(width: 6, height: 6)
          Text(controls.telemetry.compactReadout)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 0)
        }
      }
    }.padding(.horizontal, 20).padding(.vertical, 10).background(.bar)
  }

  private var landscapeOverlay: some View {
    VStack {
      HStack {
        Spacer()
        if showLandscapeHUD {
          HStack(spacing: 14) {
            Button { dismiss() } label: {
              Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
            }
            .accessibilityLabel("退出桌面")

            Button { toggleLandscape(currentlyLandscape: true) } label: {
              Image(systemName: "rectangle.portrait.rotate")
                .font(.system(size: 14, weight: .medium))
            }
            .accessibilityLabel("切回竖屏")

            Divider().frame(height: 16)

            Button { controls.send?("drag", nil) } label: {
              Image(systemName: controls.drag ? "hand.draw.fill" : "hand.draw")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(controls.drag ? Color.accentColor : .primary)
            }
            .disabled(!controls.connected)
            .accessibilityLabel("拖动模式")

            Button("\(controls.zoom)%") { controls.send?("fit", nil) }
              .font(.caption.monospacedDigit().weight(.medium))
              .disabled(!controls.connected)

            Button {
              showKeyboard.toggle(); typing = showKeyboard
            } label: {
              Image(systemName: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard")
                .font(.system(size: 14, weight: .medium))
            }
            .disabled(!controls.connected)
            .accessibilityLabel("键盘")

            moreActionsMenu

            Button {
              withAnimation(.easeOut(duration: 0.18)) { showLandscapeHUD = false }
            } label: {
              Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            }
            .accessibilityLabel("收起工具栏")
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .background(.ultraThinMaterial, in: Capsule())
          .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
          .shadow(color: .black.opacity(0.24), radius: 10, y: 3)
        } else {
          Button {
            withAnimation(.easeOut(duration: 0.18)) { showLandscapeHUD = true }
          } label: {
            Image(systemName: "slider.horizontal.3")
              .font(.system(size: 14, weight: .semibold))
              .frame(width: 34, height: 34)
              .background(.ultraThinMaterial, in: Circle())
              .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
          }
          .accessibilityLabel("展开工具栏")
        }
      }
      .padding(.top, 10)
      .padding(.trailing, 14)

      Spacer()

      if showKeyboard {
        keyboardInputRow
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
          .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
          .padding(.horizontal, 24)
          .padding(.bottom, 10)
      }
    }
  }

  private var keyboardInputRow: some View {
    HStack {
      TextField("输入文字，支持中文", text: $text).textFieldStyle(.roundedBorder)
        .focused($typing).submitLabel(.send).onSubmit(submit)
      Button("发送", systemImage: "arrow.up.circle.fill", action: submit).labelStyle(.iconOnly)
        .disabled(text.isEmpty || !controls.connected)
    }
  }

  private var moreActionsMenu: some View {
    Menu {
      Picker("画质与流量模式", selection: Binding(get: { controls.qualityPreset }, set: { controls.send?("quality", $0.rawValue) })) {
        ForEach(RemoteDesktopQualityPreset.allCases) { preset in
          Text(preset.menuTitle).tag(preset)
        }
      }
      if !controls.displays.isEmpty {
        Picker("显示器", selection: Binding(get: { controls.displayID }, set: { controls.send?("display", $0) })) {
          ForEach(controls.displays) { display in Text(display.name).tag(display.id) }
        }
      }
      if controls.video {
        Divider()
        Picker("硬件解码编码器", selection: Binding(
          get: { (controls.codec ?? "hevc").lowercased() == "h264" ? "h264" : "hevc" },
          set: { controls.send?("codec", $0) }
        )) {
          Text("HEVC 硬件解码（更省流更清晰）").tag("hevc")
          Text("H.264 硬件解码（低延迟兼容）").tag("h264")
        }
        Button("刷新清晰画面（强制关键帧）", systemImage: "sparkles") {
          controls.send?("keyframe", nil)
        }
      }
      Divider()
      Picker("连接方式", selection: Binding(get: { controls.backend }, set: { controls.send?("backend", $0) })) {
        Text("自动连接").tag("auto")
        Text("直接桌面 · 区域高亮").tag("native")
        Text("系统共享 · 锁屏控制").tag("system")
      }
      Button("重新连接", systemImage: "arrow.clockwise") { controls.send?("reconnect", nil) }
      Button("忘记桌面密码", systemImage: "key.slash") { controls.send?("forgetCredentials", nil) }
      Divider()
      Toggle("双指滚动", isOn: Binding(get: { controls.scroll }, set: { _ in controls.send?("scrollMode", nil) }))
      Divider()
      Button("Esc") { controls.send?("key", 53) }
      Button("Tab") { controls.send?("key", 48) }
      Button("删除") { controls.send?("key", 51) }
      Button("Enter") { controls.send?("key", 36) }
    } label: { Label("更多操作", systemImage: "ellipsis") }.labelStyle(.iconOnly)
  }

  private var reconnectOverlay: some View {
    VStack(spacing: 14) {
      if controls.autoReconnecting {
        ProgressView()
          .controlSize(.large)
        Text("正在自动重连（\(controls.reconnectAttempt)/\(RemoteDesktopReconnectPolicy.maxAutoAttempts)）…")
          .font(.headline)
      } else {
        Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
          .font(.system(size: 38))
          .foregroundStyle(.secondary)
        Text("桌面连接已中断")
          .font(.headline)
      }
      Text(RemoteDesktopReconnectPolicy.friendlyReason(controls.status))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 280)
      Button(controls.autoReconnecting ? "立即重连" : "重新连接", systemImage: "arrow.clockwise") {
        controls.send?("reconnect", nil)
      }
      .buttonStyle(.borderedProminent)
    }
    .padding(24)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .padding(.horizontal, 24)
  }

  private func submit() {
    guard controls.connected, !text.isEmpty else { return }
    controls.send?("text", text); text = ""
  }
}

private struct RemoteDesktopWebView: UIViewRepresentable {
  let settings: ConnectionSettings
  let active: Bool
  @ObservedObject var controls: DesktopControls
  func makeCoordinator() -> Coordinator { Coordinator(settings: settings, controls: controls) }
  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(context.coordinator, name: "desktop")
    let web = WKWebView(frame: .zero, configuration: config)
    web.navigationDelegate = context.coordinator
    web.scrollView.isScrollEnabled = false
    web.scrollView.bounces = false
    web.scrollView.bouncesZoom = false
    web.scrollView.minimumZoomScale = 1.0
    web.scrollView.maximumZoomScale = 1.0
    web.scrollView.pinchGestureRecognizer?.isEnabled = false
    web.scrollView.contentInsetAdjustmentBehavior = .never
    web.scrollView.delegate = context.coordinator
    web.isOpaque = false
    web.backgroundColor = .systemBackground
    web.scrollView.backgroundColor = .systemBackground
    context.coordinator.web = web
    web.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak coordinator = context.coordinator] (_: WKWebView, _: UITraitCollection) in
      coordinator?.configureAppearance()
    }
    if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Desktop") {
      context.coordinator.baseURL = url.deletingLastPathComponent()
      web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
    return web
  }
  func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.setActive(active); context.coordinator.configureAppearance() }
  static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
    coordinator.setActive(false)
    view.scrollView.delegate = nil
    view.configuration.userContentController.removeScriptMessageHandler(forName: "desktop")
    view.navigationDelegate = nil
  }

  final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, UIScrollViewDelegate, TermbridgeClientListener {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { nil }
    weak var web: WKWebView?
    var baseURL: URL?
    private let controls: DesktopControls
    private var settings: ConnectionSettings
    private var client: TermbridgeClient?
    private var active = false
    private var loaded = false
    private var ready = false
    private var started = false
    private var autoReconnectAttempt = 0
    private var autoReconnectWork: DispatchWorkItem?
    private var loginRequestID: String?
    private var pendingCredentials: DesktopLoginCredentials?
    private var rememberLogin = false
    private var usedSavedLogin = false
    private var credentialStore: DesktopCredentialStore { DesktopCredentialStore(settings: settings) }

    private func clearLoginAttempt() {
      loginRequestID = nil; pendingCredentials = nil; rememberLogin = false; usedSavedLogin = false
    }

    private func cancelAutoReconnect() {
      autoReconnectWork?.cancel()
      autoReconnectWork = nil
    }

    private func scheduleAutoReconnectIfEligible(reason: String) {
      guard active,
        RemoteDesktopReconnectPolicy.shouldAutoReconnect(reason: reason, attempt: autoReconnectAttempt)
      else {
        controls.autoReconnecting = false
        return
      }
      cancelAutoReconnect()
      let delay = RemoteDesktopReconnectPolicy.delaySeconds(forAttempt: autoReconnectAttempt)
      autoReconnectAttempt += 1
      controls.autoReconnecting = true
      controls.reconnectAttempt = autoReconnectAttempt
      controls.status = reason
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.active else { return }
        self.connect(resetBackoff: false)
      }
      autoReconnectWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func submitLogin(_ credentials: DesktopLoginCredentials, remember: Bool) {
      guard let requestID = loginRequestID, active else { return }
      pendingCredentials = credentials; rememberLogin = remember
      if !remember { credentialStore.clear() }
      evaluate("ui", ["action": "credentials", "requestId": requestID,
        "value": ["username": credentials.username, "password": credentials.password]])
    }

    init(settings: ConnectionSettings, controls: DesktopControls) {
      self.settings = settings; self.controls = controls
      super.init()
      controls.send = { [weak self] action, value in
        guard let self else { return }
        if action == "reconnect" {
          self.connect(resetBackoff: true)
          return
        }
        if action == "credentials", let fields = value as? [String: Any],
          let username = fields["username"] as? String, let password = fields["password"] as? String {
          self.submitLogin(DesktopLoginCredentials(username: username, password: password), remember: fields["remember"] as? Bool ?? true)
          return
        }
        if action == "forgetCredentials" {
          self.credentialStore.clear(); self.pendingCredentials = nil; self.rememberLogin = false
          self.controls.loginNotice = "已忘记此连接的桌面密码，下次连接时重新输入。"
          return
        }
        if action == "quality", let raw = value as? String,
          let preset = RemoteDesktopQualityPreset(rawValue: raw)
        {
          UserDefaults.standard.set(preset.rawValue, forKey: RemoteDesktopQualityPreset.defaultsKey)
          UserDefaults.standard.set(preset.fps, forKey: RemoteDesktopQualityTier.defaultsKey)
        }
        if action == "fps", let fps = value as? Int, [15, 30, 60].contains(fps) {
          UserDefaults.standard.set(fps, forKey: RemoteDesktopQualityTier.defaultsKey)
        }
        var message: [String: Any] = ["action": action]
        if let value { message["value"] = value }
        self.evaluate("ui", message)
      }
    }

    private var appearance: String?
    func configureAppearance() {
      guard loaded, let web else { return }
      let dark = web.traitCollection.userInterfaceStyle == .dark
      let key = dark ? "dark" : "light"
      guard appearance != key else { return }; appearance = key
      func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: web.traitCollection).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
      }
      let savedFPS = UserDefaults.standard.integer(forKey: RemoteDesktopQualityTier.defaultsKey)
      let initialPreset = RemoteDesktopQualityPreset.resolve(
        rawPreset: UserDefaults.standard.string(forKey: RemoteDesktopQualityPreset.defaultsKey),
        fallbackFPS: [15, 30, 60].contains(savedFPS) ? savedFPS : 60
      )
      evaluate("configure", [
        "fps": initialPreset.fps,
        "quality": initialPreset.rawValue,
        "nativeControls": true,
        "appearance": key,
        "background": hex(.systemBackground),
        "foreground": hex(.label),
        "muted": hex(.secondaryLabel),
        "accent": hex(.systemBlue),
      ])
    }

    func setActive(_ value: Bool) {
      guard value != active else { return }
      active = value
      if value { connect(resetBackoff: true) }
      else {
        cancelAutoReconnect()
        clearLoginAttempt()
        controls.autoReconnecting = false
        client?.disconnect(); client = nil; ready = false; started = false
        web?.evaluateJavaScript("window.Desktop?.disconnected()")
      }
    }

    private func connect(resetBackoff: Bool) {
      guard active else { return }
      cancelAutoReconnect()
      if resetBackoff {
        autoReconnectAttempt = 0
        controls.reconnectAttempt = 0
        controls.autoReconnecting = false
      }
      clearLoginAttempt()
      client?.disconnect(); ready = false; started = false
      let next = TermbridgeClient(settings: settings, listener: self)
      client = next; next.connect()
    }

    private func startViewer() {
      guard active, loaded, ready, !started, !settings.hostID.isEmpty else { return }
      started = true
      evaluate("start", ["hostId": settings.hostID, "secret": settings.secret, "deviceId": UIDevice.current.identifierForVendor?.uuidString ?? settings.profileID.uuidString])
    }

    private func evaluate(_ method: String, _ value: [String: Any]) {
      guard let data = try? JSONSerialization.data(withJSONObject: value), let json = String(data: data, encoding: .utf8) else { return }
      web?.evaluateJavaScript("window.Desktop?.\(method)(\(json))")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
      guard message.frameInfo.isMainFrame, let fields = message.body as? [String: Any], let type = fields["t"] as? String else { return }
      if type == "desktop_loaded" { loaded = true; appearance = nil; configureAppearance(); startViewer(); return }
      if type == "desktop_state" {
        controls.update(fields)
        if fields["connected"] as? Bool == true {
          autoReconnectAttempt = 0
          cancelAutoReconnect()
        } else if fields["retry"] as? Bool == true, !controls.autoReconnecting {
          let reason = fields["status"] as? String ?? "桌面连接已断开"
          scheduleAutoReconnectIfEligible(reason: reason)
        }
        return
      }
      if type == "desktop_credentials", active {
        guard let requestID = fields["requestId"] as? String, !requestID.isEmpty, requestID != loginRequestID else { return }
        clearLoginAttempt(); loginRequestID = requestID
        if let saved = credentialStore.load() { usedSavedLogin = true; submitLogin(saved, remember: true) }
        else { controls.needsUsername = fields["username"] as? Bool ?? true; controls.needsLogin = true }
        return
      }
      if type == "desktop_auth" {
        guard fields["requestId"] as? String == loginRequestID else { return }
        switch fields["state"] as? String {
        case "authenticated":
          if rememberLogin, let credentials = pendingCredentials {
            do { try credentialStore.save(credentials) }
            catch { controls.loginNotice = "连接已成功，但密码未能保存到钥匙串。" }
          }
          clearLoginAttempt()
        case "rejected": if usedSavedLogin { credentialStore.clear() }; clearLoginAttempt()
        case "closed": clearLoginAttempt()
        default: break
        }
        return
      }
      if type == "desktop_reconnect" { connect(resetBackoff: true); return }
      guard active, ready, [RemoteDesktopProtocol.open, RemoteDesktopProtocol.data].contains(type),
            let bytes = try? JSONSerialization.data(withJSONObject: fields), bytes.count < 90_000 else { return }
      var wire: [String: MessagePackValue] = [:]
      for (key, value) in fields {
        if let string = value as? String { wire[key] = .string(string) }
        else if let number = value as? NSNumber { wire[key] = .int(number.int64Value) }
      }
      if client?.sendControl(wire) != true { web?.evaluateJavaScript("window.Desktop?.disconnected()") }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
      guard let url = navigationAction.request.url, url.isFileURL, let baseURL,
            url.deletingLastPathComponent().standardizedFileURL == baseURL.standardizedFileURL,
            url.lastPathComponent == "index.html" else { decisionHandler(.cancel); return }
      decisionHandler(.allow)
    }

    func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
      guard self.client === client else { return }
      switch state {
      case .failed(let message):
        ready = false; started = false
        web?.evaluateJavaScript("window.Desktop?.disconnected()")
        scheduleAutoReconnectIfEligible(reason: message)
      case .disconnected:
        ready = false; started = false
        web?.evaluateJavaScript("window.Desktop?.disconnected()")
        scheduleAutoReconnectIfEligible(reason: "网络波动，正在尝试恢复连接")
      default: break
      }
    }

    func clientIsReady(_ client: TermbridgeClient) {
      guard self.client === client, active else { return }
      ready = true
      startViewer()
    }

    func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
      guard self.client === client, active else { return }
      if message.type == "host_list_result", settings.hostID.isEmpty, let id = message.string("selectedHostId") { settings.hostID = id; startViewer() }
      if message.type == RemoteDesktopProtocol.closed {
        let reason = message.string("reason") ?? "Desktop capture stopped"
        evaluate("receive", ["t": RemoteDesktopProtocol.closed, "id": message.string("id") ?? "", "reason": reason])
        scheduleAutoReconnectIfEligible(reason: reason)
        return
      }
      guard [RemoteDesktopProtocol.ready, RemoteDesktopProtocol.data].contains(message.type) else { return }
      var fields: [String: Any] = [:]
      for (key, value) in message.fields {
        if let string = value.stringValue { fields[key] = string }
        else if let number = value.intValue { fields[key] = number }
      }
      evaluate("receive", fields)
    }

    func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
  }
}
