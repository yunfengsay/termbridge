import SwiftUI

struct SessionListView: View {
  @StateObject private var model = SessionListViewModel()
  @State private var sidebarItem: SidebarItem?
  @State private var terminalPath = NavigationPath()
  @State private var showSettings = !SettingsStore.isConfigured
  @State private var showNewSession = false
  @State private var showDesktop = false
  @State private var showRemoteBrowser = false
  @State private var remoteBrowserInitialURL: URL?
  @State private var showPhoneActions = false
  @State private var callPresentationID: UUID?
  @State private var editingProfile: ConnectionSettings?
  @State private var killCandidate: SessionInfo?
  @State private var routeError: String?

  var body: some View {
    NavigationSplitView {
      sidebar
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
    } detail: {
      NavigationStack(path: $terminalPath) {
        Group {
          if sidebarItem == .global {
            GlobalConversationView(
              callPresentationID: callPresentationID,
              phoneActions: model.phoneActions
            ) { sessionID, displayName, source in
              terminalPath.append(
                TerminalRoute.attach(sessionID: sessionID, displayName: displayName, source: source))
            }
            .id(model.activeProfile.profileID)
          } else {
            SessionsPane(
              model: model, open: { terminalPath.append(TerminalRoute.attach($0)) },
              showSettings: { showSettings = true }, showNew: { showNewSession = true },
              showPhoneActions: { showPhoneActions = true },
              kill: { killCandidate = $0 })
          }
        }
        .navigationDestination(for: TerminalRoute.self) { SessionScreen(route: $0) }
        .navigationDestination(for: ReviewRoute.self) { ReviewScreen(route: $0) }
        .toolbar {
          ToolbarItemGroup(placement: .topBarTrailing) {
            Button("远程浏览器", systemImage: "safari") {
              remoteBrowserInitialURL = nil
              showRemoteBrowser = true
            }
            Button("查看桌面", systemImage: "display") { showDesktop = true }
          }
        }
      }
    }
    .navigationSplitViewStyle(.balanced)
    .fullScreenCover(isPresented: $showDesktop) {
      NavigationStack { RemoteDesktopScreen(settings: model.activeProfile) }
    }
    .fullScreenCover(isPresented: $showRemoteBrowser) {
      RemoteBrowserScreen(settings: model.activeProfile, initialURL: remoteBrowserInitialURL)
    }
    .sheet(isPresented: $showPhoneActions) {
      PhoneActionsView(center: model.phoneActions)
    }
    .confirmationDialog("New session", isPresented: $showNewSession, titleVisibility: .visible) {
      Button("Shell") { terminalPath.append(TerminalRoute.create(agent: "shell")) }
      ForEach(model.agents.filter { $0 != "shell" }, id: \.self) { agent in
        Button(agent) { terminalPath.append(TerminalRoute.create(agent: agent)) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { Text("Choose an agent preset on \(model.activeProfile.displayName)") }
    .sheet(isPresented: $showSettings, onDismiss: { editingProfile = nil }) {
      ConnectionSettingsView(canCancel: SettingsStore.isConfigured, settings: editingProfile) {
        terminalPath = NavigationPath()
        model.settingsDidChange()
        NotificationCoordinator.shared.requestAuthorization()
      }
    }
    .alert("Kill session?", isPresented: Binding(
      get: { killCandidate != nil }, set: { if !$0 { killCandidate = nil } }
    ), presenting: killCandidate) { session in
      Button("Kill", role: .destructive) { model.kill(session); killCandidate = nil }
      Button("Cancel", role: .cancel) { killCandidate = nil }
    } message: { session in Text("This stops \(session.displayName) on the Mac.") }
    .alert("Could not open link", isPresented: Binding(
      get: { routeError != nil }, set: { if !$0 { routeError = nil } }
    )) { Button("OK", role: .cancel) { routeError = nil } } message: {
      Text(routeError ?? "Unknown route")
    }
    .onAppear {
      if sidebarItem == nil { sidebarItem = .mac(model.activeProfile.profileID) }
      model.start()
      if SettingsStore.isConfigured { NotificationCoordinator.shared.requestAuthorization() }
      if let pending = NotificationCoordinator.shared.takePendingRoute() {
        handleNotification(pending)
      }
      if GlobalCallIntentRoute.take() {
        openGlobalCall(hostID: "")
      }
    }
    .onDisappear { model.stop() }
    .onChange(of: sidebarItem) { _, item in
      terminalPath = NavigationPath()
      // Picking a Mac is the act of switching to it; the detail column then shows
      // that Mac's sessions, so the sidebar can never disagree with what is shown.
      if let profileID = item?.macProfileID, profileID != model.activeProfile.profileID {
        model.selectProfile(profileID)
      }
    }
    .onOpenURL(perform: handleURL)
    .onReceive(NotificationCenter.default.publisher(for: GlobalCallIntentRoute.notification)) { _ in
      _ = GlobalCallIntentRoute.take()
      openGlobalCall(hostID: "")
    }
    .onReceive(NotificationCenter.default.publisher(for: .termbridgeOpenSession)) { note in
      handleNotification(note.userInfo ?? [:])
    }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("termbridgeOpenDesktop"))) { _ in showDesktop = true }
  }

  private var sidebar: some View {
    List(selection: $sidebarItem) {
      Section {
        Button("查看桌面", systemImage: "display") { showDesktop = true }
        Button("远程浏览器", systemImage: "safari") {
          remoteBrowserInitialURL = nil
          showRemoteBrowser = true
        }
        Button {
          showPhoneActions = true
        } label: {
          HStack {
            Label("手机操作", systemImage: "checkmark.shield")
            Spacer()
            if model.phoneActions.pendingCount > 0 {
              Text("\(model.phoneActions.pendingCount)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.red, in: Capsule())
            }
          }
        }
        Label("Global", systemImage: "bubble.left.and.bubble.right.fill")
          .tag(SidebarItem.global)
      }

      Section("Mac profiles") {
        ForEach(model.profiles) { profile in
          HStack(spacing: 10) {
            Image(systemName: profile.profileID == model.activeProfile.profileID
              ? "desktopcomputer.and.macbook" : "desktopcomputer")
            Text(profile.displayName).lineLimit(1)
            Spacer()
            if profile.profileID == model.activeProfile.profileID {
              Circle().fill(model.isConnected ? Color.blue : Color.secondary)
                .frame(width: 7, height: 7)
            }
          }
          .tag(SidebarItem.mac(profile.profileID))
          .contextMenu {
            Button("修改连接", systemImage: "pencil") { editingProfile = profile; showSettings = true }
            Button("重新连接", systemImage: "arrow.clockwise") {
              sidebarItem = .mac(profile.profileID)
              model.selectProfile(profile.profileID)
            }
            Button("远程桌面", systemImage: "display") {
              model.selectProfile(profile.profileID); sidebarItem = .mac(profile.profileID); showDesktop = true
            }
            Button("远程浏览器", systemImage: "safari") {
              model.selectProfile(profile.profileID)
              sidebarItem = .mac(profile.profileID)
              remoteBrowserInitialURL = nil
              showRemoteBrowser = true
            }
          }
        }
        Button("Manage connections", systemImage: "plus.circle") { showSettings = true }
      }
    }
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func handleURL(_ url: URL) {
    if url.scheme == "termbridge", url.host == "desktop" { showDesktop = true; return }
    if url.scheme == "termbridge", url.host == "browser" {
      let queryURL = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "url" })?.value
        .flatMap(RemoteBrowserPolicy.normalizeEntryURL)
      remoteBrowserInitialURL = queryURL
      showRemoteBrowser = true
      return
    }
    if PairingCode.isPairingURL(url) {
      do {
        SettingsStore.save(try PairingCode.parse(url.absoluteString))
        terminalPath = NavigationPath()
        model.settingsDidChange()
        sidebarItem = .mac(model.activeProfile.profileID)
        showSettings = false
        NotificationCoordinator.shared.requestAuthorization()
      } catch { routeError = error.localizedDescription }
      return
    }
    if let callLink = GlobalCallDeepLink(url: url) {
      openGlobalCall(hostID: callLink.hostID)
      return
    }
    if let review = ReviewDeepLink(url: url) {
      openReview(review)
      return
    }
    guard let route = SessionDeepLink(url: url) else {
      routeError = "This Termbridge link is not supported"
      return
    }
    openSession(route)
  }

  private func handleNotification(_ userInfo: [AnyHashable: Any]) {
    _ = NotificationCoordinator.shared.takePendingRoute()
    guard let route = SessionDeepLink(userInfo: userInfo) else { return }
    openSession(route)
  }

  private func openGlobalCall(hostID: String) {
    guard selectProfile(hostID: hostID) else { return }
    sidebarItem = .global
    callPresentationID = UUID()
  }

  private func openReview(_ deepLink: ReviewDeepLink) {
    guard selectProfile(hostID: deepLink.hostID) else { return }
    push(deepLink.route)
  }

  private func openSession(_ deepLink: SessionDeepLink) {
    guard selectProfile(hostID: deepLink.hostID) else { return }
    push(
      TerminalRoute.attach(
        sessionID: deepLink.sessionID, displayName: deepLink.displayName,
        source: deepLink.source))
  }

  private func selectProfile(hostID: String) -> Bool {
    guard !hostID.isEmpty else { return true }
    guard let profile = SettingsStore.profiles().first(where: { $0.hostID == hostID }) else {
      routeError = "The Mac profile for this session is no longer available. Pair it again first."
      return false
    }
    if profile.profileID != model.activeProfile.profileID {
      _ = SettingsStore.select(profile.profileID)
      model.settingsDidChange()
    }
    return true
  }

  private func push<Route: Hashable>(_ route: Route) {
    let target = SidebarItem.mac(model.activeProfile.profileID)
    if sidebarItem == target {
      terminalPath = NavigationPath([route])
    } else {
      // Selecting the Mac clears the stack, so the route has to land after it.
      sidebarItem = target
      DispatchQueue.main.async { terminalPath = NavigationPath([route]) }
    }
  }
}

private struct SessionsPane: View {
  @ObservedObject var model: SessionListViewModel
  @AppStorage("sessions.activeOnlyFilter") private var activeOnly = false
  let open: (SessionInfo) -> Void
  let showSettings: () -> Void
  let showNew: () -> Void
  let showPhoneActions: () -> Void
  let kill: (SessionInfo) -> Void

  private let columns = [GridItem(.adaptive(minimum: 300, maximum: 520), spacing: 12)]

  private var displayedSessions: [SessionInfo] {
    model.visibleSessions(activeOnly: activeOnly)
  }

  var body: some View {
    ScrollView {
      LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
        if model.isLoading && model.sessions.isEmpty {
          ProgressView("正在加载会话…").frame(maxWidth: .infinity, minHeight: 260)
            .gridCellColumns(columns.count)
        } else if model.sessions.isEmpty {
          ContentUnavailableView(
            model.isConnected ? "暂无会话" : "未连接",
            systemImage: model.isConnected ? "terminal" : "wifi.slash",
            description: model.isConnected ? nil : Text(model.connectionLabel))
          .frame(maxWidth: .infinity, minHeight: 320).gridCellColumns(columns.count)
        } else if displayedSessions.isEmpty {
          ContentUnavailableView(
            "当前无活跃会话",
            systemImage: "eye.slash",
            description: nil)
          .overlay(alignment: .bottom) {
            Button("显示全部会话") { activeOnly = false }
              .buttonStyle(.bordered)
              .padding(.bottom, 40)
          }
          .frame(maxWidth: .infinity, minHeight: 320).gridCellColumns(columns.count)
        } else {
          ForEach(displayedSessions) { session in
            SessionCardView(session: session, onEnter: { open(session) }, onKill: { kill(session) })
          }
        }
      }
      .padding(16).padding(.bottom, 70)
    }
    .background(Color(.systemGroupedBackground))
    .refreshable { model.refresh() }
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) {
        HStack(spacing: 8) {
          Text("会话").font(.headline)
          Circle().fill(model.isConnected ? Color.blue : Color.secondary).frame(width: 7, height: 7)
          Text(model.isConnected ? model.activeProfile.displayName : model.connectionLabel)
            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sessions-connection-header")
      }
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button {
          activeOnly.toggle()
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: activeOnly ? "eye.fill" : "eye")
              .foregroundStyle(activeOnly ? Color.accentColor : Color.primary)
            if !activeOnly && model.activeCount > 0 {
              Circle()
                .fill(model.attentionCount > 0 ? Color.red : Color.blue)
                .frame(width: 6, height: 6)
                .offset(x: 3, y: -2)
            }
          }
        }
        .accessibilityLabel(activeOnly ? "显示全部会话" : "仅看活跃会话")
        .accessibilityIdentifier("sessions-active-filter")
        Button {
          showPhoneActions()
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: "checkmark.shield")
            if model.phoneActions.pendingCount > 0 {
              Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .offset(x: 3, y: -2)
            }
          }
        }
        .accessibilityLabel("手机操作")
        Button("Refresh", systemImage: "arrow.clockwise", action: model.refresh)
        Button("Connection settings", systemImage: "gearshape", action: showSettings)
        Button("New session", systemImage: "plus", action: showNew).disabled(!model.isConnected)
      }
    }
  }
}

private struct SessionCardView: View {
  let session: SessionInfo
  let onEnter: () -> Void
  let onKill: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        Circle()
          .fill(statusDotColor)
          .frame(width: 8, height: 8)
        Text(session.primaryTitle)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Text(session.statusTag)
          .font(.system(size: 10, weight: .bold, design: .monospaced))
          .foregroundStyle(statusTextColor)
          .fixedSize()
        Spacer(minLength: 4)
        if let pct = session.clampedProgress {
          Text("\(pct)%")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        if !session.isHerdr {
          Menu {
            Button("终止会话", systemImage: "trash", role: .destructive, action: onKill)
          } label: {
            Image(systemName: "ellipsis")
              .foregroundStyle(.secondary)
              .frame(width: 28, height: 24)
          }
        }
      }

      if let pct = session.clampedProgress {
        GeometryReader { proxy in
          ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.08))
            Capsule()
              .fill(session.needsAttention ? Color.red : Color.blue)
              .frame(width: max(2, proxy.size.width * CGFloat(pct) / 100.0))
          }
        }
        .frame(height: 2)
      }

      if let summary = session.secondarySummary {
        Text(summary)
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
      }

      HStack(spacing: 8) {
        Label(metadata, systemImage: session.isHerdr ? "square.split.2x1" : "terminal")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 4)
        if let completedAt = session.completedAt {
          Text(completedAt, style: .relative)
            .font(.caption2)
            .foregroundStyle(.secondary)
        } else if session.viewers > 0 {
          Text("\(session.viewers) 查看中")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        Image(systemName: "chevron.right")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(14)
    .frame(minHeight: 112, alignment: .top)
    .background(
      Color(.secondarySystemGroupedBackground),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .stroke(
          session.needsAttention ? Color.red.opacity(0.35) : Color.primary.opacity(0.08),
          lineWidth: session.needsAttention ? 1 : 0.5))
    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .onTapGesture(perform: onEnter)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { onEnter() }
    .contextMenu {
      if !session.isHerdr {
        Button("终止会话", systemImage: "trash", role: .destructive, action: onKill)
      }
    }
  }

  private var metadata: String {
    if session.isHerdr {
      let parts = [session.workspace, session.compactPath ?? session.paneID].compactMap { $0 }
      return parts.isEmpty ? session.sessionID : parts.joined(separator: " · ")
    }
    if let path = session.compactPath { return path }
    return "\(session.cols) × \(session.rows)"
  }

  private var statusDotColor: Color {
    if session.needsAttention { return .red }
    if session.isWorking || session.isActive { return .blue }
    return .secondary.opacity(0.5)
  }

  private var statusTextColor: Color {
    if session.needsAttention { return .red }
    if session.isWorking || session.isActive { return .blue }
    return .secondary
  }
}
