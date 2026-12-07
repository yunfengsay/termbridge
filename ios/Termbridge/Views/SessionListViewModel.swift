import Combine
import Foundation
import UIKit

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

  private var client: TermbridgeClient?
  private var reconnectWork: DispatchWorkItem?
  private var pollWork: DispatchWorkItem?
  private var started = false
  private var loaded = false
  private var fatal = false
  private var consecutiveReconnectFailures = 0
  private var completionTracker = AgentCompletionTracker()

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
    connectNow()
  }

  func stop() {
    started = false
    reconnectWork?.cancel()
    pollWork?.cancel()
    reconnectWork = nil
    pollWork = nil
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

  func settingsDidChange() {
    loaded = false
    consecutiveReconnectFailures = 0
    sessions = []
    agents = []
    hosts = []
    activeProfile = SettingsStore.load()
    profiles = SettingsStore.profiles()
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
    guard let id = message.string("id"), !id.isEmpty else { return }
    let op = message.string("op") ?? ""
    let args = message.fields["args"]?.mapValue ?? [:]
    switch op {
    case "phone.asset.read":
      do {
        let data = try IOSSelectedAssetStore.shared.readChunk(args: args)
        client?.sendControl([
          "t": .string("tool_response"),
          "id": .string(id),
          "ok": .bool(true),
          "data": .map(data),
        ])
      } catch {
        client?.sendControl([
          "t": .string("tool_response"),
          "id": .string(id),
          "ok": .bool(false),
          "error": .string(error.localizedDescription),
        ])
      }
    case "phone.asset.delete":
      do {
        let data = try IOSSelectedAssetStore.shared.delete(args: args)
        client?.sendControl([
          "t": .string("tool_response"),
          "id": .string(id),
          "ok": .bool(true),
          "data": .map(data),
        ])
      } catch {
        client?.sendControl([
          "t": .string("tool_response"),
          "id": .string(id),
          "ok": .bool(false),
          "error": .string(error.localizedDescription),
        ])
      }
    default:
      client?.sendControl([
        "t": .string("tool_response"),
        "id": .string(id),
        "ok": .bool(false),
        "error": .string("The iOS peer only supports explicitly selected assets (\(op) is not enabled)"),
      ])
    }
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
      client.sendControl([
        "t": .string("peer_register"),
        "deviceId": .string(IOSDeviceIdentity.deviceID()),
        "platform": .string("ios"),
        "name": .string(UIDevice.current.name),
        "role": .string("manager"),
        "capabilities": .array([.string("phone.asset.read.e2ee")]),
      ])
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
        }
      case "session_list_result":
        loaded = true
        isLoading = false
        consecutiveReconnectFailures = 0
        let next = message.sessions()
        for completed in completionTracker.update(next) {
          NotificationCoordinator.shared.notifyCompletion(completed, profile: activeProfile)
        }
        sessions = SessionInfo.prioritized(next)
        schedulePoll()
      case "agents_result": agents = Array(Set(message.strings("names"))).sorted()
      case "error":
        let detail = message.string("message") ?? "Host rejected the request"
        client.disconnect()
        self.client = nil
        scheduleReconnect(for: detail)
      case "tool_request": handleToolRequest(message)
      default: break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
