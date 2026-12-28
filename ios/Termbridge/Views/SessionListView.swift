import SwiftUI

struct SessionListView: View {
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  @AppStorage("main.selectedRootTab") private var savedRootTabRaw = "sessions"
  @StateObject private var model = SessionListViewModel()
  @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
  @State private var sidebarItem: SidebarItem?
  @State private var detailStack: [AppDetailRoute] = []
  @State private var suppressNextSidebarClear = false
  @State private var hasAppeared = false
  @State private var navigationGeneration = 0
  @State private var showSettings = !SettingsStore.isConfigured
  @State private var showNewSession = false
  @State private var showDesktop = false
  @State private var showRemoteBrowser = false
  @State private var remoteBrowserInitialURL: URL?
  @State private var showPhoneActions = false
  @State private var callPresentationID: UUID?
  @State private var editingProfile: ConnectionSettings?
  @State private var killCandidate: SessionInfo?
  @State private var incomingShare: SharedIncomingPayload?
  @State private var routeError: String?

  var body: some View {
    NavigationSplitView(preferredCompactColumn: $preferredCompactColumn) {
      sidebar
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
    } detail: {
      NavigationStack(path: $detailStack) {
        ZStack {
          if sidebarItem == .global {
            GlobalConversationView(
              profileID: model.activeProfile.profileID,
              callPresentationID: detailStack.isEmpty ? callPresentationID : nil,
              phoneActions: model.phoneActions
            ) { sessionID, displayName, source in
              openSessionFromGlobal(
                sessionID: sessionID, displayName: displayName, source: source,
                profileID: model.activeProfile.profileID)
            }
            .id(model.activeProfile.profileID)
          } else if sidebarItem == .projects {
            ProjectsPane(
              model: model,
              openProject: { project in
                detailStack = AppDetailStackRouter.push(
                  .project(ProjectRoute(
                    projectID: project.id,
                    profileID: model.activeProfile.profileID
                  )),
                  onto: detailStack
                )
              }
            )
            .safeAreaInset(edge: .bottom) {
              rootSwitcherBar(active: .projects)
            }
          } else {
            SessionsPane(
              model: model,
              open: {
                detailStack = AppDetailStackRouter.push(
                  .terminal(TerminalRoute.attach($0, profileID: model.activeProfile.profileID)),
                  onto: detailStack
                )
              },
              showGlobal: {
                detailStack = AppDetailStackRouter.push(
                  .globalChat(GlobalChatRoute(profileID: model.activeProfile.profileID)),
                  onto: detailStack
                )
              },
              showSettings: { showSettings = true },
              showNew: { showNewSession = true },
              showDesktop: { showDesktop = true },
              showRemoteBrowser: {
                remoteBrowserInitialURL = nil
                showRemoteBrowser = true
              },
              showPhoneActions: { showPhoneActions = true },
              kill: { killCandidate = $0 }
            )
            .safeAreaInset(edge: .bottom) {
              rootSwitcherBar(active: .sessions)
            }
          }
        }
        .navigationDestination(for: AppDetailRoute.self) { route in
          switch route {
          case .globalChat(let chatRoute):
            GlobalConversationView(
              profileID: chatRoute.profileID,
              initialDraft: chatRoute.initialDraft,
              callPresentationID: detailStack.last == route ? callPresentationID : nil,
              phoneActions: model.phoneActions
            ) { sessionID, displayName, source in
              openSessionFromGlobal(
                sessionID: sessionID, displayName: displayName, source: source,
                profileID: chatRoute.profileID)
            }
            .id(chatRoute.id)
          case .terminal(let terminalRoute):
            SessionScreen(route: terminalRoute) { reviewRoute in
              detailStack = AppDetailStackRouter.push(.review(reviewRoute), onto: detailStack)
            }
            .id(terminalRoute.id)
          case .review(let reviewRoute):
            ReviewScreen(route: reviewRoute)
              .id(reviewRoute.id)
          case .project(let projectRoute):
            ProjectDetailView(
              model: model,
              projectID: projectRoute.projectID,
              openSession: { session in
                detailStack = AppDetailStackRouter.push(
                  .terminal(TerminalRoute.attach(session, profileID: projectRoute.profileID)),
                  onto: detailStack
                )
              },
              createSession: { agent, cwd, displayName in
                detailStack = AppDetailStackRouter.push(
                  .terminal(TerminalRoute.create(
                    agent: agent,
                    cwd: cwd,
                    displayName: displayName,
                    profileID: projectRoute.profileID
                  )),
                  onto: detailStack
                )
              },
              askGlobal: { project in
                detailStack = AppDetailStackRouter.push(
                  .globalChat(GlobalChatRoute(
                    profileID: projectRoute.profileID,
                    initialDraft: "关于项目「\(project.name)」："
                  )),
                  onto: detailStack
                )
              },
              openReview: { reviewRoute in
                detailStack = AppDetailStackRouter.push(.review(reviewRoute), onto: detailStack)
              },
              killSession: { killCandidate = $0 }
            )
            .id(projectRoute.id)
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
    .sheet(item: $incomingShare) { payload in
      ShareDestinationSheet(
        payload: payload,
        sessions: model.sessions,
        isConnected: model.isConnected,
        isLoading: model.isLoading,
        connectionLabel: model.connectionLabel,
        onSelectGlobal: { routeShareToGlobal(payload) },
        onSelectSession: { routeShare(payload, to: $0) },
        onCancel: { incomingShare = nil }
      )
    }
    .confirmationDialog("New session", isPresented: $showNewSession, titleVisibility: .visible) {
      Button("Shell") {
        detailStack = AppDetailStackRouter.push(
          .terminal(TerminalRoute.create(agent: "shell", profileID: model.activeProfile.profileID)),
          onto: detailStack
        )
      }
      ForEach(model.agents.filter { $0 != "shell" }, id: \.self) { agent in
        Button(agent) {
          detailStack = AppDetailStackRouter.push(
            .terminal(TerminalRoute.create(agent: agent, profileID: model.activeProfile.profileID)),
            onto: detailStack
          )
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { Text("Choose an agent preset on \(model.activeProfile.displayName)") }
    .sheet(isPresented: $showSettings, onDismiss: { editingProfile = nil }) {
      ConnectionSettingsView(
        canCancel: SettingsStore.isConfigured,
        settings: editingProfile,
        otaUpdate: model.otaUpdate,
        otaApps: model.otaApps,
        isCheckingOta: model.isCheckingOtaUpdate,
        otaStatusText: model.otaStatusText,
        onCheckOta: { model.checkOtaUpdate(manual: true) }
      ) {
        detailStack = []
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
      hasAppeared = true
      if sidebarItem == nil {
        sidebarItem = savedRootTabRaw == "projects"
          ? .projects
          : .mac(model.activeProfile.profileID)
      }
      model.start()
      if SettingsStore.isConfigured { NotificationCoordinator.shared.requestAuthorization() }
      flushPendingExternalNavigation(afterActivationBeat: true)
      if GlobalCallIntentRoute.take() {
        openGlobalCall(hostID: "")
      }
      checkPendingSharedInbox()
    }
    .onChange(of: scenePhase) { oldPhase, phase in
      if phase == .active {
        AgentLiveActivityManager.shared.refreshAuthorizationStatus()
        if oldPhase != .active { model.handleForegroundReturn() }
        flushPendingExternalNavigation(afterActivationBeat: oldPhase != .active)
        checkPendingSharedInbox()
      }
    }
    .onChange(of: detailStack) { oldStack, newStack in
      if newStack.isEmpty && !oldStack.isEmpty {
        model.refresh()
        if sidebarItem == .projects {
          model.refreshProjects(includeSuggestions: false)
        }
      } else if newStack.count < oldStack.count,
        let topProfileID = newStack.last?.profileID,
        topProfileID != model.activeProfile.profileID
      {
        // When popping back to a detail view from another Mac, restore that Mac as active
        // without clearing the remaining navigation stack.
        if SettingsStore.select(topProfileID) {
          model.settingsDidChange()
          if sidebarItem != .global {
            suppressNextSidebarClear = true
            sidebarItem = .mac(topProfileID)
          }
        }
      }
    }
    .onDisappear { model.stop() }
    .onChange(of: sidebarItem) { oldItem, item in
      // Initial default assignment (`nil -> .mac(...)`) or programmatic deep-link routing must not
      // wipe a freshly-pushed notification/widget destination from `detailStack`.
      if suppressNextSidebarClear {
        suppressNextSidebarClear = false
      } else if oldItem != nil && oldItem != item {
        detailStack = []
      }
      if item == .projects {
        savedRootTabRaw = "projects"
      } else if item?.macProfileID != nil {
        savedRootTabRaw = "sessions"
      }
      // Picking a Mac is the act of switching to it; the detail column then shows
      // that Mac's sessions, so the sidebar can never disagree with what is shown.
      if let profileID = item?.macProfileID, profileID != model.activeProfile.profileID {
        model.selectProfile(profileID)
      }
    }
    .onReceive(PendingNavigationStore.shared.didStage) { _ in
      flushPendingExternalNavigation(afterActivationBeat: false)
    }
    .onReceive(NotificationCenter.default.publisher(for: GlobalCallIntentRoute.notification)) { _ in
      _ = GlobalCallIntentRoute.take()
      openGlobalCall(hostID: "")
    }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("termbridgeOpenDesktop"))) { _ in showDesktop = true }
  }

  private var appTheme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private func rootSwitcherBar(
    active: RootDestinationSwitcherBar.RootSwitcherDestination
  ) -> some View {
    RootDestinationSwitcherBar(
      activeDestination: active,
      attentionCount: model.attentionCount
    ) { destination in
      switch destination {
      case .sessions:
        savedRootTabRaw = "sessions"
        sidebarItem = .mac(model.activeProfile.profileID)
      case .projects:
        savedRootTabRaw = "projects"
        sidebarItem = .projects
      case .global:
        detailStack = AppDetailStackRouter.push(
          .globalChat(GlobalChatRoute(profileID: model.activeProfile.profileID)),
          onto: detailStack
        )
      }
    }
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
        Label("项目", systemImage: "folder")
          .tag(SidebarItem.projects)
      }
      .listRowBackground(appTheme.appSurface)

      Section("Mac profiles") {
        ForEach(model.profiles) { profile in
          HStack(spacing: 10) {
            Image(systemName: profile.profileID == model.activeProfile.profileID
              ? "desktopcomputer.and.macbook" : "desktopcomputer")
            Text(profile.displayName).lineLimit(1)
            Spacer()
            if profile.profileID == model.activeProfile.profileID {
              if model.isConnected {
                Text(model.activeTransportIsDirect ? "内网" : "中继")
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
              Circle().fill(model.isConnected ? appTheme.appAccent : Color.secondary)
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
      .listRowBackground(appTheme.appSurface)
    }
    .scrollContentBackground(.hidden)
    .background(appTheme.appBackground)
    .toolbarBackground(appTheme.appChrome, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbarColorScheme(appTheme.colorScheme, for: .navigationBar)
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func handleURL(_ url: URL) {
    if url.scheme == "termbridge", url.host == "desktop" {
      dismissActiveModals()
      showDesktop = true
      return
    }
    if url.scheme == "termbridge", url.host == "global",
      url.path.isEmpty || url.path == "/"
    {
      let hostID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "host" })?.value ?? ""
      openGlobal(hostID: hostID)
      return
    }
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
        detailStack = []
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
    if let shareLink = ShareDeepLink(url: url) {
      handleShareDeepLink(shareLink)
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

  private func flushPendingExternalNavigation(afterActivationBeat: Bool) {
    guard let event = PendingNavigationStore.shared.take(
      isActive: scenePhase == .active,
      hasAppeared: hasAppeared
    ) else { return }

    let deliver = {
      switch event.destination {
      case .notification(let route):
        handleNotificationRoute(route)
      case .url(let url):
        handleURL(url)
      }
    }

    if afterActivationBeat {
      // Allow UIWindowScene / Notification Center drawer dismissal and cold-launch
      // NavigationSplitView mounting to settle before mutating NavigationPath.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: deliver)
    } else {
      deliver()
    }
  }

  private func handleNotificationRoute(_ route: NotificationRoute) {
    switch route {
    case .session(let link):
      openSession(link)
    case .global(let hostID):
      openGlobal(hostID: hostID)
    case .globalCall(let hostID):
      openGlobalCall(hostID: hostID)
    case .desktop(let hostID):
      _ = dismissActiveModals()
      guard selectProfile(hostID: hostID) else { return }
      preferredCompactColumn = .detail
      showDesktop = true
    case .phoneActions(let hostID):
      _ = dismissActiveModals()
      guard selectProfile(hostID: hostID) else { return }
      preferredCompactColumn = .detail
      showPhoneActions = true
    }
  }

  @discardableResult
  private func dismissActiveModals() -> Bool {
    let hadModal = showSettings || showNewSession || showDesktop || showRemoteBrowser
      || showPhoneActions || incomingShare != nil
    showSettings = false
    showNewSession = false
    showDesktop = false
    showRemoteBrowser = false
    showPhoneActions = false
    incomingShare = nil
    return hadModal
  }

  private func handleShareDeepLink(_ link: ShareDeepLink) {
    if let id = link.payloadID, let payload = SharedInboxStore.takePayload(id: id), !payload.isEmpty {
      presentIncomingShare(payload)
      return
    }
    if let inline = link.inlinePayload, !inline.isEmpty {
      presentIncomingShare(inline)
      return
    }
    checkPendingSharedInbox()
  }

  private func checkPendingSharedInbox() {
    guard incomingShare == nil,
      let payload = SharedInboxStore.takeLatestPending(),
      !payload.isEmpty
    else { return }
    presentIncomingShare(payload)
  }

  private func presentIncomingShare(_ payload: SharedIncomingPayload) {
    showDesktop = false
    showRemoteBrowser = false
    showPhoneActions = false
    if let destination = payload.destination {
      switch destination {
      case .global:
        routeShareToGlobal(payload)
      case .session(let id, let displayName, let source):
        if let existing = model.sessions.first(where: { $0.sessionID == id }) {
          routeShare(payload, to: existing)
        } else {
          ShareHandoffStore.shared.stage(payload, forSession: id)
          let activeProfileID = model.activeProfile.profileID
          let targetRoute = AppDetailRoute.terminal(
            TerminalRoute.attach(
              sessionID: id, displayName: displayName, source: source, profileID: activeProfileID))
          if detailStack.last?.id != targetRoute.id {
            push(targetRoute)
          }
        }
      }
      return
    }
    incomingShare = payload
    if !model.isConnected {
      model.refresh()
    }
  }

  private func routeShareToGlobal(_ payload: SharedIncomingPayload) {
    incomingShare = nil
    ShareHandoffStore.shared.stageForGlobal(payload)
    preferredCompactColumn = .detail
    if sidebarItem == .global && detailStack.isEmpty {
      return
    }
    push(.globalChat(GlobalChatRoute(profileID: model.activeProfile.profileID)))
  }

  private func routeShare(_ payload: SharedIncomingPayload, to session: SessionInfo) {
    incomingShare = nil
    ShareHandoffStore.shared.stage(payload, forSession: session.sessionID)
    let targetRoute = AppDetailRoute.terminal(
      TerminalRoute.attach(session, profileID: model.activeProfile.profileID))
    if detailStack.last?.id == targetRoute.id {
      return
    }
    push(targetRoute)
  }

  private func openGlobal(hostID: String) {
    guard selectProfile(hostID: hostID) else { return }
    let hadModal = dismissActiveModals()
    if sidebarItem == .global && detailStack.isEmpty {
      preferredCompactColumn = .detail
      return
    }
    push(.globalChat(GlobalChatRoute(profileID: model.activeProfile.profileID)), hadModal: hadModal)
  }

  private func openGlobalCall(hostID: String) {
    guard selectProfile(hostID: hostID) else { return }
    let hadModal = dismissActiveModals()
    let callID = UUID()
    if sidebarItem == .global && detailStack.isEmpty {
      preferredCompactColumn = .detail
      callPresentationID = callID
      return
    }
    push(
      .globalChat(GlobalChatRoute(profileID: model.activeProfile.profileID)),
      hadModal: hadModal,
      onComplete: { callPresentationID = callID }
    )
  }

  private func openReview(_ deepLink: ReviewDeepLink) {
    guard selectProfile(hostID: deepLink.hostID) else { return }
    let hadModal = dismissActiveModals()
    push(.review(deepLink.route(profileID: model.activeProfile.profileID)), hadModal: hadModal)
  }

  private func openSessionFromGlobal(
    sessionID: String, displayName: String, source: String, profileID: UUID
  ) {
    UIApplication.shared.sendAction(
      #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    let route: TerminalRoute
    if profileID == model.activeProfile.profileID,
      let existing = model.sessions.first(where: { $0.sessionID == sessionID })
    {
      route = TerminalRoute.attach(existing, profileID: profileID)
    } else {
      route = TerminalRoute.attach(
        sessionID: sessionID, displayName: displayName, source: source, profileID: profileID)
    }
    detailStack = AppDetailStackRouter.push(.terminal(route), onto: detailStack)
  }

  private func openSession(_ deepLink: SessionDeepLink) {
    guard selectProfile(hostID: deepLink.hostID) else { return }
    let hadModal = dismissActiveModals()
    let profileID = model.activeProfile.profileID
    let route: TerminalRoute
    if let existing = model.sessions.first(where: { $0.sessionID == deepLink.sessionID }) {
      route = TerminalRoute.attach(existing, profileID: profileID)
    } else {
      route = TerminalRoute.attach(
        sessionID: deepLink.sessionID, displayName: deepLink.displayName,
        source: deepLink.source, profileID: profileID)
    }
    push(.terminal(route), hadModal: hadModal)
  }

  private func selectProfile(hostID: String) -> Bool {
    guard !hostID.isEmpty else { return true }
    let profiles = SettingsStore.profiles()
    let matched = profiles.first(where: { $0.hostID == hostID })
      ?? (profiles.count == 1 ? profiles.first : nil)
    guard let profile = matched else {
      routeError = "The Mac profile for this session is no longer available. Pair it again first."
      return false
    }
    if profile.profileID != model.activeProfile.profileID {
      _ = SettingsStore.select(profile.profileID)
      model.settingsDidChange()
    }
    return true
  }

  private func push(
    _ route: AppDetailRoute,
    hadModal: Bool = false,
    onComplete: (() -> Void)? = nil
  ) {
    navigationGeneration += 1
    let gen = navigationGeneration
    let needsColumnChange = preferredCompactColumn != .detail
    // Preserve `.global` sidebar root when already viewing Global so Back returns directly to it.
    // Otherwise sync the sidebar selection to the target Mac without clearing the detail stack.
    let targetSidebar = SidebarItem.mac(route.profileID ?? model.activeProfile.profileID)
    let shouldUpdateSidebar = sidebarItem != .global && sidebarItem != targetSidebar

    if shouldUpdateSidebar {
      suppressNextSidebarClear = true
      sidebarItem = targetSidebar
    }
    if needsColumnChange {
      preferredCompactColumn = .detail
    }

    let delay: TimeInterval
    if hadModal {
      delay = 0.38
    } else if needsColumnChange {
      delay = 0.18
    } else {
      delay = 0
    }

    let performPush = {
      guard navigationGeneration == gen else { return }
      preferredCompactColumn = .detail
      detailStack = AppDetailStackRouter.push(route, onto: detailStack)
      onComplete?()
    }

    if delay > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: performPush)
    } else {
      performPush()
    }
  }
}

private struct SessionsPane: View {
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject var model: SessionListViewModel
  @ObservedObject private var liveActivity = AgentLiveActivityManager.shared
  @AppStorage("sessions.activeOnlyFilter") private var activeOnly = false
  @AppStorage(ThemePreference.defaultsKey) private var themePreferenceRaw = ThemePreference.system.rawValue
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  let open: (SessionInfo) -> Void
  let showGlobal: () -> Void
  let showSettings: () -> Void
  let showNew: () -> Void
  let showDesktop: () -> Void
  let showRemoteBrowser: () -> Void
  let showPhoneActions: () -> Void
  let kill: (SessionInfo) -> Void

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var displayedSessions: [SessionInfo] {
    model.visibleSessions(activeOnly: activeOnly)
  }

  var body: some View {
    Group {
      if model.isLoading && model.sessions.isEmpty {
        ProgressView("正在加载会话…")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(theme.appBackground)
      } else if model.sessions.isEmpty {
        ScrollView {
          ContentUnavailableView(
            model.isConnected ? "暂无会话" : "未连接",
            systemImage: model.isConnected ? "terminal" : "wifi.slash",
            description: model.isConnected ? nil : Text(model.connectionLabel)
          )
          .frame(maxWidth: .infinity, minHeight: 360)
        }
        .background(theme.appBackground)
        .refreshable { model.refresh() }
      } else if displayedSessions.isEmpty {
        ScrollView {
          ContentUnavailableView(
            "当前无活跃会话",
            systemImage: "eye.slash",
            description: nil
          )
          .overlay(alignment: .bottom) {
            Button("显示全部会话") { activeOnly = false }
              .buttonStyle(.bordered)
              .padding(.bottom, 40)
          }
          .frame(maxWidth: .infinity, minHeight: 360)
        }
        .background(theme.appBackground)
        .refreshable { model.refresh() }
      } else {
        List {
          ForEach(displayedSessions) { session in
            let rowBg = session.needsAttention ? theme.attentionRowBackground : theme.appBackground
            SessionRowView(
              session: session,
              ringBackground: rowBg,
              onEnter: { open(session) },
              onKill: { kill(session) },
              projects: model.projects,
              onMoveToProject: { target in
                model.assignSession(session.sessionID, to: target)
              }
            )
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(rowBg)
            .listRowSeparatorTint(theme.appDivider)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 54 }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
              if !session.isHerdr {
                Button("终止", systemImage: "trash", role: .destructive) {
                  kill(session)
                }
              }
            }
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(theme.appBackground)
        .refreshable { model.refresh() }
      }
    }
    .navigationTitle("会话")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(theme.appChrome, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
    .toolbar {
      ToolbarItem(placement: .principal) {
        HStack(spacing: 5) {
          Text("会话").font(.headline)
          Circle().fill(model.isConnected ? theme.appAccent : Color.secondary).frame(width: 6, height: 6)
          Text(model.isConnected ? model.activeProfile.displayName : model.connectionLabel)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .frame(maxWidth: 190)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sessions-connection-header")
      }
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button {
          showGlobal()
        } label: {
          Image(systemName: "sparkles")
        }
        .accessibilityLabel("全局对话")
        .accessibilityIdentifier("sessions-global-chat")

        Button {
          activeOnly.toggle()
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: activeOnly ? "eye.fill" : "eye")
            if !activeOnly && model.activeCount > 0 {
              Circle()
                .fill(model.attentionCount > 0 ? Color.red : theme.appAccent)
                .frame(width: 6, height: 6)
                .offset(x: 3, y: -2)
            }
          }
        }
        .accessibilityLabel(activeOnly ? "显示全部会话" : "仅看活跃会话")
        .accessibilityIdentifier("sessions-active-filter")

        Button("新建会话", systemImage: "plus", action: showNew)
          .disabled(!model.isConnected)

        Menu {
          Button("查看桌面", systemImage: "display", action: showDesktop)
          Button("远程浏览器", systemImage: "safari", action: showRemoteBrowser)
          Button(action: showPhoneActions) {
            Label(
              model.phoneActions.pendingCount > 0
                ? "手机操作（\(model.phoneActions.pendingCount) 待审批）"
                : "手机操作",
              systemImage: "checkmark.shield"
            )
          }
          Divider()
          Menu("主题（\(TerminalThemePreset.from(rawValue: terminalThemeRaw).title)）", systemImage: "paintpalette") {
            ForEach(TerminalThemePreset.allCases) { preset in
              Button {
                terminalThemeRaw = preset.rawValue
                themePreferenceRaw = ThemePreference.system.rawValue
              } label: {
                if TerminalThemePreset.from(rawValue: terminalThemeRaw) == preset {
                  Label(preset.title, systemImage: "checkmark")
                } else {
                  Text(preset.title)
                }
              }
            }
          }
          Menu("灵动岛（\(liveActivity.mode.title)）", systemImage: "platter.filled.top.and.arrow.up.iphone") {
            ForEach(AgentLiveActivityMode.allCases) { option in
              Button {
                liveActivity.setMode(option)
              } label: {
                if liveActivity.mode == option {
                  Label(option.title, systemImage: "checkmark")
                } else {
                  Text(option.title)
                }
              }
            }
          }
          Button("刷新列表", systemImage: "arrow.clockwise", action: model.refresh)
          Button("设置与外观", systemImage: "gearshape", action: showSettings)
        } label: {
          ZStack(alignment: .topTrailing) {
            Image(systemName: "ellipsis.circle")
            if model.phoneActions.pendingCount > 0 {
              Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .offset(x: 3, y: -2)
            }
          }
        }
        .accessibilityLabel("更多工具与设置")
      }
    }
  }
}

struct SessionRowView: View {
  let session: SessionInfo
  let ringBackground: Color
  let onEnter: () -> Void
  let onKill: () -> Void
  var projects: [ProjectRecord] = []
  var onMoveToProject: ((ProjectRecord) -> Void)? = nil

  var body: some View {
    Button(action: onEnter) {
      HStack(alignment: .top, spacing: 10) {
        AgentBrandIcon(
          session: session,
          statusDotColor: statusDotColor,
          ringBackground: ringBackground
        )
          .padding(.top, 2)

        VStack(alignment: .leading, spacing: 2.5) {
          // Line 1: Primary title + compact status & progress
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(session.primaryTitle)
              .font(.system(size: 15, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)

            Spacer(minLength: 4)

            if let pct = session.clampedProgress {
              Text("\(pct)%")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            }

            Text(session.statusTag)
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(statusColor)
              .fixedSize()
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
            .padding(.vertical, 1)
          }

          // Line 2: Compact metadata + optional relative completion age
          HStack(spacing: 6) {
            Text(metadata)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
            Spacer(minLength: 4)
            if let completedAt = session.completedAt {
              Text(completedAt, style: .relative)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            } else if session.viewers > 0 {
              Text("\(session.viewers) 在线")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
          }

          // Line 3: Single-line live preview (only when distinct & non-empty)
          if let preview = compactPreview {
            Text(preview)
              .font(.system(size: 12.5))
              .foregroundStyle(.primary.opacity(0.76))
              .lineLimit(1)
              .padding(.top, 1)
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .leading) {
        if session.needsAttention {
          Rectangle()
            .fill(Color.red)
            .frame(width: 3)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      if !projects.isEmpty, let onMoveToProject {
        Menu("归入项目", systemImage: "folder") {
          ForEach(projects) { project in
            Button {
              onMoveToProject(project)
            } label: {
              Label(project.name, systemImage: ProjectRecord.sfSymbolName(for: project.icon))
            }
          }
        }
      }
      if !session.isHerdr {
        Button("终止会话", systemImage: "trash", role: .destructive, action: onKill)
      }
    }
  }

  private var metadata: String {
    if session.isHerdr {
      var parts: [String] = []
      if let workspace = session.workspace, !workspace.isEmpty, workspace != session.primaryTitle {
        parts.append(workspace)
      }
      if session.isRex {
        parts.append("Rex")
      } else if let paneID = session.paneID, !paneID.isEmpty {
        parts.append(paneID)
      }
      if let path = session.compactPath, parts.count < 2 {
        parts.append(path)
      }
      return parts.isEmpty ? session.sessionID : parts.joined(separator: " · ")
    }
    if let path = session.compactPath { return path }
    return "\(session.cols) × \(session.rows)"
  }

  private var compactPreview: String? {
    guard let raw = session.secondarySummary else { return nil }
    var singleLine = raw
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if singleLine.hasPrefix("▸ agent ▸ agent") {
      singleLine = String(singleLine.dropFirst("▸ agent ".count))
    }
    let lowered = singleLine.lowercased()
    if lowered.contains("press shift+tab to switch agent modes")
      || lowered.contains("shift+tab to cycle")
    {
      return nil
    }
    if let path = session.compactPath, singleLine == path, metadata.contains(path) {
      return nil
    }
    guard !singleLine.isEmpty, singleLine != metadata, singleLine != session.primaryTitle else {
      return nil
    }
    return singleLine
  }

  private var statusDotColor: Color {
    if session.needsAttention { return .red }
    if session.isWorking { return .blue }
    if session.isDone { return .green.opacity(0.75) }
    return .secondary.opacity(0.65)
  }

  private var statusColor: Color {
    if session.needsAttention { return .red }
    if session.isWorking { return .blue }
    return .secondary
  }
}
