import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Lightweight iOS Share Extension entry point.
/// Captures shared links, text, images, and files into the shared Keychain handoff box
/// and jumps directly to the main Termbridge app via `termbridge://share`.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
  private static let maxFileCount = 6
  private static let maxSingleFileBytes = 8 * 1024 * 1024
  private static let maxTotalBlobBytes = 12 * 1024 * 1024
  private static let maxImageDimension = 1920

  private let cardView = UIView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let titleLabel = UILabel()
  private let detailLabel = UILabel()
  private let openButton = UIButton(type: .system)
  private let closeButton = UIButton(type: .system)

  private var pendingHandoffURL: URL?
  private var hasStarted = false

  override func viewDidLoad() {
    super.viewDidLoad()
    buildUI()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !hasStarted else { return }
    hasStarted = true
    Task { @MainActor [weak self] in
      await self?.processSharedItems()
    }
  }

  private func buildUI() {
    view.backgroundColor = UIColor.black.withAlphaComponent(0.32)

    cardView.backgroundColor = .secondarySystemBackground
    cardView.layer.cornerRadius = 18
    cardView.layer.cornerCurve = .continuous
    cardView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(cardView)

    spinner.startAnimating()
    spinner.hidesWhenStopped = true

    titleLabel.text = "正在传给 Termbridge…"
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.textColor = .label
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 2

    detailLabel.font = .preferredFont(forTextStyle: .footnote)
    detailLabel.textColor = .secondaryLabel
    detailLabel.textAlignment = .center
    detailLabel.numberOfLines = 3
    detailLabel.isHidden = true

    var openConfig = UIButton.Configuration.filled()
    openConfig.title = "打开 Termbridge"
    openConfig.cornerStyle = .medium
    openButton.configuration = openConfig
    openButton.isHidden = true
    openButton.addTarget(self, action: #selector(handleOpenTap), for: .touchUpInside)

    var closeConfig = UIButton.Configuration.plain()
    closeConfig.title = "完成"
    closeButton.configuration = closeConfig
    closeButton.isHidden = true
    closeButton.addTarget(self, action: #selector(handleCloseTap), for: .touchUpInside)

    let stack = UIStackView(arrangedSubviews: [spinner, titleLabel, detailLabel, openButton, closeButton])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(stack)

    NSLayoutConstraint.activate([
      cardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      cardView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      cardView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.84),
      cardView.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),

      stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 22),
      stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -18),
      stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -20),
    ])
  }

  @MainActor
  private func processSharedItems() async {
    SharedInboxStore.purgeExpired()
    let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
    let payloadID = UUID()

    var links: [SharedLinkCard] = []
    var seenLinkKeys: Set<String> = []
    var rawTexts: [String] = []
    var files: [SharedFileItem] = []
    var fileBlobs: [String: Data] = [:]
    var totalBlobBytes = 0

    for item in items {
      let itemTitle = Self.cleanTitle(
        item.attributedTitle?.string ?? item.attributedContentText?.string
      )
      let providers = item.attachments ?? []
      for provider in providers {
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
          files.count < Self.maxFileCount
        {
          if let extracted = await Self.extractFileBlob(
            from: provider,
            typeIdentifier: UTType.image.identifier,
            isImage: true,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            totalBlobBytes += extracted.data.count
            continue
          }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
          files.count < Self.maxFileCount
        {
          if let extracted = await Self.extractFileBlob(
            from: provider,
            typeIdentifier: UTType.fileURL.identifier,
            isImage: false,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            totalBlobBytes += extracted.data.count
            continue
          }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
          if let url = await Self.extractWebURL(from: provider) {
            let key = url.absoluteString.lowercased()
            if !seenLinkKeys.contains(key) {
              seenLinkKeys.insert(key)
              links.append(SharedLinkCard(url: url.absoluteString, title: itemTitle))
            }
            continue
          }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
          if let text = await Self.extractPlainText(from: provider), !text.isEmpty {
            rawTexts.append(text)
            continue
          }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier),
          files.count < Self.maxFileCount
        {
          if let extracted = await Self.extractFileBlob(
            from: provider,
            typeIdentifier: UTType.item.identifier,
            isImage: false,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            totalBlobBytes += extracted.data.count
          }
        }
      }
    }

    let combinedRawText = rawTexts.joined(separator: "\n")
    let fallbackTitle = items.compactMap {
      Self.cleanTitle($0.attributedTitle?.string)
    }.first
    let merged = SharedIncomingPayload.mergeSharedText(
      combinedRawText,
      existingLinks: links,
      fallbackTitle: fallbackTitle
    )

    let payload = SharedIncomingPayload(
      id: payloadID,
      text: merged.text,
      links: merged.links,
      files: files
    )

    guard !payload.isEmpty else {
      showFallback(
        title: "没有可分享的内容",
        detail: "暂不支持当前数据类型。",
        allowOpen: false
      )
      return
    }

    var savedToInbox = false
    do {
      try SharedInboxStore.save(payload, fileBlobs: fileBlobs)
      savedToInbox = true
    } catch {
      savedToInbox = false
    }

    // Pass both inbox ID and inline link/text fallback (when no files) so handoff is rock-solid.
    let handoffURL = ShareDeepLink.buildURL(
      id: savedToInbox ? payload.id : nil,
      fallbackPayload: payload
    )
    pendingHandoffURL = handoffURL

    guard let handoffURL else {
      showFallback(
        title: "无法传递内容",
        detail: "暂存文件失败，请重试。",
        allowOpen: false
      )
      return
    }

    openHostApp(url: handoffURL) { [weak self] opened in
      guard let self else { return }
      if opened {
        self.extensionContext?.completeRequest(returningItems: nil)
      } else {
        let summary = payload.links.first?.displayTitle
          ?? payload.files.first?.fileName
          ?? "内容已暂存"
        self.showFallback(
          title: "已暂存到 Termbridge",
          detail: "\(summary)\n请切换到 Termbridge 选择目标会话。",
          allowOpen: true
        )
      }
    }
  }

  @MainActor
  private func showFallback(title: String, detail: String, allowOpen: Bool) {
    spinner.stopAnimating()
    titleLabel.text = title
    detailLabel.text = detail
    detailLabel.isHidden = false
    openButton.isHidden = !allowOpen
    closeButton.isHidden = false
  }

  @objc private func handleOpenTap() {
    guard let url = pendingHandoffURL else { return }
    openHostApp(url: url) { [weak self] opened in
      if opened {
        self?.extensionContext?.completeRequest(returningItems: nil)
      }
    }
  }

  @objc private func handleCloseTap() {
    extensionContext?.completeRequest(returningItems: nil)
  }

  /// Opens the containing app cleanly on iOS 17–27 without invoking unavailable `UIApplication.shared`.
  private func openHostApp(url: URL, completion: @escaping @MainActor (Bool) -> Void) {
    typealias OpenURLMethod = @convention(c) (
      AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?
    ) -> Void

    let selector = Selector(("openURL:options:completionHandler:"))
    var responder: UIResponder? = self
    while let current = responder {
      if current.responds(to: selector),
        let method = current.method(for: selector)
      {
        let function = unsafeBitCast(method, to: OpenURLMethod.self)
        function(current, selector, url as NSURL, [:] as NSDictionary) { success in
          Task { @MainActor in completion(success) }
        }
        return
      }
      responder = current.next
    }
    Task { @MainActor in completion(false) }
  }

  private static func cleanTitle(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
    return trimmed
  }

  private static func extractWebURL(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
        if let url = item as? URL, !url.isFileURL,
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
        {
          continuation.resume(returning: url)
          return
        }
        if let data = item as? Data,
          let string = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let url = URL(string: string),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
        {
          continuation.resume(returning: url)
          return
        }
        if let string = item as? String,
          let url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https"
        {
          continuation.resume(returning: url)
          return
        }
        continuation.resume(returning: nil)
      }
    }
  }

  private static func extractPlainText(from provider: NSItemProvider) async -> String? {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
        if let string = item as? String {
          continuation.resume(returning: string)
        } else if let attributed = item as? NSAttributedString {
          continuation.resume(returning: attributed.string)
        } else if let data = item as? Data, let string = String(data: data, encoding: .utf8) {
          continuation.resume(returning: string)
        } else {
          continuation.resume(returning: nil)
        }
      }
    }
  }

  private struct ExtractedBlob {
    let item: SharedFileItem
    let data: Data
  }

  private static func extractFileBlob(
    from provider: NSItemProvider,
    typeIdentifier: String,
    isImage: Bool,
    index: Int
  ) async -> ExtractedBlob? {
    if let blob = await readViaFileRepresentation(
      provider: provider,
      typeIdentifier: typeIdentifier,
      hintIsImage: isImage,
      index: index
    ) {
      return blob
    }
    guard isImage else { return nil }
    return await readViaImageItem(provider: provider, index: index)
  }

  private static func readViaFileRepresentation(
    provider: NSItemProvider,
    typeIdentifier: String,
    hintIsImage: Bool,
    index: Int
  ) async -> ExtractedBlob? {
    await withCheckedContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, _ in
        guard let sourceURL else {
          continuation.resume(returning: nil)
          return
        }
        let ext = sourceURL.pathExtension
        let utType = UTType(filenameExtension: ext) ?? UTType(typeIdentifier)
        let detectedImage = hintIsImage || (utType?.conforms(to: .image) == true)

        if detectedImage {
          if let jpeg = downsampleImageToJPEG(url: sourceURL) {
            let base = sourceURL.deletingPathExtension().lastPathComponent
            let safeBase = sanitizeFileName(base.isEmpty ? "shared-image-\(index + 1)" : base, fallbackExtension: "jpg")
            let name = safeBase.lowercased().hasSuffix(".jpg") ? safeBase : "\(safeBase).jpg"
            let item = SharedFileItem(
              fileName: name,
              relativePath: "files/\(index + 1)-\(name)",
              mimeType: "image/jpeg",
              isImage: true,
              byteCount: Int64(jpeg.count)
            )
            continuation.resume(returning: ExtractedBlob(item: item, data: jpeg))
            return
          }
        }

        let mime = utType?.preferredMIMEType ?? (detectedImage ? "image/jpeg" : "application/octet-stream")
        let fallbackExt = utType?.preferredFilenameExtension ?? (detectedImage ? "jpg" : "bin")
        let rawName = sourceURL.lastPathComponent.isEmpty
          ? "shared-\(index + 1).\(fallbackExt)"
          : sourceURL.lastPathComponent
        let safeName = sanitizeFileName(rawName, fallbackExtension: fallbackExt)

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
          let size = (attrs[.size] as? NSNumber)?.intValue,
          size > 0, size <= Self.maxSingleFileBytes,
          let data = try? Data(contentsOf: sourceURL)
        else {
          continuation.resume(returning: nil)
          return
        }
        let item = SharedFileItem(
          fileName: safeName,
          relativePath: "files/\(index + 1)-\(safeName)",
          mimeType: mime,
          isImage: detectedImage,
          byteCount: Int64(data.count)
        )
        continuation.resume(returning: ExtractedBlob(item: item, data: data))
      }
    }
  }

  private static func readViaImageItem(
    provider: NSItemProvider,
    index: Int
  ) async -> ExtractedBlob? {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
        var imageData: Data?
        var fileName = "shared-image-\(index + 1).jpg"

        if let url = item as? URL, url.isFileURL {
          imageData = downsampleImageToJPEG(url: url) ?? (try? Data(contentsOf: url))
          let base = url.deletingPathExtension().lastPathComponent
          if !base.isEmpty {
            fileName = sanitizeFileName("\(base).jpg", fallbackExtension: "jpg")
          }
        } else if let uiImage = item as? UIImage {
          imageData = uiImage.jpegData(compressionQuality: 0.85)
        } else if let data = item as? Data {
          imageData = downsampleImageDataToJPEG(data) ?? data
        }

        guard let data = imageData, !data.isEmpty, data.count <= Self.maxSingleFileBytes else {
          continuation.resume(returning: nil)
          return
        }
        let saved = SharedFileItem(
          fileName: fileName,
          relativePath: "files/\(index + 1)-\(fileName)",
          mimeType: "image/jpeg",
          isImage: true,
          byteCount: Int64(data.count)
        )
        continuation.resume(returning: ExtractedBlob(item: saved, data: data))
      }
    }
  }

  /// Low-memory ImageIO thumbnail downsample so 48MP photos stay well within the Share Extension RAM cap.
  private static func downsampleImageToJPEG(url: URL) -> Data? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return renderDownsampledJPEG(source: source)
  }

  private static func downsampleImageDataToJPEG(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return renderDownsampledJPEG(source: source)
  }

  private static func renderDownsampledJPEG(source: CGImageSource) -> Data? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Self.maxImageDimension,
      kCGImageSourceShouldCacheImmediately: false,
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      return nil
    }
    return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.84)
  }

  private static func sanitizeFileName(_ name: String, fallbackExtension: String) -> String {
    let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
    let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty {
      return "shared.\(fallbackExtension)"
    }
    return String(cleaned.prefix(120))
  }
}
