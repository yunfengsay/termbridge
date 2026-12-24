import CryptoKit
import Foundation
import Network
import Security

#if canImport(UIKit)
  import UIKit
#endif

/// Monitors OS network interface / route transitions (Wi-Fi <-> 5G, VPN/proxy flips)
/// so active `TermbridgeClient` connections immediately probe liveness and `RouteSelectionCache`
/// invalidates stale LAN verdicts when switching networks.
final class NetworkPathObserver: @unchecked Sendable {
  static let shared = NetworkPathObserver()
  static let pathDidChangeNotification = Notification.Name("TermbridgeClient.networkPathDidChange")

  private let monitor = NWPathMonitor()
  private let queue = DispatchQueue(label: "com.termbridge.network-path-monitor")
  private let stateLock = NSLock()
  private var lastSignature: String?
  private var _snapshot: NetworkPathSnapshot = .unknown

  var currentSnapshot: NetworkPathSnapshot {
    stateLock.withLock { _snapshot }
  }

  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      let interfaces = path.availableInterfaces
        .map { "\($0.type):\($0.name)" }
        .sorted()
        .joined(separator: ",")
      let isCellularOnly = path.usesInterfaceType(.cellular)
        && !path.usesInterfaceType(.wifi)
        && !path.usesInterfaceType(.wiredEthernet)
      let allowsLAN = path.status == .satisfied && !isCellularOnly
      let signature = "\(path.status)|\(interfaces)|\(path.isExpensive)|\(path.isConstrained)|lan:\(allowsLAN)"
      let nextSnapshot = NetworkPathSnapshot(signature: signature, allowsLAN: allowsLAN)
      let changed = self.stateLock.withLock { () -> Bool in
        let previous = self.lastSignature
        self.lastSignature = signature
        self._snapshot = nextSnapshot
        return previous != nil && previous != signature
      }
      guard changed else { return }
      RouteSelectionCache.shared.invalidateForNetworkChange(newSignature: signature)
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: Self.pathDidChangeNotification, object: nil)
      }
    }
    monitor.start(queue: queue)
  }
}

/// Single-flight background LAN reachability prober.
/// Runs a bounded silent handshake against a profile's direct LAN route without interrupting
/// the active Relay session; when LAN becomes reachable, caches the verdict and posts
/// `.termbridgeDirectRouteDidBecomeAvailable` so preview pools and session lists can upgrade.
final class SmartRouteProber: @unchecked Sendable {
  static let shared = SmartRouteProber()

  private final class ActiveProbe: TermbridgeClientListener {
    let routeSetKey: String
    let configuredSettings: ConnectionSettings
    let directRoute: ConnectionRoute
    let fallbackRelay: ConnectionRoute
    let network: NetworkPathSnapshot
    let onFinish: () -> Void
    private var client: TermbridgeClient?
    private var deadline: DispatchWorkItem?
    private var settled = false

    init(
      configuredSettings: ConnectionSettings,
      directRoute: ConnectionRoute,
      fallbackRelay: ConnectionRoute,
      network: NetworkPathSnapshot,
      timeout: TimeInterval,
      onFinish: @escaping () -> Void
    ) {
      self.routeSetKey = configuredSettings.routeSetKey
      self.configuredSettings = configuredSettings
      self.directRoute = directRoute
      self.fallbackRelay = fallbackRelay
      self.network = network
      self.onFinish = onFinish

      let directSettings = configuredSettings.applyingRoute(directRoute)
      let probeClient = TermbridgeClient(
        settings: directSettings,
        listener: self,
        acceptsPeerTools: false,
        quietDiagnostics: true,
        allowSmartRouteSelection: false
      )
      self.client = probeClient
      let timer = DispatchWorkItem { [weak self] in
        self?.complete(succeeded: false)
      }
      self.deadline = timer
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer)
      probeClient.connect()
    }

    func cancel() {
      complete(succeeded: false, recordFailure: false)
    }

    private func complete(succeeded: Bool, recordFailure: Bool = true) {
      guard !settled else { return }
      settled = true
      deadline?.cancel()
      deadline = nil
      let oldClient = client
      client = nil
      oldClient?.disconnect()

      if succeeded {
        let upgraded = RouteSelectionCache.shared.recordDirectSuccess(
          for: configuredSettings,
          route: directRoute,
          network: network
        )
        if upgraded {
          DispatchQueue.main.async {
            NotificationCenter.default.post(
              name: .termbridgeDirectRouteDidBecomeAvailable,
              object: nil,
              userInfo: [
                "profileID": self.configuredSettings.profileID,
                "routeSetKey": self.routeSetKey,
                "relayURL": self.directRoute.relayURL,
              ]
            )
          }
        }
      } else if recordFailure {
        RouteSelectionCache.shared.recordDirectFailure(
          for: configuredSettings,
          fallbackRelay: fallbackRelay,
          network: network
        )
      }
      onFinish()
    }

    func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
      guard self.client === client else { return }
      switch state {
      case .failed, .disconnected:
        complete(succeeded: false)
      default:
        break
      }
    }

    func clientIsReady(_ client: TermbridgeClient) {
      guard self.client === client else { return }
      // If no specific hostID is pinned, handshake readiness is sufficient.
      if configuredSettings.hostID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        complete(succeeded: true)
      }
    }

    func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
      guard self.client === client else { return }
      if message.type == "error" {
        complete(succeeded: false)
        return
      }
      if message.type == "host_list_result" {
        let targetHost = configuredSettings.hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        if targetHost.isEmpty {
          complete(succeeded: true)
          return
        }
        let hosts = message.hosts()
        let selected = message.string("selectedHostId")
        let matched = selected == targetHost || hosts.contains(where: { $0.hostID == targetHost })
        complete(succeeded: matched)
      }
    }

    func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
  }

  private let lock = NSLock()
  private var inFlight: [String: ActiveProbe] = [:]

  func probeIfNeeded(for settings: ConnectionSettings, force: Bool = false, timeout: TimeInterval = 0.75) {
    let network = NetworkPathObserver.shared.currentSnapshot
    guard let directRoute = RouteSelectionCache.shared.shouldBackgroundProbe(
      for: settings,
      network: network,
      force: force
    ), let fallbackRelay = settings.relayRoutes.first else {
      return
    }
    let key = settings.routeSetKey
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let shouldStart = self.lock.withLock { self.inFlight[key] == nil }
      guard shouldStart else { return }
      let probe = ActiveProbe(
        configuredSettings: settings,
        directRoute: directRoute,
        fallbackRelay: fallbackRelay,
        network: network,
        timeout: timeout
      ) { [weak self] in
        self?.lock.withLock {
          self?.inFlight.removeValue(forKey: key)
        }
      }
      self.lock.withLock {
        self.inFlight[key] = probe
      }
    }
  }
}

enum ConnectionState: Equatable {
  case connecting
  case authenticating
  case connected
  case disconnected
  case failed(String)
}

protocol TermbridgeClientListener: AnyObject {
  func client(_ client: TermbridgeClient, changedState state: ConnectionState)
  func clientIsReady(_ client: TermbridgeClient)
  func client(_ client: TermbridgeClient, receivedControl message: ControlMessage)
  func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int)
}

final class TermbridgeClient: NSObject {
  // Groups this running App's sockets without claiming a persistent device identity.
  private static let clientInstanceId = UUID().uuidString.lowercased()
  typealias DiagnosticHandler = (String, [String: String]) -> Void
  private final class DiagnosticSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: DiagnosticHandler?
    func set(_ handler: DiagnosticHandler?) { lock.lock(); self.handler = handler; lock.unlock() }
    func get() -> DiagnosticHandler? { lock.lock(); defer { lock.unlock() }; return handler }
  }
  private static let diagnostics = DiagnosticSink()
  static func setDiagnosticHandler(_ handler: DiagnosticHandler?) { diagnostics.set(handler) }
  private let diagnosticHandler: DiagnosticHandler?
  private let diagnosticID = UUID().uuidString
  private let configuredSettings: ConnectionSettings
  private let allowSmartRouteSelection: Bool
  private var settings: ConnectionSettings
  private var preReadyFallbackRoute: ConnectionRoute?
  private var activeNetworkSnapshot: NetworkPathSnapshot = .unknown
  private var directRaceTimer: DispatchWorkItem?
  private weak var listener: TermbridgeClientListener?
  private var urlSession: URLSession?
  private let socketLock = NSLock()
  private var socket: RelayWebSocket?
  private var pingTimer: DispatchSourceTimer?
  private var helloConfirmTimer: DispatchWorkItem?
  private var handshakeReadyEmitted = false
  private var pingSequence: UInt64 = 0
  private var awaitingPongSequence: UInt64 = 0
  private var pathObserverToken: NSObjectProtocol?
  private let transportQueue = DispatchQueue(label: "com.termbridge.ios.websocket")
  private var closedByClient = false
  private var failureReported = false
  private var _transportError: NSError?
  var transportError: NSError? { socketLock.withLock { _transportError } }
  var activeRoute: ConnectionRoute { socketLock.withLock { settings.primaryRoute } }
  var isUsingDirectRoute: Bool { socketLock.withLock { settings.isDirectConnection } }
  var activeEndpointURL: String { socketLock.withLock { settings.relayURL } }
  private let acceptsPeerTools: Bool
  private let quietDiagnostics: Bool
  private var loggedControlEvents: Set<String> = []

  private struct TornDownTransport {
    let task: RelayWebSocket?
    let session: URLSession?
    let timer: DispatchSourceTimer?
    let helloTimer: DispatchWorkItem?
    let raceTimer: DispatchWorkItem?
    let pathObserver: NSObjectProtocol?
  }

  /// Breaks the strong `URLSession -> delegate` cycle so sessions are always invalidated and released.
  private final class WeakSessionDelegate: NSObject, URLSessionWebSocketDelegate {
    weak var owner: TermbridgeClient?
    init(owner: TermbridgeClient) { self.owner = owner }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
      owner?.handleDidFinishCollecting(session, task: task, metrics: metrics)
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
      owner?.handleWebSocketDidOpen(session, task: webSocketTask, protocol: `protocol`)
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
      owner?.handleWebSocketDidClose(session, task: webSocketTask, code: closeCode, reason: reason)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      owner?.handleTaskDidComplete(session, task: task, error: error)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
      guard let owner else {
        completionHandler(.cancelAuthenticationChallenge, nil)
        return
      }
      owner.handleAuthChallenge(session, challenge: challenge, completionHandler: completionHandler)
    }
  }

  init(settings: ConnectionSettings, listener: TermbridgeClientListener, acceptsPeerTools: Bool = false,
       quietDiagnostics: Bool = false,
       allowSmartRouteSelection: Bool = true,
       diagnostics: DiagnosticHandler? = nil) {
    self.configuredSettings = settings
    self.settings = settings
    self.allowSmartRouteSelection = allowSmartRouteSelection
    self.listener = listener
    self.acceptsPeerTools = acceptsPeerTools
    self.quietDiagnostics = quietDiagnostics
    self.diagnosticHandler = diagnostics ?? Self.diagnostics.get()
    super.init()
  }

  deinit {
    let tornDown = socketLock.withLock { () -> TornDownTransport in
      closedByClient = true
      return extractTransportLocked()
    }
    cancelTransport(tornDown, closeCode: .normalClosure, reason: nil)
  }

  /// Transfer an already authenticated transport without dropping queued frames.
  /// Delivery resolves the current listener on the main queue, so the owner
  /// must change on that same queue (for example creation -> terminal).
  @MainActor
  func transferListener(to listener: TermbridgeClientListener) {
    self.listener = listener
  }

  private func isCurrentSocket(_ task: RelayWebSocket) -> Bool {
    socketLock.withLock { socket === task }
  }

  func connect() {
    let network = NetworkPathObserver.shared.currentSnapshot
    let plan: RouteConnectPlan = allowSmartRouteSelection
      ? RouteSelectionCache.shared.plan(for: configuredSettings, network: network)
      : .single(primary: configuredSettings.primaryRoute, fallback: nil, backgroundProbeDirect: nil)

    let chosenRoute: ConnectionRoute
    let fallbackRoute: ConnectionRoute?
    let raceDeadline: TimeInterval?
    let backgroundProbeDirect: ConnectionRoute?

    switch plan {
    case .single(let primary, let fallback, let bgProbe):
      chosenRoute = primary
      fallbackRoute = fallback
      raceDeadline = nil
      backgroundProbeDirect = bgProbe
    case .race(let direct, let relay, let headStart):
      chosenRoute = direct
      fallbackRoute = relay
      raceDeadline = headStart
      backgroundProbeDirect = nil
    }

    let canConnect = socketLock.withLock { () -> Bool in
      guard socket == nil else { return false }
      closedByClient = false
      failureReported = false
      handshakeReadyEmitted = false
      _transportError = nil
      loggedControlEvents.removeAll()
      settings = configuredSettings.applyingRoute(chosenRoute)
      preReadyFallbackRoute = fallbackRoute
      activeNetworkSnapshot = network
      return true
    }
    guard canConnect else { return }
    _ = NetworkPathObserver.shared
    installPathObserver()
    diagnose("connect")
    emitState(.connecting)

    if backgroundProbeDirect != nil {
      SmartRouteProber.shared.probeIfNeeded(for: configuredSettings)
    }

    openActiveTransport(directRaceDeadline: raceDeadline)
  }

  private func openActiveTransport(directRaceDeadline: TimeInterval?) {
    let currentSettings = socketLock.withLock { settings }
    guard let url = URL(string: currentSettings.relayURL.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
      fail("Invalid relay URL")
      return
    }
    if currentSettings.isDirectConnection {
      let scheme = url.scheme?.lowercased() ?? ""
      guard ["ws", "wss"].contains(scheme), url.host != nil else {
        fail("Invalid direct URL"); return
      }
      // Plain WS opens a BSD socket, as curl does: no system proxy is consulted or
      // used as a fallback. Legacy WSS keeps Network.framework for its pinned TLS.
      let task: DirectRelayWebSocket = scheme == "ws" ? SocketWebSocket(url: url)
        : DirectWebSocket(url: url, parameters: DirectWebSocket.parameters(
          fingerprint: currentSettings.normalizedFingerprint, secure: true))
      task.onOpen = { [weak self, weak task] in
        guard let self, let task, self.isCurrentSocket(task) else { return }
        self.diagnose("websocket_open"); self.emitState(.authenticating)
      }
      task.onEvent = { [weak self, weak task] event, fields in
        guard let self, let task, self.isCurrentSocket(task) else { return }
        self.diagnose(event, fields)
      }
      task.onClose = { [weak self, weak task] code in
        guard let self, let task else { return }
        self.didClose(task, code: code, reason: nil)
      }
      let installed = socketLock.withLock { () -> Bool in
        guard socket == nil, !closedByClient, !failureReported else { return false }
        socket = task
        return true
      }
      guard installed else {
        task.cancel(with: .normalClosure, reason: nil)
        return
      }
      if let directRaceDeadline {
        armDirectRaceDeadline(for: task, seconds: directRaceDeadline)
      }
      startPingTimer(for: task)
      task.resume(); receiveNext(from: task)
      return
    }
    let configuration = Self.sessionConfiguration(for: currentSettings)
    let queue = OperationQueue()
    queue.name = "com.termbridge.ios.urlsession"
    queue.maxConcurrentOperationCount = 1
    let session = URLSession(configuration: configuration, delegate: WeakSessionDelegate(owner: self), delegateQueue: queue)
    var request = URLRequest(url: url)
    if url.scheme?.lowercased() == "wss",
      currentSettings.isHostedRoom,
      !currentSettings.secret.isEmpty
    {
      request.setValue(currentSettings.secret, forHTTPHeaderField: "X-Termbridge-Room-Key")
    }
    let task = session.webSocketTask(with: request)
    task.maximumMessageSize = 2 * 1024 * 1024
    let installed = socketLock.withLock { () -> Bool in
      guard socket == nil, !closedByClient, !failureReported else { return false }
      urlSession = session
      socket = task
      return true
    }
    guard installed else {
      task.cancel(with: .normalClosure, reason: nil)
      session.invalidateAndCancel()
      return
    }
    startPingTimer(for: task)
    task.resume()
    receiveNext(from: task)
  }

  private func armDirectRaceDeadline(for task: RelayWebSocket, seconds: TimeInterval) {
    let work = DispatchWorkItem { [weak self, weak task] in
      guard let self, let task else { return }
      _ = self.attemptFallbackToRelayIfAvailable(
        reason: "Direct LAN probe timed out (\(Int(seconds * 1000))ms); falling back to relay",
        from: task
      )
    }
    let installed = socketLock.withLock { () -> Bool in
      guard socket === task, !closedByClient, !failureReported, !handshakeReadyEmitted, preReadyFallbackRoute != nil else {
        return false
      }
      directRaceTimer?.cancel()
      directRaceTimer = work
      return true
    }
    if installed {
      transportQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
  }

  /// Transparently switches from an unreachable direct LAN route to the profile's Relay route
  /// before `handshakeReadyEmitted` is reached, without surfacing a transient failure to the caller.
  private func attemptFallbackToRelayIfAvailable(reason: String, from task: RelayWebSocket?) -> Bool {
    let transition = socketLock.withLock { () -> (tornDown: TornDownTransport, fallback: ConnectionRoute, network: NetworkPathSnapshot)? in
      guard !closedByClient, !failureReported, !handshakeReadyEmitted,
            let fallback = preReadyFallbackRoute else { return nil }
      if let task, socket !== task { return nil }
      preReadyFallbackRoute = nil
      let oldTask = socket
      let oldSession = urlSession
      let oldTimer = pingTimer
      let oldHello = helloConfirmTimer
      let oldRace = directRaceTimer
      socket = nil
      urlSession = nil
      pingTimer = nil
      helloConfirmTimer = nil
      directRaceTimer = nil
      awaitingPongSequence = 0
      loggedControlEvents.removeAll()
      settings = configuredSettings.applyingRoute(fallback)
      let tornDown = TornDownTransport(
        task: oldTask,
        session: oldSession,
        timer: oldTimer,
        helloTimer: oldHello,
        raceTimer: oldRace,
        pathObserver: nil
      )
      return (tornDown, fallback, activeNetworkSnapshot)
    }
    guard let transition else { return false }
    RouteSelectionCache.shared.recordDirectFailure(
      for: configuredSettings,
      fallbackRelay: transition.fallback,
      network: transition.network
    )
    diagnose("direct_fallback_to_relay", ["reason": String(reason.prefix(120))])
    cancelTransport(transition.tornDown, closeCode: .normalClosure, reason: nil)
    openActiveTransport(directRaceDeadline: nil)
    return true
  }

  /// Internal test seam for deterministic concurrent lifecycle tests with a mock `RelayWebSocket`.
  func connectForTesting(task: RelayWebSocket) {
    let installed = socketLock.withLock { () -> Bool in
      guard socket == nil else { return false }
      closedByClient = false
      failureReported = false
      handshakeReadyEmitted = false
      _transportError = nil
      loggedControlEvents.removeAll()
      socket = task
      return true
    }
    guard installed else { return }
    diagnose("connect")
    emitState(.connecting)
    startPingTimer(for: task)
    task.resume()
    receiveNext(from: task)
  }

  static func sessionConfiguration(for settings: ConnectionSettings) -> URLSessionConfiguration {
    let url = URL(string: settings.relayURL)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    if LANConnection.isPrivate(url?.host ?? "") || settings.isDirectConnection {
      configuration.connectionProxyDictionary = [:]
    }
    configuration.timeoutIntervalForRequest = 12
    configuration.waitsForConnectivity = false
    return configuration
  }

  /// Caller must hold `socketLock`. Atomically extracts all transport objects and nils
  /// them out so no other thread can retain a DispatchSourceTimer / task while it is being torn down.
  private func extractTransportLocked() -> TornDownTransport {
    let tornDown = TornDownTransport(
      task: socket,
      session: urlSession,
      timer: pingTimer,
      helloTimer: helloConfirmTimer,
      raceTimer: directRaceTimer,
      pathObserver: pathObserverToken
    )
    socket = nil
    urlSession = nil
    pingTimer = nil
    helloConfirmTimer = nil
    directRaceTimer = nil
    preReadyFallbackRoute = nil
    pathObserverToken = nil
    handshakeReadyEmitted = false
    awaitingPongSequence = 0
    return tornDown
  }

  /// Must be called outside `socketLock` on the single extracted local snapshot.
  private func cancelTransport(
    _ tornDown: TornDownTransport,
    closeCode: URLSessionWebSocketTask.CloseCode?,
    reason: Data?
  ) {
    tornDown.timer?.cancel()
    tornDown.helloTimer?.cancel()
    tornDown.raceTimer?.cancel()
    if let observer = tornDown.pathObserver {
      NotificationCenter.default.removeObserver(observer)
    }
    if let closeCode {
      tornDown.task?.cancel(with: closeCode, reason: reason)
    }
    tornDown.session?.invalidateAndCancel()
  }

  private func installPathObserver() {
    let token = NotificationCenter.default.addObserver(
      forName: NetworkPathObserver.pathDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.probeAlive(timeout: 2.0)
      if self.allowSmartRouteSelection && !self.isUsingDirectRoute && self.configuredSettings.hasSmartRouteCandidates {
        SmartRouteProber.shared.probeIfNeeded(for: self.configuredSettings, force: true)
      }
    }
    let previous = socketLock.withLock { () -> NSObjectProtocol? in
      let old = pathObserverToken
      pathObserverToken = token
      return old
    }
    if let previous {
      NotificationCenter.default.removeObserver(previous)
    }
  }

  /// Actively verifies that the current WebSocket is truly alive (not a half-open
  /// zombie left over after iOS background suspension or Wi-Fi/5G handover).
  /// On timeout or error, tears down the dead socket immediately so callers reconnect now.
  func probeAlive(timeout: TimeInterval = 2.5, completion: ((Bool) -> Void)? = nil) {
    let target: (task: RelayWebSocket, seq: UInt64)? = socketLock.withLock {
      guard let task = socket, !closedByClient, !failureReported, task.state == .running else {
        return nil
      }
      pingSequence &+= 1
      if pingSequence == 0 { pingSequence = 1 }
      awaitingPongSequence = pingSequence
      return (task, pingSequence)
    }
    guard let target else {
      if let completion {
        DispatchQueue.main.async { completion(false) }
      }
      return
    }
    let isDirect = socketLock.withLock { settings.isDirectConnection }
    let queue = isDirect ? DispatchQueue.main : transportQueue
    let boundedTimeout = max(0.5, min(10.0, timeout))
    let completionLock = NSLock()
    var settled = false
    let finish: (Bool) -> Void = { alive in
      let shouldRun = completionLock.withLock { () -> Bool in
        guard !settled else { return false }
        settled = true
        return true
      }
      guard shouldRun, let completion else { return }
      DispatchQueue.main.async { completion(alive) }
    }
    queue.asyncAfter(deadline: .now() + boundedTimeout) { [weak self, weak task = target.task] in
      guard let self, let task else { finish(false); return }
      let timedOut = self.socketLock.withLock {
        self.socket === task && !self.closedByClient && !self.failureReported && self.awaitingPongSequence == target.seq
      }
      if timedOut {
        self.diagnose("probe_timeout")
        self.fail("WebSocket liveness probe timed out", from: task)
        finish(false)
      } else {
        let stillAlive = self.socketLock.withLock {
          self.socket === task && !self.closedByClient && !self.failureReported
        }
        finish(stillAlive)
      }
    }
    target.task.sendPing { [weak self, weak task = target.task] error in
      guard let self, let task else { finish(false); return }
      let active = self.socketLock.withLock { () -> Bool in
        guard self.socket === task, !self.closedByClient, !self.failureReported else { return false }
        if self.awaitingPongSequence == target.seq { self.awaitingPongSequence = 0 }
        return true
      }
      guard active else { finish(false); return }
      if let error {
        self.diagnose("probe_failed")
        self.fail(error, from: task)
        finish(false)
      } else {
        finish(true)
      }
    }
  }

  func disconnect() {
    let tornDown = socketLock.withLock { () -> TornDownTransport in
      closedByClient = true
      return extractTransportLocked()
    }
    cancelTransport(tornDown, closeCode: .normalClosure, reason: nil)
    if tornDown.task != nil { diagnose("disconnect_requested") }
  }

  @discardableResult
  func sendControl(_ fields: [String: MessagePackValue]) -> Bool {
    sendControl(fields, completion: nil)
  }

  @discardableResult
  func sendControl(
    _ fields: [String: MessagePackValue],
    completion: ((Error?) -> Void)?
  ) -> Bool {
    guard let data = try? FrameCodec.control(fields) else {
      if let completion {
        DispatchQueue.main.async { completion(URLError(.cannotParseResponse)) }
      }
      return false
    }
    return send(data, completion: completion)
  }

  @discardableResult
  func sendPTYInput(sid: Int, data: Data) -> Bool {
    sendPTYInput(sid: sid, data: data, completion: nil)
  }

  @discardableResult
  func sendPTYInput(
    sid: Int,
    data: Data,
    completion: ((Error?) -> Void)?
  ) -> Bool {
    guard !data.isEmpty else {
      if let completion {
        DispatchQueue.main.async { completion(nil) }
      }
      return false
    }
    return send(FrameCodec.ptyInput(sid: sid, data: data), completion: completion)
  }

  @discardableResult
  func sendResize(sid: Int, cols: Int, rows: Int) -> Bool {
    send(FrameCodec.resize(sid: sid, cols: max(2, cols), rows: max(2, rows)))
  }

  private func receiveNext(from task: RelayWebSocket) {
    task.receive { [weak self, weak task] result in
      guard let self, let task, self.isCurrentSocket(task) else { return }
      switch result {
      case .success(let message):
        self.socketLock.withLock {
          if self.socket === task { self.awaitingPongSequence = 0 }
        }
        switch message {
        case .data(let data): self.handle(data, from: task)
        case .string: self.fail("Relay sent a text frame", from: task)
        @unknown default: self.fail("Relay sent an unknown WebSocket message", from: task)
        }
        if self.isCurrentSocket(task) { self.receiveNext(from: task) }
      case .failure(let error):
        self.fail(error, from: task)
      }
    }
  }

  private func handle(_ data: Data, from task: RelayWebSocket) {
    let frame: IncomingFrame
    do {
      frame = try FrameCodec.decode(data)
    } catch {
      fail("Protocol error: \(error.localizedDescription)", from: task)
      return
    }
    switch frame {
    case .control(let message):
      if message.type == "auth_challenge" {
        diagnose("auth_challenge")
        handleAuthentication(message, task: task)
      } else if message.type == "tool_request" && !acceptsPeerTools {
        // A viewer must reject immediately, even when an older Host routes it
        // as a legacy CLI. Only an explicit app-level executor opts in.
        if let id = message.string("id") {
          sendControl(["t": .string("tool_response"), "id": .string(id), "ok": .bool(false),
            "error": .string("This viewer does not expose Peer tools; use a registered Mac App or CLI executor")])
        }
      } else {
        if ["host_list_result", "session_list_result"].contains(message.type) {
          let shouldLog = socketLock.withLock { loggedControlEvents.insert(message.type).inserted }
          if shouldLog { diagnose(message.type) }
        }
        if message.type == "error" {
          let detail = message.string("message") ?? ""
          diagnose("server_rejected", ["cause": Self.failureCategory(detail)])
          if attemptFallbackToRelayIfAvailable(reason: detail.isEmpty ? "Direct relay rejected request" : detail, from: task) {
            return
          }
        } else {
          // Any non-error control frame after `hello` (such as `host_list_result` or
          // `relay_topology`) confirms the relay accepted routing to the target Host.
          confirmHandshakeReady(for: task)
        }
        emit { $0.client(self, receivedControl: message) }
      }
    case .ptyOutput(let sid, let payload):
      confirmHandshakeReady(for: task)
      emit { $0.client(self, receivedPTYOutput: payload, sid: sid) }
    case .ptyInput, .resize:
      break
    }
  }

  private func handleAuthentication(_ message: ControlMessage, task: RelayWebSocket) {
    let currentSettings = socketLock.withLock { settings }
    if message.bool("required") == true && currentSettings.secret.isEmpty {
      fail("This relay requires its shared password", from: task)
      return
    }
    guard let nonce = message.string("nonce"), !nonce.isEmpty else {
      fail("Relay sent an invalid authentication challenge", from: task)
      return
    }
    let response: Data
    let hello: Data
    do {
      response = try FrameCodec.control([
        "t": .string("auth_response"),
        "mac": .string(HMACHelper.sha256Hex(secret: currentSettings.secret, nonce: nonce)),
      ])
      hello = try FrameCodec.control([
        "t": .string("hello"),
        "role": .string("client"),
        "hostId": .string(currentSettings.hostID.trimmingCharacters(in: .whitespacesAndNewlines)),
        "name": .string(clientName),
        "wantsHosts": .bool(true),
        "wantsTopology": .bool(true),
        "clientInstanceId": .string(Self.clientInstanceId),
      ])
    } catch {
      fail("Could not encode authentication", from: task)
      return
    }
    task.send(.data(response)) { [weak self, weak task] error in
      guard let self, let task, self.isCurrentSocket(task) else { return }
      if let error {
        self.fail(error, from: task)
        return
      }
      self.diagnose("auth_response_sent")
      task.send(.data(hello)) { [weak self, weak task] error in
        guard let self, let task, self.isCurrentSocket(task) else { return }
        if let error {
          self.fail(error, from: task)
          return
        }
        self.diagnose("hello_sent")
        // Wait briefly for the relay's immediate `host_list_result` / `relay_topology`
        // (or rejection close) before declaring `.connected` + `clientIsReady`, with a
        // short 350ms fallback for legacy/mock relays that do not echo a host list.
        let fallback = DispatchWorkItem { [weak self, weak task] in
          guard let self, let task else { return }
          self.confirmHandshakeReady(for: task)
        }
        let installed = self.socketLock.withLock { () -> Bool in
          guard self.socket === task, !self.closedByClient, !self.failureReported, !self.handshakeReadyEmitted else {
            return false
          }
          self.helloConfirmTimer?.cancel()
          self.helloConfirmTimer = fallback
          return true
        }
        if installed {
          self.transportQueue.asyncAfter(deadline: .now() + 0.35, execute: fallback)
        }
      }
    }
  }

  private func confirmHandshakeReady(for task: RelayWebSocket) {
    let readyMeta = socketLock.withLock { () -> (route: ConnectionRoute, network: NetworkPathSnapshot)? in
      guard socket === task, !closedByClient, !failureReported, !handshakeReadyEmitted else {
        return nil
      }
      handshakeReadyEmitted = true
      helloConfirmTimer?.cancel()
      helloConfirmTimer = nil
      directRaceTimer?.cancel()
      directRaceTimer = nil
      preReadyFallbackRoute = nil
      return (settings.primaryRoute, activeNetworkSnapshot)
    }
    guard let readyMeta else { return }
    if allowSmartRouteSelection && configuredSettings.hasSmartRouteCandidates && readyMeta.route.isDirectConnection {
      RouteSelectionCache.shared.recordDirectSuccess(
        for: configuredSettings,
        route: readyMeta.route,
        network: readyMeta.network
      )
    }
    emitState(.connected)
    emit { $0.clientIsReady(self) }
  }

  @discardableResult
  private func send(_ data: Data, completion: ((Error?) -> Void)? = nil) -> Bool {
    guard let task = socketLock.withLock({ socket }), task.state == .running else {
      if let completion {
        DispatchQueue.main.async { completion(URLError(.networkConnectionLost)) }
      }
      return false
    }
    task.send(.data(data)) { [weak self, weak task] error in
      if let completion {
        DispatchQueue.main.async { completion(error) }
      }
      guard let self, let task, self.isCurrentSocket(task), let error else { return }
      self.fail(error, from: task)
    }
    return true
  }

  private func startPingTimer(for task: RelayWebSocket) {
    let isDirect = socketLock.withLock { settings.isDirectConnection }
    let queue = isDirect ? DispatchQueue.main : transportQueue
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 15, repeating: 15)
    timer.setEventHandler { [weak self, weak task] in
      guard let self, let task else { return }
      let seq: UInt64? = self.socketLock.withLock {
        guard self.socket === task, !self.closedByClient, !self.failureReported else { return nil }
        self.pingSequence &+= 1
        if self.pingSequence == 0 { self.pingSequence = 1 }
        self.awaitingPongSequence = self.pingSequence
        return self.pingSequence
      }
      guard let seq else { return }
      // URLSessionWebSocketTask.sendPing can hang indefinitely across local HTTP proxies
      // when an upstream relay connection silently drops; enforce a bounded pong deadline.
      queue.asyncAfter(deadline: .now() + 6) { [weak self, weak task] in
        guard let self, let task else { return }
        let timedOut = self.socketLock.withLock {
          self.socket === task && !self.closedByClient && !self.failureReported && self.awaitingPongSequence == seq
        }
        if timedOut {
          self.diagnose("ping_timeout")
          self.fail("WebSocket heartbeat timed out", from: task)
        }
      }
      task.sendPing { [weak self, weak task] error in
        guard let self, let task else { return }
        let active = self.socketLock.withLock { () -> Bool in
          guard self.socket === task, !self.closedByClient, !self.failureReported else { return false }
          if self.awaitingPongSequence == seq { self.awaitingPongSequence = 0 }
          return true
        }
        guard active, let error else { return }
        self.fail(error, from: task)
      }
    }
    // Resume before publishing into `socketLock` so a concurrent `cancel()` can never
    // release a suspended DispatchSourceTimer (libdispatch API MISUSE).
    timer.resume()
    let (installed, previousTimer) = socketLock.withLock { () -> (Bool, DispatchSourceTimer?) in
      guard socket === task, !closedByClient, !failureReported else { return (false, nil) }
      let previous = pingTimer
      pingTimer = timer
      return (true, previous)
    }
    previousTimer?.cancel()
    if !installed {
      timer.cancel()
    }
  }

  private func fail(_ error: Error, from task: RelayWebSocket? = nil) {
    if attemptFallbackToRelayIfAvailable(reason: error.localizedDescription, from: task) {
      return
    }
    let nsError = error as NSError
    let transition = socketLock.withLock { () -> (tornDown: TornDownTransport, httpStatus: Int?, droppedDirect: (relay: ConnectionRoute, network: NetworkPathSnapshot)?)? in
      guard !closedByClient, !failureReported else { return nil }
      if let task, socket !== task { return nil }
      failureReported = true
      _transportError = nsError
      let httpStatus = ((socket as? URLSessionWebSocketTask)?.response as? HTTPURLResponse)?.statusCode
      let droppedDirect: (ConnectionRoute, NetworkPathSnapshot)? =
        (allowSmartRouteSelection && settings.isDirectConnection && configuredSettings.hasSmartRouteCandidates)
        ? configuredSettings.relayRoutes.first.map { ($0, activeNetworkSnapshot) }
        : nil
      let tornDown = extractTransportLocked()
      return (tornDown, httpStatus, droppedDirect)
    }
    guard let transition else { return }
    if let dropped = transition.droppedDirect {
      RouteSelectionCache.shared.recordDirectFailure(
        for: configuredSettings,
        fallbackRelay: dropped.relay,
        network: dropped.network
      )
    }
    var fields = ["domain": nsError.domain, "code": String(nsError.code)]
    if let httpStatus = transition.httpStatus { fields["httpStatus"] = String(httpStatus) }
    else if let status = DirectSocketError.httpStatus(of: error) { fields["httpStatus"] = String(status) }
    if let stage = DirectSocketError.stage(of: error) { fields["stage"] = stage }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
      fields["underlyingDomain"] = underlying.domain; fields["underlyingCode"] = String(underlying.code)
    }
    diagnose("transport_failed", fields)
    let message = error.localizedDescription
    diagnose("failed", ["cause": Self.failureCategory(message)])
    cancelTransport(transition.tornDown, closeCode: .protocolError, reason: Data(message.utf8.prefix(100)))
    emitState(.failed(message))
  }

  private func fail(_ message: String, from task: RelayWebSocket? = nil) {
    if attemptFallbackToRelayIfAvailable(reason: message, from: task) {
      return
    }
    let transition = socketLock.withLock { () -> (tornDown: TornDownTransport, droppedDirect: (relay: ConnectionRoute, network: NetworkPathSnapshot)?)? in
      guard !closedByClient, !failureReported else { return nil }
      if let task, socket !== task { return nil }
      failureReported = true
      let droppedDirect: (ConnectionRoute, NetworkPathSnapshot)? =
        (allowSmartRouteSelection && settings.isDirectConnection && configuredSettings.hasSmartRouteCandidates)
        ? configuredSettings.relayRoutes.first.map { ($0, activeNetworkSnapshot) }
        : nil
      return (extractTransportLocked(), droppedDirect)
    }
    guard let transition else { return }
    if let dropped = transition.droppedDirect {
      RouteSelectionCache.shared.recordDirectFailure(
        for: configuredSettings,
        fallbackRelay: dropped.relay,
        network: dropped.network
      )
    }
    diagnose("failed", ["cause": Self.failureCategory(message)])
    cancelTransport(transition.tornDown, closeCode: .protocolError, reason: Data(message.utf8.prefix(100)))
    emitState(.failed(message))
  }

  private func emitState(_ state: ConnectionState) {
    emit { $0.client(self, changedState: state) }
  }

  private func emit(_ action: @escaping (TermbridgeClientListener) -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self, let listener = self.listener else { return }
      action(listener)
    }
  }

  private func diagnose(_ event: String, _ extra: [String: String] = [:]) {
    guard let diagnosticHandler else { return }
    // Repeated offline retries suppress routine handshake chatter; log once a connection recovers.
    if quietDiagnostics && !["session_list_result", "host_list_result"].contains(event) { return }
    let currentSettings = socketLock.withLock { settings }
    let url = URLComponents(string: currentSettings.relayURL)
    var fields = ["attempt": diagnosticID,
      "endpoint": "\(url?.scheme ?? "invalid")://\(url?.host ?? "invalid"):\(url?.port ?? (url?.scheme == "wss" ? 443 : 80))",
      "mode": currentSettings.isDirectConnection ? "direct" : "relay",
      "transport": !currentSettings.isDirectConnection ? "urlsession" : url?.scheme?.lowercased() == "ws" ? "socket" : "network",
      "passwordConfigured": String(!currentSettings.secret.isEmpty), "hostConfigured": String(!currentSettings.hostID.isEmpty),
      "tlsPinConfigured": String(!currentSettings.tlsFingerprint.isEmpty)]
    fields.merge(extra) { _, new in new }
    diagnosticHandler("connection.\(event)", fields)
  }
  private static func failureCategory(_ message: String) -> String {
    let text = message.lowercased()
    if text.contains("password") || text.contains("authentication") { return "authentication" }
    if text.contains("fingerprint") { return "tls_pin" }
    if text.contains("host") { return "host" }
    if text.contains("protocol") || text.contains("frame") { return "protocol" }
    return "transport"
  }
}

extension TermbridgeClient {
  private func handleDidFinishCollecting(_ session: URLSession, task: URLSessionTask, metrics: URLSessionTaskMetrics) {
    let matches = socketLock.withLock { session === urlSession && (task as? URLSessionWebSocketTask) === socket }
    guard matches, let transaction = metrics.transactionMetrics.last else { return }
    var fields = ["proxy": String(transaction.isProxyConnection),
      "durationMs": String(Int(metrics.taskInterval.duration * 1000))]
    if let name = transaction.networkProtocolName { fields["protocol"] = name }
    if let response = transaction.response as? HTTPURLResponse { fields["httpStatus"] = String(response.statusCode) }
    diagnose("transport_metrics", fields)
  }

  private func handleWebSocketDidOpen(_ session: URLSession, task: URLSessionWebSocketTask, protocol: String?) {
    let matches = socketLock.withLock { session === urlSession && socket === task }
    guard matches else { return }
    diagnose("websocket_open")
    emitState(.authenticating)
  }

  private func handleWebSocketDidClose(
    _ session: URLSession,
    task: URLSessionWebSocketTask,
    code closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    didClose(task, code: closeCode, reason: reason)
  }

  private func didClose(_ task: RelayWebSocket, code closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    if attemptFallbackToRelayIfAvailable(reason: "Direct socket closed (\(closeCode.rawValue))", from: task) {
      return
    }
    let transition = socketLock.withLock { () -> (tornDown: TornDownTransport, shouldEmitDisconnected: Bool)? in
      guard socket === task else { return nil }
      let shouldEmit = !closedByClient && !failureReported
      let tornDown = extractTransportLocked()
      return (tornDown, shouldEmit)
    }
    guard let transition else { return }
    diagnose("websocket_closed", ["closeCode": String(closeCode.rawValue),
      "cause": Self.failureCategory(reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")])
    cancelTransport(transition.tornDown, closeCode: nil, reason: nil)
    if transition.shouldEmitDisconnected { emitState(.disconnected) }
  }

  private func handleTaskDidComplete(_ session: URLSession, task: URLSessionTask, error: Error?) {
    let wsTask = task as? URLSessionWebSocketTask
    if let error {
      let shouldFail = socketLock.withLock {
        session === urlSession && wsTask != nil && socket === wsTask && !closedByClient && !failureReported
      }
      if shouldFail, let wsTask {
        fail(error, from: wsTask)
      } else {
        session.invalidateAndCancel()
      }
      return
    }
    let tornDown = socketLock.withLock { () -> TornDownTransport? in
      guard session === urlSession, wsTask != nil, socket === wsTask else { return nil }
      return extractTransportLocked()
    }
    if let tornDown {
      cancelTransport(tornDown, closeCode: nil, reason: nil)
    } else {
      session.invalidateAndCancel()
    }
  }

  private func handleAuthChallenge(
    _ session: URLSession,
    challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let currentSettings = socketLock.withLock { settings }
    let fingerprint = currentSettings.normalizedFingerprint
    guard !fingerprint.isEmpty,
      currentSettings.relayURL.lowercased().hasPrefix("wss://"),
      challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
      let certificate = chain.first
    else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    let certificateData = SecCertificateCopyData(certificate) as Data
    let actual = Data(SHA256.hash(data: certificateData))
    guard let expected = Data(hex: fingerprint), constantTimeEqual(actual, expected) else {
      let activeTask = socketLock.withLock { session === urlSession ? socket : nil }
      fail("TLS fingerprint mismatch", from: activeTask)
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  private func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }

  private var clientName: String {
    #if canImport(UIKit)
      return "iOS \(UIDevice.current.name)"
    #else
      return "Darwin \(MachineIdentity.computerName)"
    #endif
  }
}

extension Data {
  fileprivate init?(hex: String) {
    guard hex.count.isMultiple(of: 2) else { return nil }
    var result = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      result.append(byte)
      index = next
    }
    self = result
  }
}
