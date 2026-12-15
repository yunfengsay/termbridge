import Network
import SwiftUI
import WebKit

struct RemoteBrowserScreen: View {
  @StateObject private var model: RemoteBrowserViewModel
  @FocusState private var addressFocused: Bool
  @Environment(\.dismiss) private var dismiss

  init(settings: ConnectionSettings, initialURL: URL? = nil) {
    _model = StateObject(
      wrappedValue: RemoteBrowserViewModel(settings: settings, initialURL: initialURL))
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        addressBar
        if model.isLoading {
          ProgressView(value: max(0.05, model.estimatedProgress))
            .progressViewStyle(.linear)
            .tint(.blue)
        }
        if let error = model.errorMessage {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.red)
              .font(.caption)
            Text(error)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 6)
          .background(Color.red.opacity(0.08))
        }
        if model.proxyReady, let endpoint = model.proxyEndpoint {
          ProxiedBrowserWebView(
            model: model,
            endpoint: endpoint,
            username: model.proxyUsername,
            password: model.proxyPassword
          )
        } else {
          ProgressView("正在初始化 Host 代理隧道…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        bottomToolbar
      }
      .background(Color(.systemBackground))
      .navigationTitle(model.pageTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("完成") { dismiss() }
        }
        ToolbarItem(placement: .topBarTrailing) {
          HStack(spacing: 6) {
            Circle()
              .fill(model.isConnected ? Color.blue : Color.secondary)
              .frame(width: 7, height: 7)
            Text(model.isConnected ? model.settings.displayName : "连接中")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
      .onAppear { model.start() }
      .onDisappear { model.stop() }
    }
  }

  private var addressBar: some View {
    HStack(spacing: 8) {
      TextField("http://127.0.0.1:3000", text: $model.addressText)
        .focused($addressFocused)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .submitLabel(.go)
        .onSubmit {
          addressFocused = false
          model.navigateToAddressBar()
        }
        .font(.system(.subheadline, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
          Color(.secondarySystemBackground),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )

      Button {
        addressFocused = false
        model.navigateToAddressBar()
      } label: {
        Image(systemName: "arrow.right.circle.fill")
          .font(.system(size: 24))
      }
      .disabled(!model.isConnected)
      .accessibilityLabel("前往")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(.bar)
  }

  private var bottomToolbar: some View {
    HStack(spacing: 28) {
      Button("后退", systemImage: "chevron.left", action: model.goBack)
        .disabled(!model.canGoBack)
      Button("前进", systemImage: "chevron.right", action: model.goForward)
        .disabled(!model.canGoForward)
      Spacer()
      Button(
        model.isLoading ? "停止" : "刷新",
        systemImage: model.isLoading ? "xmark" : "arrow.clockwise",
        action: model.reloadOrStop
      )
      if let url = model.currentDisplayURL {
        ShareLink(item: url) {
          Image(systemName: "square.and.arrow.up")
        }
      }
    }
    .labelStyle(.iconOnly)
    .font(.system(size: 18, weight: .medium))
    .padding(.horizontal, 22)
    .padding(.vertical, 10)
    .background(.bar)
  }
}

private struct ProxiedBrowserWebView: UIViewRepresentable {
  @ObservedObject var model: RemoteBrowserViewModel
  let endpoint: NWEndpoint
  let username: String
  let password: String

  func makeCoordinator() -> Coordinator { Coordinator(model: model) }

  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    let dataStore = WKWebsiteDataStore.nonPersistent()
    var proxyConfig = ProxyConfiguration(socksv5Proxy: endpoint)
    if !password.isEmpty {
      proxyConfig.applyCredential(username: username, password: password)
    }
    proxyConfig.allowFailover = false
    proxyConfig.excludedDomains = []
    dataStore.proxyConfigurations = [proxyConfig]
    config.websiteDataStore = dataStore
    config.allowsInlineMediaPlayback = true

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = context.coordinator
    webView.uiDelegate = context.coordinator
    webView.allowsBackForwardNavigationGestures = true
    context.coordinator.observe(webView)
    model.webView = webView
    if let url = RemoteBrowserPolicy.normalizeEntryURL(model.addressText), model.isConnected {
      model.load(url)
    }
    return webView
  }

  func updateUIView(_ uiView: WKWebView, context: Context) {}

  static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
    coordinator.invalidate()
    uiView.navigationDelegate = nil
    uiView.uiDelegate = nil
    uiView.stopLoading()
  }

  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let model: RemoteBrowserViewModel
    private var observations: [NSKeyValueObservation] = []

    init(model: RemoteBrowserViewModel) {
      self.model = model
    }

    func observe(_ webView: WKWebView) {
      let push: () -> Void = { [weak self, weak webView] in
        guard let self, let webView else { return }
        Task { @MainActor in
          self.model.updateWebState(
            url: webView.url,
            title: webView.title,
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            isLoading: webView.isLoading,
            progress: webView.estimatedProgress
          )
        }
      }
      observations = [
        webView.observe(\.url) { _, _ in push() },
        webView.observe(\.title) { _, _ in push() },
        webView.observe(\.canGoBack) { _, _ in push() },
        webView.observe(\.canGoForward) { _, _ in push() },
        webView.observe(\.isLoading) { _, _ in push() },
        webView.observe(\.estimatedProgress) { _, _ in push() },
      ]
    }

    func invalidate() {
      observations.forEach { $0.invalidate() }
      observations = []
    }

    func webView(
      _ webView: WKWebView,
      decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
      guard let url = navigationAction.request.url else { return .cancel }
      guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
        return url.absoluteString == "about:blank" ? .allow : .cancel
      }
      let proxyable = RemoteBrowserPolicy.toWebViewProxyableURL(url)
      if proxyable != url {
        webView.load(URLRequest(url: proxyable))
        return .cancel
      }
      return .allow
    }

    func webView(
      _ webView: WKWebView,
      createWebViewWith configuration: WKWebViewConfiguration,
      for navigationAction: WKNavigationAction,
      windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
        let proxyable = RemoteBrowserPolicy.toWebViewProxyableURL(url)
        webView.load(URLRequest(url: proxyable))
      }
      return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      Task { @MainActor in model.clearNavigationError() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
      Task { @MainActor in model.clearNavigationError() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      Task { @MainActor in model.clearNavigationError() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      Task { @MainActor in model.reportNavigationError(error) }
    }

    func webView(
      _ webView: WKWebView,
      didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) {
      Task { @MainActor in model.reportNavigationError(error) }
    }
  }
}
