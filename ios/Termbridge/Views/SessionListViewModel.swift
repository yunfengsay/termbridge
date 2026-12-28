import Combine
import Foundation
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

struct ProjectDirectoryEntry: Identifiable, Hashable {
  let name: String
  let isDirectory: Bool
  var id: String { "\(isDirectory ? "d" : "f"):\(name)" }
}

struct ProjectDirectoryListing {
  let resolvedPath: String
  let entries: [ProjectDirectoryEntry]
  let truncated: Bool
}

@MainActor
final class SessionListViewModel: ObservableObject {
  @Published private(set) var sessions: [SessionInfo] = []
  @Published private(set) var projects: [ProjectRecord] = []
  @Published private(set) var availableProjectDirectories: [String] = []
  @Published private(set) var availableProjectWorkspaces: [String] = []
  @Published private(set) var hasLoadedProjects = false
  @Published var projectError: String?
  @Published private(set) var otaUpdate: IOSOtaUpdateInfo?
  @Published private(set) var otaApps: [IOSOtaUpdateInfo] = []
  @Published private(set) var isCheckingOtaUpdate = false
  @Published private(set) var otaStatusText: String?
  @Published private(set) var agents: [String] = []
  @Published private(set) var hosts: [HostInfo] = []
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var isLoading = false
  @Published private(set) var activeProfile = SettingsStore.load()
  /// Cloudflare discovery can expand one room into a profile per Mac, so the
  /// sidebar reads this instead of re-reading storage during a view update.
  @Published private(set) var profiles = SettingsStore.profiles()
  @Published private(set) var phoneActions: IOSPhoneActionCenter
  @Published private(set) var activeTransportIsDirect = false

  private var client: TermbridgeClient?
  private var reconnectWork: DispatchWorkItem?
  private var pollWork: DispatchWorkItem?
  private var phoneActionsCancellable: AnyCancellable?
  private var directUpgradeObserver: NSObjectProtocol?
  private var projectMutationCompletions: [String: (Result<ProjectRecord?, Error>) -> Void] = [:]
  private var directoryListCompletions: [String: (Result<ProjectDirectoryListing, Error>) -> Void] = [:]
  private var started = false
  private var loaded = false
  private var fatal = false
  private var consecutiveReconnectFailures = 0
  private var completionTracker = AgentCompletionTracker()

  init() {
    let initial = SettingsStore.load()
    activeProfile = initial
    profiles = SettingsStore.profiles()
    activeTransportIsDirect = initial.isDirectConnection
    phoneActions = IOSPhoneActionCenter.scoped(to: initial)
    bindPhoneActions(phoneActions)
    directUpgradeObserver = NotificationCenter.default.addObserver(
      forName: .termbridgeDirectRouteDidBecomeAvailable,
      object: nil,
      queue: .main
    ) { [weak self] note in
      Task { @MainActor [weak self] in
        guard let self, self.started else { return }
        if let key = note.userInfo?["routeSetKey"] as? String, key != self.activeProfile.routeSetKey {
          return
        }
        guard self.activeProfile.hasSmartRouteCandidates,
              !self.activeTransportIsDirect else { return }
        self.consecutiveReconnectFailures = 0
        self.connectNow()
      }
    }
  }

  deinit {
    if let observer = directUpgradeObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  private func bindPhoneActions(_ center: IOSPhoneActionCenter) {
    phoneActionsCancellable = center.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
  }

  var connectionLabel: String {
    switch connectionState {
    case .connecting: return "Connecting"
    case .authenticating: return "Authenticating"
    case .connected: return "Connected to \(activeProfile.displayName)"
    case .disconnected: return "Disconnected"
    case .failed(let message): return message
    }
  }

  var isConnected: Bool { connectionState == .connected }
  var attentionCount: Int { sessions.filter(\.needsAttention).count }
  var activeCount: Int { sessions.filter(\.isActiveOrAttention).count }

  func visibleSessions(activeOnly: Bool) -> [SessionInfo] {
    activeOnly ? sessions.filter(\.isActiveOrAttention) : sessions
  }

  func start() {
    guard !started else { return }
    started = true
    AgentLiveActivityManager.shared.refreshAuthorizationStatus()
    SharedExtensionContextStore.sync(settings: activeProfile, sessions: sessions)
    #if canImport(WidgetKit)
    WidgetCenter.shared.reloadAllTimelines()
    #endif
    connectNow()
  }

  func stop() {
    started = false
    reconnectWork?.cancel()
    pollWork?.cancel()
    reconnectWork = nil
    pollWork = nil
    phoneActions.disconnect()
    client?.disconnect()
    client = nil
  }

  func refresh() {
    guard let client, isConnected else {
      consecutiveReconnectFailures = 0
      connectNow()
      return
    }
    if !loaded { isLoading = true }
    client.sendControl(["t": .string("session_list")])
    client.sendControl(["t": .string("agents")])
  }

  func refreshProjects(includeSuggestions: Bool = false) {
    guard let client, isConnected else {
      if !isConnected {
        consecutiveReconnectFailures = 0
        connectNow()
      }
      return
    }
    var fields: [String: MessagePackValue] = [
      "t": .string("projects_list"),
      "requestId": .string("proj-list-\(UUID().uuidString.prefix(8))"),
    ]
    if includeSuggestions {
      fields["includeSuggestions"] = .bool(true)
    }
    client.sendControl(fields)
  }

  func project(withID id: String) -> ProjectRecord? {
    projects.first { $0.id == id }
  }

  func sessionsByProject() -> [String: [SessionInfo]] {
    ProjectRecord.assignSessions(projects: projects, sessions: sessions)
  }

  func sessions(for project: ProjectRecord) -> [SessionInfo] {
    sessionsByProject()[project.id] ?? []
  }

  func assignSession(_ sessionID: String, to project: ProjectRecord) {
    guard let client, isConnected else {
      projectError = "未连接到 Mac 主机，无法归类会话"
      return
    }
    let requestID = "proj-add-\(UUID().uuidString.prefix(10))"
    client.sendControl([
      "t": .string("project_upsert"),
      "requestId": .string(requestID),
      "id": .string(project.id),
      "name": .string(project.name),
      "addSessionIds": .array([.string(sessionID)]),
    ])
  }

  func detachSession(_ sessionID: String, from project: ProjectRecord) {
    guard let client, isConnected else {
      projectError = "未连接到 Mac 主机，无法移除会话"
      return
    }
    let requestID = "proj-rem-\(UUID().uuidString.prefix(10))"
    client.sendControl([
      "t": .string("project_upsert"),
      "requestId": .string(requestID),
      "id": .string(project.id),
      "name": .string(project.name),
      "removeSessionIds": .array([.string(sessionID)]),
    ])
  }

  func updateProjectSessions(
    _ project: ProjectRecord,
    sessionIDs: [String],
    completion: ((Result<ProjectRecord?, Error>) -> Void)? = nil
  ) {
    guard let client, isConnected else {
      let err = NSError(
        domain: "TermbridgeProjects", code: -1,
        userInfo: [NSLocalizedDescriptionKey: "未连接到 Mac 主机"]
      )
      projectError = err.localizedDescription
      completion?(.failure(err))
      return
    }
    let requestID = "proj-sids-\(UUID().uuidString.prefix(10))"
    if let completion {
      projectMutationCompletions[requestID] = completion
    }
    client.sendControl([
      "t": .string("project_upsert"),
      "requestId": .string(requestID),
      "id": .string(project.id),
      "name": .string(project.name),
      "sessionIds": .array(sessionIDs.map { .string($0) }),
    ])
  }

  func saveProject(
    id: String? = nil,
    name: String,
    icon: String,
    color: String,
    pinned: Bool,
    cwd: String?,
    workspace: String?,
    notes: String?,
    createDirectory: Bool = false,
    completion: ((Result<ProjectRecord?, Error>) -> Void)? = nil
  ) {
    guard let client, isConnected else {
      let err = NSError(
        domain: "TermbridgeProjects", code: -1,
        userInfo: [NSLocalizedDescriptionKey: "未连接到 Mac 主机，无法保存项目"]
      )
      projectError = err.localizedDescription
      completion?(.failure(err))
      return
    }
    let requestID = "proj-save-\(UUID().uuidString.prefix(10))"
    if let completion {
      projectMutationCompletions[requestID] = completion
    }
    var fields: [String: MessagePackValue] = [
      "t": .string("project_upsert"),
      "requestId": .string(requestID),
      "name": .string(name.trimmingCharacters(in: .whitespacesAndNewlines)),
      "icon": .string(icon),
      "color": .string(color),
      "pinned": .bool(pinned),
      "cwd": .string(cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
      "workspace": .string(workspace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
      "notes": .string(notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
    ]
    if let id, !id.isEmpty {
      fields["id"] = .string(id)
    }
    if createDirectory {
      fields["createDirectory"] = .bool(true)
    }
    client.sendControl(fields)
  }

  func toggleProjectPin(_ project: ProjectRecord) {
    saveProject(
      id: project.id,
      name: project.name,
      icon: project.icon,
      color: project.color,
      pinned: !project.pinned,
      cwd: project.cwd,
      workspace: project.workspace,
      notes: project.notes
    )
  }

  func deleteProject(_ project: ProjectRecord) {
    guard let client, isConnected else {
      projectError = "未连接到 Mac 主机，无法删除项目"
      return
    }
    let requestID = "proj-del-\(UUID().uuidString.prefix(10))"
    projects.removeAll { $0.id == project.id }
    client.sendControl([
      "t": .string("project_delete"),
      "requestId": .string(requestID),
      "id": .string(project.id),
    ])
  }

  func listProjectDirectory(
    projectID: String,
    relativePath: String,
    completion: @escaping (Result<ProjectDirectoryListing, Error>) -> Void
  ) {
    guard let client, isConnected else {
      completion(.failure(NSError(
        domain: "TermbridgeProjects", code: -1,
        userInfo: [NSLocalizedDescriptionKey: "未连接到 Mac 主机"]
      )))
      return
    }
    let requestID = "proj-dir-\(UUID().uuidString.prefix(10))"
    directoryListCompletions[requestID] = completion
    let cleanPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
    client.sendControl([
      "t": .string("session_directory_list"),
      "requestId": .string(requestID),
      "sessionId": .string("project:\(projectID)"),
      "path": .string(cleanPath.isEmpty ? "." : cleanPath),
    ])
  }

  /// Foreground return probe: verifies the existing socket is alive rather than
  /// assuming a half-open backgrounded connection can still deliver frames.
  func handleForegroundReturn() {
    guard started else { return }
    if let client, isConnected {
      client.probeAlive(timeout: 2.0)
      if !client.isUsingDirectRoute && activeProfile.hasSmartRouteCandidates {
        SmartRouteProber.shared.probeIfNeeded(for: activeProfile, force: true)
      }
      refresh()
    } else {
      consecutiveReconnectFailures = 0
      connectNow()
    }
  }

  func settingsDidChange() {
    RouteSelectionCache.shared.reset()
    loaded = false
    hasLoadedProjects = false
    consecutiveReconnectFailures = 0
    sessions = []
    projects = []
    availableProjectDirectories = []
    availableProjectWorkspaces = []
    projectMutationCompletions.removeAll()
    directoryListCompletions.removeAll()
    agents = []
    hosts = []
    activeProfile = SettingsStore.load()
    profiles = SettingsStore.profiles()
    phoneActions.disconnect()
    phoneActions = IOSPhoneActionCenter.scoped(to: activeProfile)
    bindPhoneActions(phoneActions)
    completionTracker.reset()
    connectNow()
  }

  func selectProfile(_ profileID: UUID) {
    guard SettingsStore.select(profileID) else { return }
    settingsDidChange()
  }

  func checkOtaUpdate(manual: Bool = true) {
    guard let client, isConnected else {
      if manual { otaStatusText = "未连接到 Mac 主机" }
      return
    }
    if manual {
      isCheckingOtaUpdate = true
      otaStatusText = nil
    }
    let bundleID = Bundle.main.bundleIdentifier ?? "com.termbridge.ios"
    client.sendControl([
      "t": .string("ios_ota_check"),
      "requestId": .string("ota-\(UUID().uuidString.prefix(8))"),
      "bundleId": .string(bundleID),
    ])
  }

  func kill(_ session: SessionInfo) {
    guard !session.isHerdr else { return }
    client?.sendControl(["t": .string("kill"), "sessionId": .string(session.sessionID)])
    sessions.removeAll { $0.sessionID == session.sessionID }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh() }
  }

  private func connectNow() {
    reconnectWork?.cancel()
    pollWork?.cancel()
    reconnectWork = nil
    pollWork = nil
    client?.disconnect()
    client = nil
    isLoading = !loaded
    fatal = false
    completionTracker.reset()
    activeProfile = SettingsStore.load()

    guard SettingsStore.isConfigured else {
      connectionState = .disconnected
      isLoading = false
      AgentLiveActivityManager.shared.endAll()
      return
    }
    if let error = activeProfile.validationError {
      connectionState = .failed(error)
      isLoading = false
      return
    }
    let next = TermbridgeClient(
      settings: activeProfile,
      listener: self,
      acceptsPeerTools: true,
      quietDiagnostics: consecutiveReconnectFailures > 0
    )
    client = next
    next.connect()
  }

  private func schedulePoll() {
    pollWork?.cancel()
    guard started, isConnected else { return }
    let work = DispatchWorkItem { [weak self] in self?.refresh() }
    pollWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
  }

  private func scheduleReconnect(for message: String) {
    connectionState = .failed(message)
    isLoading = false
    fatal = !shouldRetry(message)
    guard started, !fatal else { return }
    let delay = min(60.0, 3.0 * pow(2.0, Double(min(consecutiveReconnectFailures, 5))))
    consecutiveReconnectFailures += 1
    let work = DispatchWorkItem { [weak self] in self?.connectNow() }
    reconnectWork?.cancel()
    reconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func shouldRetry(_ message: String) -> Bool {
    let fatalWords = ["password", "fingerprint", "authentication", "host not found", "invalid"]
    return !fatalWords.contains { message.localizedCaseInsensitiveContains($0) }
  }

  private func handleToolRequest(_ message: ControlMessage) {
    phoneActions.receive(message)
  }
}

extension SessionListViewModel: TermbridgeClientListener {
  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      connectionState = state
      switch state {
      case .disconnected: if !fatal { scheduleReconnect(for: "Disconnected") }
      case .failed(let message): scheduleReconnect(for: message)
      default: break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      self.activeTransportIsDirect = client.isUsingDirectRoute
      client.sendControl(["t": .string("session_list")])
      phoneActions.connect { [weak client] fields in
        client?.sendControl(fields) == true
      }
      client.sendControl(["t": .string(RemoteDesktopProtocol.subscribe), "deviceId": .string(UIDevice.current.identifierForVendor?.uuidString ?? activeProfile.profileID.uuidString), "foreground": .bool(true)])
      client.sendControl(["t": .string("agents")])
      client.sendControl([
        "t": .string("projects_list"),
        "requestId": .string("proj-init-\(UUID().uuidString.prefix(8))"),
        "includeSuggestions": .bool(true),
      ])
      checkOtaUpdate(manual: false)
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch message.type {
      case RemoteDesktopProtocol.attention:
        NotificationCenter.default.post(name: Notification.Name("termbridgeOpenDesktop"), object: nil)
      case "host_list_result":
        hosts = message.hosts()
        let selected = message.string("selectedHostId")
        SettingsStore.mergeDiscoveredHosts(
          base: activeProfile, hosts: hosts, selectedHostID: selected)
        profiles = SettingsStore.profiles()
        if let selected, let resolved = profiles.first(where: { $0.hostID == selected }) {
          activeProfile = resolved
          SharedExtensionContextStore.sync(settings: resolved, sessions: sessions)
          #if canImport(WidgetKit)
          WidgetCenter.shared.reloadAllTimelines()
          #endif
          let nextCenter = IOSPhoneActionCenter.scoped(to: resolved)
          if nextCenter !== phoneActions {
            phoneActions.disconnect()
            phoneActions = nextCenter
            bindPhoneActions(nextCenter)
          }
          phoneActions.connect { [weak client] fields in
            client?.sendControl(fields) == true
          }
        }
      case "session_list_result":
        loaded = true
        isLoading = false
        consecutiveReconnectFailures = 0
        let next = message.sessions()
        let newlyCompleted = completionTracker.update(next)
        for completed in newlyCompleted {
          NotificationCoordinator.shared.notifyCompletion(completed, profile: activeProfile)
        }
        sessions = SessionInfo.prioritized(next)
        SharedExtensionContextStore.sync(settings: activeProfile, sessions: sessions)
        AgentLiveActivityManager.shared.sync(
          profile: activeProfile,
          sessions: sessions,
          newlyCompleted: newlyCompleted
        )
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
        schedulePoll()
      case "agents_result": agents = Array(Set(message.strings("names"))).sorted()
      case "ios_ota_status":
        let wasManual = isCheckingOtaUpdate
        isCheckingOtaUpdate = false
        let update = message.iosOtaUpdate()
        let apps = message.iosOtaApps()
        otaUpdate = update
        otaApps = apps
        if wasManual {
          if let update {
            let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
            if update.isNewer(thanBuild: currentBuild) {
              otaStatusText = "发现新版 v\(update.version) (Build \(update.build))"
            } else if apps.count > 1 {
              otaStatusText = "当前已是最新，另有 \(apps.count - 1) 个自研测试 App 可安装"
            } else {
              otaStatusText = "当前已是最新 OTA 版本 (Build \(update.build))"
            }
          } else if !apps.isEmpty {
            otaStatusText = "已同步 \(apps.count) 个自研测试 App"
          } else {
            otaStatusText = "Mac 端暂无可用的外网 OTA 安装包"
          }
        }
      case "projects_list_result":
        hasLoadedProjects = true
        if let err = message.string("error"), !err.isEmpty {
          projectError = err
        } else {
          projects = message.projects()
        }
        let dirs = message.strings("availableDirectories")
        if !dirs.isEmpty { availableProjectDirectories = dirs }
        let workspaces = message.strings("availableWorkspaces")
        if !workspaces.isEmpty { availableProjectWorkspaces = workspaces }
      case "project_mutate_result":
        let reqID = message.string("requestId") ?? ""
        let completion = projectMutationCompletions.removeValue(forKey: reqID)
        let ok = message.bool("ok") ?? false
        if ok {
          let updated = message.project()
          if let updated {
            if let idx = projects.firstIndex(where: { $0.id == updated.id }) {
              projects[idx] = updated
            } else {
              projects.insert(updated, at: 0)
            }
          } else if let deletedID = message.string("deletedId") {
            projects.removeAll { $0.id == deletedID }
          }
          completion?(.success(updated))
        } else {
          let detail = message.string("error") ?? "保存项目失败"
          projectError = detail
          completion?(.failure(NSError(
            domain: "TermbridgeProjects", code: -2,
            userInfo: [NSLocalizedDescriptionKey: detail]
          )))
        }
      case "session_directory_result":
        if let reqID = message.string("requestId"),
           let completion = directoryListCompletions.removeValue(forKey: reqID) {
          if let err = message.string("error"), !err.isEmpty {
            completion(.failure(NSError(
              domain: "TermbridgeProjects", code: -3,
              userInfo: [NSLocalizedDescriptionKey: err]
            )))
          } else {
            let resolvedPath = message.string("path") ?? ""
            let truncated = message.bool("truncated") ?? false
            var entries: [ProjectDirectoryEntry] = []
            if case .array(let rawItems) = message.fields["entries"] {
              for item in rawItems {
                if let map = item.mapValue, let name = map["name"]?.stringValue {
                  entries.append(ProjectDirectoryEntry(
                    name: name,
                    isDirectory: map["directory"]?.boolValue ?? false
                  ))
                }
              }
            }
            completion(.success(ProjectDirectoryListing(
              resolvedPath: resolvedPath,
              entries: entries,
              truncated: truncated
            )))
          }
        }
      case "error":
        let detail = message.string("message") ?? "Host rejected the request"
        client.disconnect()
        self.client = nil
        scheduleReconnect(for: detail)
      case "tool_request", "phone_action_event_ack": handleToolRequest(message)
      default: break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
