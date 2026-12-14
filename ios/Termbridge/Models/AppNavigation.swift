import Combine
import Foundation

/// The sidebar is the Mac switcher. A paired Mac is a destination in its own
/// right — selecting one shows that Mac's sessions — so there is no separate
/// "Sessions" entry to disagree with which Mac is active.
enum SidebarItem: Hashable {
  case global
  case mac(UUID)

  var macProfileID: UUID? {
    guard case .mac(let profileID) = self else { return nil }
    return profileID
  }
}

struct TerminalRoute: Hashable, Identifiable {
  let sessionID: String?
  let agent: String
  let displayName: String
  let source: String

  var id: String { sessionID ?? "new:\(agent)" }
  var isHerdr: Bool { source == "herdr" || source == "rex" }

  static func attach(_ session: SessionInfo) -> TerminalRoute {
    TerminalRoute(
      sessionID: session.sessionID, agent: session.agent ?? "shell",
      displayName: session.displayName, source: session.source)
  }

  static func attach(
    sessionID: String, displayName: String, source: String = "pty"
  ) -> TerminalRoute {
    TerminalRoute(sessionID: sessionID, agent: "shell", displayName: displayName, source: source)
  }

  static func create(agent: String) -> TerminalRoute {
    TerminalRoute(
      sessionID: nil, agent: agent, displayName: agent == "shell" ? "Shell" : agent,
      source: "pty")
  }
}

/// Read-only Git review for one attached Session. The Host owns repository
/// discovery, so the route carries the Session ID and nothing filesystem shaped.
struct ReviewRoute: Hashable, Identifiable {
  let sessionID: String
  let displayName: String
  let mode: ReviewMode

  var id: String { "review:\(sessionID):\(mode.rawValue)" }

  static func open(sessionID: String, displayName: String, mode: String?) -> ReviewRoute {
    ReviewRoute(
      sessionID: sessionID, displayName: displayName, mode: ReviewMode.named(mode) ?? .files)
  }
}

extension Notification.Name {
  static let termbridgeOpenSession = Notification.Name("termbridge.open.session")
}

enum NotificationRouteKey {
  static let kind = "kind"
  static let hostID = "hostId"
  static let sessionID = "sessionId"
  static let displayName = "displayName"
  static let source = "source"
}

/// Typed destination carried inside local notification `userInfo` payloads.
/// Remains backwards-compatible with legacy notifications that omit `kind` and carry only `sessionId`.
enum NotificationRoute: Equatable, Sendable {
  case session(SessionDeepLink)
  case global(hostID: String)
  case globalCall(hostID: String)
  case desktop(hostID: String)
  case phoneActions(hostID: String)

  init?(userInfo: [AnyHashable: Any]) {
    let kind = (userInfo[NotificationRouteKey.kind] as? String)?.lowercased()
    let hostID = userInfo[NotificationRouteKey.hostID] as? String ?? ""
    switch kind {
    case "global":
      self = .global(hostID: hostID)
    case "global_call":
      self = .globalCall(hostID: hostID)
    case "desktop":
      self = .desktop(hostID: hostID)
    case "phone_actions":
      self = .phoneActions(hostID: hostID)
    case "session", nil:
      guard let session = SessionDeepLink(userInfo: userInfo) else { return nil }
      self = .session(session)
    default:
      if let session = SessionDeepLink(userInfo: userInfo) {
        self = .session(session)
      } else {
        return nil
      }
    }
  }

  var userInfo: [String: String] {
    switch self {
    case .session(let link):
      return [
        NotificationRouteKey.kind: "session",
        NotificationRouteKey.hostID: link.hostID,
        NotificationRouteKey.sessionID: link.sessionID,
        NotificationRouteKey.displayName: link.displayName,
        NotificationRouteKey.source: link.source,
      ]
    case .global(let hostID):
      return [
        NotificationRouteKey.kind: "global",
        NotificationRouteKey.hostID: hostID,
      ]
    case .globalCall(let hostID):
      return [
        NotificationRouteKey.kind: "global_call",
        NotificationRouteKey.hostID: hostID,
      ]
    case .desktop(let hostID):
      return [
        NotificationRouteKey.kind: "desktop",
        NotificationRouteKey.hostID: hostID,
      ]
    case .phoneActions(let hostID):
      return [
        NotificationRouteKey.kind: "phone_actions",
        NotificationRouteKey.hostID: hostID,
      ]
    }
  }
}

/// `termbridge://review?host=…&id=…&name=…&mode=working` opens the read-only Git
/// review for one Session, the same route the terminal's own entry point pushes.
struct ReviewDeepLink: Equatable {
  let hostID: String
  let sessionID: String
  let displayName: String
  let mode: ReviewMode

  init?(url: URL) {
    guard url.scheme?.lowercased() == "termbridge", url.host?.lowercased() == "review",
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let sessionID = components.queryItems?.first(where: { $0.name == "id" })?.value,
      !sessionID.isEmpty else { return nil }
    let value: (String) -> String? = { name in
      components.queryItems?.first(where: { $0.name == name })?.value
    }
    hostID = value("host") ?? ""
    self.sessionID = sessionID
    displayName = value("name") ?? "Agent"
    mode = ReviewMode.named(value("mode")) ?? .working
  }

  var route: ReviewRoute {
    ReviewRoute(sessionID: sessionID, displayName: displayName, mode: mode)
  }
}

struct SessionDeepLink: Equatable, Sendable {
  let hostID: String
  let sessionID: String
  let displayName: String
  let source: String

  init(hostID: String, sessionID: String, displayName: String, source: String) {
    self.hostID = hostID
    self.sessionID = sessionID
    self.displayName = displayName
    self.source = source
  }

  init?(url: URL) {
    guard url.scheme?.lowercased() == "termbridge", url.host?.lowercased() == "session",
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let sessionID = components.queryItems?.first(where: { $0.name == "id" })?.value,
      !sessionID.isEmpty else { return nil }
    let value: (String) -> String? = { name in
      components.queryItems?.first(where: { $0.name == name })?.value
    }
    self.hostID = value("host") ?? ""
    self.sessionID = sessionID
    displayName = value("name") ?? "Agent"
    source = value("source") ?? "herdr"
  }

  init?(userInfo: [AnyHashable: Any]) {
    guard let sessionID = userInfo[NotificationRouteKey.sessionID] as? String,
      !sessionID.isEmpty else { return nil }
    hostID = userInfo[NotificationRouteKey.hostID] as? String ?? ""
    self.sessionID = sessionID
    displayName = userInfo[NotificationRouteKey.displayName] as? String ?? "Agent"
    source = userInfo[NotificationRouteKey.source] as? String ?? "herdr"
  }
}

enum PendingExternalDestination: Equatable, Sendable {
  case notification(NotificationRoute)
  case url(URL)
}

struct PendingNavigationEvent: Equatable, Identifiable, Sendable {
  let id: UUID
  let destination: PendingExternalDestination

  init(id: UUID = UUID(), destination: PendingExternalDestination) {
    self.id = id
    self.destination = destination
  }
}

/// Holds external navigation triggers (Notification Center taps, Live Activity / Widget deep links)
/// until the scene is actually active and mounted.
///
/// Unlike `@Published` (which emits inside `willSet`, before storage is updated — causing a
/// synchronous subscriber calling `take()` to read `nil` and silently drop the tap), `didStage`
/// emits strictly *after* `pending` is committed.
@MainActor
final class PendingNavigationStore {
  static let shared = PendingNavigationStore()

  private(set) var pending: PendingNavigationEvent?
  let didStage = PassthroughSubject<PendingNavigationEvent, Never>()

  init() {}

  func stage(_ destination: PendingExternalDestination) {
    let event = PendingNavigationEvent(destination: destination)
    pending = event
    didStage.send(event)
  }

  func take(isActive: Bool, hasAppeared: Bool) -> PendingNavigationEvent? {
    guard isActive && hasAppeared, let event = pending else { return nil }
    pending = nil
    return event
  }

  func clear() {
    pending = nil
  }
}
