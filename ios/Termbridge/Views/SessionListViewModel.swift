import Combine
import Foundation
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

@MainActor
final class SessionListViewModel: ObservableObject {
  @Published private(set) var sessions: [SessionInfo] = []
  @Published private(set) var agents: [String] = []
  @Published private(set) var hosts: [HostInfo] = []
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var isLoading = false
  @Published private(set) var activeProfile = SettingsStore.load()
  /// Cloudflare discovery can expand one room into a profile per Mac, so the
  /// sidebar reads this instead of re-reading storage during a view update.
  @Published private(set) var profiles = SettingsStore.profiles()
  @Published private(set) var phoneActions: IOSPhoneActionCenter

  private var client: TermbridgeClient?
  private var reconnectWork: DispatchWorkItem?
  private var pollWork: DispatchWorkItem?
  private var phoneActionsCancellable: AnyCancellable?
  private var started = false
  private var loaded = false
  private var fatal = false
  private var consecutiveReconnectFailures = 0
  private var completionTracker = AgentCompletionTracker()

  init() {
    let initial = SettingsStore.load()
    activeProfile = initial
    profiles = SettingsStore.profiles()
    phoneActions = IOSPhoneActionCenter.scoped(to: initial)
    bindPhoneActions(phoneActions)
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

  /// Foreground return probe: verifies the existing socket is alive rather than
  /// assuming a half-open backgrounded connection can still deliver frames.
  func handleForegroundReturn() {
    guard started else { return }
    if let client, isConnected {
      client.probeAlive(timeout: 2.0)
      refresh()
    } else {
      consecutiveReconnectFailures = 0
      connectNow()
    }
  }

  func settingsDidChange() {
    loaded = false
    consecutiveReconnectFailures = 0
    sessions = []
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
      client.sendControl(["t": .string("session_list")])
      phoneActions.connect { [weak client] fields in
        client?.sendControl(fields) == true
      }
      client.sendControl(["t": .string(RemoteDesktopProtocol.subscribe), "deviceId": .string(UIDevice.current.identifierForVendor?.uuidString ?? activeProfile.profileID.uuidString), "foreground": .bool(true)])
      client.sendControl(["t": .string("agents")])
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
