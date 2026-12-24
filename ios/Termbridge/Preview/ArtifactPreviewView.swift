import AVKit
import PDFKit
import SwiftUI
import UIKit
import WebKit

struct ArtifactPreviewView: View {
  @StateObject private var reader: SessionFileReader
  let target: ArtifactTarget
  @State private var showRawSource = false
  @State private var showShareSheet = false
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  init(settings: ConnectionSettings, sessionID: String, target: ArtifactTarget) {
    self.target = target
    _reader = StateObject(
      wrappedValue: SessionFileReader(settings: settings, sessionID: sessionID, target: target))
  }

  var body: some View {
    NavigationStack {
      Group {
        switch reader.state {
        case .idle:
          ProgressView("正在读取文件…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .loading(let progress):
          VStack(spacing: 12) {
            if progress > 0 && progress < 1 {
              ProgressView(value: progress)
                .frame(maxWidth: 220)
              Text("\(reader.isUsingDirectRoute ? "内网直连" : "中继") · \(Int((progress * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            } else {
              ProgressView(reader.isUsingDirectRoute ? "内网直连读取中…" : "正在读取文件…")
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
          ContentUnavailableView(
            "无法预览文件",
            systemImage: "doc.badge.exclamationmark",
            description: Text(message)
          )
          .overlay(alignment: .bottom) {
            Button("重试", action: reader.reload)
              .buttonStyle(.bordered)
              .padding(.bottom, 40)
          }

        case .loaded(let file):
          loadedContent(file)
        }
      }
      .background(theme.appBackground)
      .navigationTitle(target.fileName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(theme.appChrome, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { dismiss() }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
          if supportsSourceToggle {
            Button(showRawSource ? "渲染视图" : "源码") {
              showRawSource.toggle()
            }
            .font(.subheadline)
          }
          if case .loaded(let file) = reader.state, file.isPreview {
            Button("原图") {
              reader.loadOriginal()
            }
            .font(.subheadline)
          }
          if case .loaded(let file) = reader.state, file.tempFileURL != nil {
            Button("分享", systemImage: "square.and.arrow.up") {
              showShareSheet = true
            }
          }
        }
      }
      .sheet(isPresented: $showShareSheet) {
        if case .loaded(let file) = reader.state, let url = file.tempFileURL {
          ActivityShareSheet(items: [url])
        }
      }
      .onAppear { reader.start() }
      .onDisappear { reader.stop() }
    }
  }

  private var supportsSourceToggle: Bool {
    guard case .loaded = reader.state else { return false }
    return [.markdown, .html, .svg].contains(target.kind)
  }

  @ViewBuilder
  private func loadedContent(_ file: SessionFileReader.LoadedFile) -> some View {
    VStack(spacing: 0) {
      fileHeaderBar(file)
      Divider()
      switch target.kind {
      case .markdown where !showRawSource:
        if let decoded = ArtifactTarget.decodeTextPreview(data: file.data) {
          ScrollView {
            VStack(alignment: .leading, spacing: 12) {
              if decoded.truncated { truncationBanner(totalBytes: file.size) }
              MarkdownMessageContent(text: decoded.text)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        } else {
          binaryFallbackView(file)
        }

      case .html where !showRawSource:
        if let html = String(data: file.data, encoding: .utf8) {
          SandboxedMarkupWebView(html: html)
        } else {
          binaryFallbackView(file)
        }

      case .svg where !showRawSource:
        if let svg = String(data: file.data, encoding: .utf8) {
          let wrapped = """
            <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>html,body{margin:0;padding:16px;min-height:100vh;display:flex;align-items:center;justify-content:center;
            background:repeating-conic-gradient(#80808018 0% 25%, transparent 0% 50%) 50% / 16px 16px;}
            svg{max-width:100%;height:auto;}</style></head><body>\(svg)</body></html>
            """
          SandboxedMarkupWebView(html: wrapped)
        } else {
          binaryFallbackView(file)
        }

      case .pdf:
        PDFDocumentPreview(data: file.data)

      case .image:
        if let image = file.predecodedImage ?? UIImage(data: file.data) {
          ZoomableImageView(image: image)
        } else {
          binaryFallbackView(file)
        }

      case .video, .audio:
        if let url = file.tempFileURL {
          MediaFilePlayerView(url: url)
        } else {
          binaryFallbackView(file)
        }

      case .binary:
        binaryFallbackView(file)

      default:
        if let decoded = ArtifactTarget.decodeTextPreview(data: file.data) {
          CodeSourcePreview(
            fileName: file.name,
            text: decoded.text,
            truncated: decoded.truncated,
            totalBytes: file.size,
            highlightStartLine: target.line,
            highlightEndLine: target.endLine ?? target.line
          )
        } else {
          binaryFallbackView(file)
        }
      }
    }
  }

  private func fileHeaderBar(_ file: SessionFileReader.LoadedFile) -> some View {
    HStack(spacing: 8) {
      Text(file.resolvedPath)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
      if let badge = target.lineBadge {
        Text(badge)
          .font(.caption2.monospaced().weight(.semibold))
          .foregroundStyle(Color.accentColor)
      }
      Spacer(minLength: 4)
      Text(
        file.isPreview
          ? "预览 · 原图 \(ByteCountFormatter.string(fromByteCount: Int64(file.originalSize), countStyle: .file))"
          : ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
      )
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(Color(.secondarySystemBackground))
  }

  private func truncationBanner(totalBytes: Int) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "info.circle")
        .foregroundStyle(.secondary)
      Text(
        "文件较大（\(ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file))），仅展示前 256 KB；可点击右上角分享查看完整文件。"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      Color(.secondarySystemGroupedBackground),
      in: RoundedRectangle(cornerRadius: 10, style: .continuous)
    )
  }

  private func binaryFallbackView(_ file: SessionFileReader.LoadedFile) -> some View {
    VStack(spacing: 14) {
      Spacer()
      Image(systemName: "doc.zipper")
        .font(.system(size: 44))
        .foregroundStyle(.secondary)
      Text(file.name)
        .font(.headline)
      Text(
        "\(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)) · SHA-256 \(file.sha256.prefix(12))"
      )
      .font(.caption.monospaced())
      .foregroundStyle(.secondary)
      if file.tempFileURL != nil {
        Button("通过系统分享或外部应用打开", systemImage: "square.and.arrow.up") {
          showShareSheet = true
        }
        .buttonStyle(.borderedProminent)
      }
      Spacer()
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct CodeSourcePreview: View {
  let fileName: String
  let text: String
  let truncated: Bool
  let totalBytes: Int
  let highlightStartLine: Int?
  let highlightEndLine: Int?

  private var lines: [String] {
    text.replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
  }

  private var language: ReviewLanguage? {
    ReviewLanguage.forPath(fileName)
  }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView([.vertical, .horizontal]) {
        LazyVStack(alignment: .leading, spacing: 0) {
          if truncated {
            Text(
              "文件较大（\(ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file))），仅预览前 256 KB，点击右上角可分享完整文件。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(12)
          }
          ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
            let lineNumber = idx + 1
            let highlighted = isHighlighted(lineNumber)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              Text("\(lineNumber)")
                .font(.system(.caption2, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(minWidth: 36, alignment: .trailing)
              Text(highlightedAttributed(line))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? Color.accentColor.opacity(0.14) : Color.clear)
            .id(lineNumber)
          }
        }
        .padding(.vertical, 8)
      }
      .onAppear {
        if let targetLine = highlightStartLine, targetLine > 0 {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            proxy.scrollTo(targetLine, anchor: .center)
          }
        }
      }
    }
  }

  private func isHighlighted(_ lineNumber: Int) -> Bool {
    guard let start = highlightStartLine else { return false }
    let end = max(start, highlightEndLine ?? start)
    return (start...end).contains(lineNumber)
  }

  private func highlightedAttributed(_ line: String) -> AttributedString {
    guard let language else { return AttributedString(line) }
    var result = AttributedString()
    for token in ReviewSyntaxHighlighter.tokenize(line, language: language) {
      var part = AttributedString(token.text)
      part.foregroundColor = color(for: token.kind)
      result.append(part)
    }
    return result
  }

  private func color(for kind: ReviewTokenKind) -> Color {
    switch kind {
    case .plain: return .primary
    case .keyword: return .purple
    case .type: return .teal
    case .string: return .orange
    case .number: return .blue
    case .comment: return .secondary
    }
  }
}

/// Strictly sandboxed WKWebView for untrusted HTML/SVG preview: JS disabled, all network/navigation blocked.
private struct SandboxedMarkupWebView: UIViewRepresentable {
  let html: String

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = false
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = context.coordinator
    webView.isOpaque = false
    webView.backgroundColor = .systemBackground
    webView.loadHTMLString(html, baseURL: nil)
    return webView
  }

  func updateUIView(_ uiView: WKWebView, context: Context) {}

  final class Coordinator: NSObject, WKNavigationDelegate {
    func webView(
      _ webView: WKWebView,
      decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
      guard let url = navigationAction.request.url else { return .cancel }
      return url.absoluteString == "about:blank" ? .allow : .cancel
    }
  }
}

private struct PDFDocumentPreview: UIViewRepresentable {
  let data: Data

  func makeUIView(context: Context) -> PDFView {
    let view = PDFView()
    view.autoScales = true
    view.displayMode = .singlePageContinuous
    view.displayDirection = .vertical
    view.backgroundColor = .systemBackground
    view.document = PDFDocument(data: data)
    return view
  }

  func updateUIView(_ uiView: PDFView, context: Context) {}
}

private struct ZoomableImageView: UIViewRepresentable {
  let image: UIImage

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UIScrollView {
    let scroll = UIScrollView()
    scroll.minimumZoomScale = 1.0
    scroll.maximumZoomScale = 5.0
    scroll.delegate = context.coordinator
    scroll.backgroundColor = .systemBackground

    let imageView = UIImageView(image: image)
    imageView.contentMode = .scaleAspectFit
    imageView.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(imageView)
    NSLayoutConstraint.activate([
      imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
      imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
    ])
    context.coordinator.imageView = imageView
    return scroll
  }

  func updateUIView(_ uiView: UIScrollView, context: Context) {}

  final class Coordinator: NSObject, UIScrollViewDelegate {
    weak var imageView: UIImageView?
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
  }
}

private struct MediaFilePlayerView: View {
  let url: URL
  @State private var player: AVPlayer?

  var body: some View {
    Group {
      if let player {
        VideoPlayer(player: player)
      } else {
        ProgressView()
      }
    }
    .onAppear {
      let item = AVPlayer(url: url)
      player = item
      item.play()
    }
    .onDisappear {
      player?.pause()
      player = nil
    }
  }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
  let items: [Any]

  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }

  func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
