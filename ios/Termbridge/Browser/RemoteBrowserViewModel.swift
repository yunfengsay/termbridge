import Combine
import Foundation
import Network
import WebKit

@MainActor
final class RemoteBrowserViewModel: ObservableObject, IOSProxyTunnelTransport {
  @Published var addressText: String
  @Published private(set) var currentDisplayURL: URL?
  @Published private(set) var pageTitle = "远程浏览器"
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var proxyReady = false
  @Published private(set) var canGoBack = false
  @Published private(set) var canGoForward = false
  @Published private(set) var isLoading = false
  @Published private(set) var estimatedProgress: Double = 0
  @Published private(set) var errorMessage: String?

  let settings: ConnectionSettings
  private var initialURL: URL?
  private var client: TermbridgeClient?
  private var proxyServer: IOSLocalProxyServer?
  private var reconnectWork: DispatchWorkItem?
  private var consecutiveFailures = 0
  private var started = false
  private var loadedInitialURL = false
  weak var webView: WKWebView?

  var proxyEndpoint: NWEndpoint? {
    guard let proxyServer, let port = NWEndpoint.Port(rawValue: proxyServer.port) else { return nil }
    return NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
  }

  var proxyUsername: String { proxyServer?.authUsername ?? "" }
  var proxyPassword: String { proxyServer?.authPassword ?? "" }
  var isConnected: Bool { connectionState == .connected }

  var statusText: String {
    switch connectionState {
    case .connected: return "\(settings.displayName) · 隧道已就绪"
    case .connecting: return "正在连接 \(settings.displayName)…"
    case .authenticating: return "正在认证…"
    case .disconnected: return "未连接"
    case .failed(let message): return message
    }
  }

  init(settings: ConnectionSettings, initialURL: URL? = nil) {
    self.settings = settings
    self.initialURL = initialURL
    self.addressText = initialURL.map { RemoteBrowserPolicy.toDisplayURL($0).absoluteString } ?? "http://127.0.0.1:3000"
  }

  func start() {
    guard !started else { return }
    started = true
    do {
      proxyServer = try IOSLocalProxyServer(transport: self, requireSocksAuth: true)
      proxyReady = true
    } catch {
      errorMessage = error.localizedDescription
      return
    }
    connectNow()
  }

  func stop() {
    started = false
    reconnectWork?.cancel()
    reconnectWork = nil
    client?.disconnect()
    client = nil
    proxyServer?.close()
    proxyServer = nil
    proxyReady = false
  }

  func navigateToAddressBar() {
    guard let url = RemoteBrowserPolicy.normalizeEntryURL(addressText) else {
      errorMessage = "请输入有效的 http:// 或 https:// 地址。"
      return
    }
    errorMessage = nil
    load(url)
  }

  func load(_ url: URL) {
    let display = RemoteBrowserPolicy.toDisplayURL(url)
    currentDisplayURL = display
    addressText = display.absoluteString
    let proxyable = RemoteBrowserPolicy.toWebViewProxyableURL(url)
    webView?.load(URLRequest(url: proxyable))
  }

  func goBack() { webView?.goBack() }
  func goForward() { webView?.goForward() }
  func reloadOrStop() {
    if isLoading { webView?.stopLoading() } else { webView?.reload() }
  }

  func updateWebState(
    url: URL?,
    title: String?,
    canGoBack: Bool,
    canGoForward: Bool,
    isLoading: Bool,
    progress: Double
  ) {
    if let url {
      let display = RemoteBrowserPolicy.toDisplayURL(url)
      currentDisplayURL = display
      addressText = display.absoluteString
    }
    if let title, !title.isEmpty {
      pageTitle = title
    }
    self.canGoBack = canGoBack
    self.canGoForward = canGoForward
    self.isLoading = isLoading
    self.estimatedProgress = progress
  }

  func clearNavigationError() {
    errorMessage = nil
  }

  func reportNavigationError(_ error: Error) {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
    errorMessage = error.localizedDescription
  }

  private func connectNow() {
    reconnectWork?.cancel()
    reconnectWork = nil
    client?.disconnect()
    client = nil

    if let validation = settings.validationError {
      connectionState = .failed(validation)
      return
    }
    let next = TermbridgeClient(
      settings: settings,
      listener: self,
      quietDiagnostics: consecutiveFailures > 0
    )
    client = next
    next.connect()
  }

  private func scheduleReconnect(_ message: String) {
    connectionState = .failed(message)
    proxyServer?.resetAllTunnels(reason: message)
    guard started else { return }
    let delay = BrainTimelineState.reconnectDelaySeconds(attempt: consecutiveFailures)
    consecutiveFailures += 1
    let work = DispatchWorkItem { [weak self] in self?.connectNow() }
    reconnectWork?.cancel()
    reconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  // MARK: - IOSProxyTunnelTransport

  nonisolated func sendTunnelOpen(id: String, host: String, port: Int) -> Bool {
    sendOnMain([
      "t": .string(ProxyTunnelProtocol.type),
      "id": .string(id),
      "kind": .string(ProxyTunnelProtocol.kindOpen),
      "host": .string(host),
      "port": .int(Int64(port)),
    ])
  }

  nonisolated func sendTunnelData(id: String, base64Data: String) -> Bool {
    sendOnMain([
      "t": .string(ProxyTunnelProtocol.type),
      "id": .string(id),
      "kind": .string(ProxyTunnelProtocol.kindData),
      "data": .string(base64Data),
    ])
  }

  nonisolated func sendTunnelAck(id: String, bytes: Int) -> Bool {
    sendOnMain([
      "t": .string(ProxyTunnelProtocol.type),
      "id": .string(id),
      "kind": .string(ProxyTunnelProtocol.kindAck),
      "bytes": .int(Int64(bytes)),
    ])
  }

  nonisolated func sendTunnelClose(id: String, reason: String?) -> Bool {
    var fields: [String: MessagePackValue] = [
      "t": .string(ProxyTunnelProtocol.type),
      "id": .string(id),
      "kind": .string(ProxyTunnelProtocol.kindClose),
    ]
    if let reason, !reason.isEmpty {
      fields["reason"] = .string(String(reason.prefix(512)))
    }
    return sendOnMain(fields)
  }

  nonisolated private func sendOnMain(_ fields: [String: MessagePackValue]) -> Bool {
    if Thread.isMainThread {
      return MainActor.assumeIsolated { self.client?.sendControl(fields) == true }
    }
    return DispatchQueue.main.sync {
      MainActor.assumeIsolated { self.client?.sendControl(fields) == true }
    }
  }
}

extension RemoteBrowserViewModel: TermbridgeClientListener {
  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      connectionState = state
      switch state {
      case .disconnected: scheduleReconnect("隧道已断开")
      case .failed(let message): scheduleReconnect(message)
      default: break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      consecutiveFailures = 0
      errorMessage = nil
      if !loadedInitialURL, let target = initialURL {
        loadedInitialURL = true
        load(target)
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      guard message.type == ProxyTunnelProtocol.type,
        let id = message.string("id"),
        let kind = message.string("kind")
      else { return }
      switch kind {
      case ProxyTunnelProtocol.kindOpened:
        proxyServer?.onTunnelOpened(id: id)
      case ProxyTunnelProtocol.kindData:
        if let data = message.string("data") {
          proxyServer?.onTunnelData(id: id, base64Data: data)
        }
      case ProxyTunnelProtocol.kindClose:
        proxyServer?.onTunnelClosed(id: id, reason: message.string("reason"))
      default:
        break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
