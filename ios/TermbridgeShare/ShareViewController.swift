import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS Share Extension floating directly over the source app (X, Safari, Photos, Files, etc.).
/// Hosts `ShareExtensionView` so the user can choose Global or any Mac Agent session and send
/// immediately without leaving the source app.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
  private static let maxFileCount = 6
  private static let maxSingleFileBytes = 8 * 1024 * 1024
  private static let maxSingleVideoBytes = AttachmentPreparation.maximumVideoBytes
  private static let maxTotalBlobBytes = 32 * 1024 * 1024
  private static let maxImageDimension = 1920

  private let model = ShareExtensionModel()
  private var hasStarted = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground

    model.onDismiss = { [weak self] in
      self?.extensionContext?.completeRequest(returningItems: nil)
    }
    model.onOpenMainApp = { [weak self] url in
      self?.openHostApp(url: url)
    }

    let root = ShareExtensionView(model: model) { [weak self] in
      self?.model.stop()
      self?.extensionContext?.cancelRequest(
        withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
      )
    }
    let hosting = UIHostingController(rootView: root)
    addChild(hosting)
    hosting.view.translatesAutoresizingMaskIntoConstraints = false
    hosting.view.backgroundColor = .clear
    view.addSubview(hosting.view)
    NSLayoutConstraint.activate([
      hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
      hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    hosting.didMove(toParent: self)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !hasStarted else { return }
    hasStarted = true
    Task { @MainActor [weak self] in
      await self?.extractSharedItems()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    model.stop()
  }

  @MainActor
  private func extractSharedItems() async {
    SharedInboxStore.purgeExpired()
    let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
    let payloadID = UUID()

    var links: [SharedLinkCard] = []
    var seenLinkKeys: Set<String> = []
    var rawTexts: [String] = []
    var files: [SharedFileItem] = []
    var fileBlobs: [String: Data] = [:]
    var fileThumbnails: [String: Data] = [:]
    var totalBlobBytes = 0

    for item in items {
      let itemTitle = Self.cleanTitle(
        item.attributedTitle?.string ?? item.attributedContentText?.string
      )
      let providers = item.attachments ?? []
      for provider in providers {
        let conformsImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        let conformsMovie = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)

        if conformsImage,
          files.count < Self.maxFileCount
        {
          if let extracted = await Self.extractFileBlob(
            from: provider,
            typeIdentifier: UTType.image.identifier,
            isImage: true,
            isVideo: false,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            if let thumb = extracted.thumbnailData {
              fileThumbnails[extracted.item.relativePath] = thumb
            }
            totalBlobBytes += extracted.data.count
            continue
          }
        }

        if conformsMovie,
          files.count < Self.maxFileCount
        {
          if let extracted = await Self.extractFileBlob(
            from: provider,
            typeIdentifier: UTType.movie.identifier,
            isImage: false,
            isVideo: true,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            if let thumb = extracted.thumbnailData {
              fileThumbnails[extracted.item.relativePath] = thumb
            }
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
            isVideo: false,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            if let thumb = extracted.thumbnailData {
              fileThumbnails[extracted.item.relativePath] = thumb
            }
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
            isVideo: false,
            index: files.count
          ), totalBlobBytes + extracted.data.count <= Self.maxTotalBlobBytes {
            files.append(extracted.item)
            fileBlobs[extracted.item.relativePath] = extracted.data
            if let thumb = extracted.thumbnailData {
              fileThumbnails[extracted.item.relativePath] = thumb
            }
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
    model.finishExtraction(
      payload: payload.isEmpty ? nil : payload,
      fileBlobs: fileBlobs,
      fileThumbnails: fileThumbnails
    )
  }

  /// Best-effort handoff to containing app when staging requires editing in main app.
  private func openHostApp(url: URL) {
    typealias OpenURLMethod = @convention(c) (
      AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?
    ) -> Void

    let selector = Selector(("openURL:options:completionHandler:"))
    var responder: UIResponder? = self
    while let current = responder {
      if current.responds(to: selector), let method = current.method(for: selector) {
        let function = unsafeBitCast(method, to: OpenURLMethod.self)
        function(current, selector, url as NSURL, [:] as NSDictionary, nil)
        return
      }
      responder = current.next
    }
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
    let thumbnailData: Data?
  }

  private static func extractFileBlob(
    from provider: NSItemProvider,
    typeIdentifier: String,
    isImage: Bool,
    isVideo: Bool,
    index: Int
  ) async -> ExtractedBlob? {
    if let blob = await readViaFileRepresentation(
      provider: provider,
      typeIdentifier: typeIdentifier,
      hintIsImage: isImage,
      hintIsVideo: isVideo,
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
    hintIsVideo: Bool,
    index: Int
  ) async -> ExtractedBlob? {
    let copiedFile: (url: URL, tempDir: URL)? = await withCheckedContinuation { continuation in
      provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, _ in
        guard let sourceURL else {
          continuation.resume(returning: nil)
          return
        }
        let tempDir = FileManager.default.temporaryDirectory
          .appendingPathComponent("termbridge-share-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
          try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
          let fallbackName = sourceURL.lastPathComponent.isEmpty
            ? "shared-\(index + 1)"
            : sourceURL.lastPathComponent
          let targetURL = tempDir.appendingPathComponent(fallbackName)
          try FileManager.default.copyItem(at: sourceURL, to: targetURL)
          continuation.resume(returning: (targetURL, tempDir))
        } catch {
          try? FileManager.default.removeItem(at: tempDir)
          continuation.resume(returning: nil)
        }
      }
    }
    guard let copiedFile else { return nil }
    defer { try? FileManager.default.removeItem(at: copiedFile.tempDir) }

    let sourceURL = copiedFile.url
    let ext = sourceURL.pathExtension
    let utType = UTType(filenameExtension: ext) ?? UTType(typeIdentifier)
    let detectedImage = hintIsImage || (utType?.conforms(to: .image) == true)
    let detectedVideo = !detectedImage
      && (hintIsVideo || AttachmentPreparation.isVideoURL(sourceURL, contentType: utType))

    if detectedImage, let jpeg = downsampleImageToJPEG(url: sourceURL) {
      let base = sourceURL.deletingPathExtension().lastPathComponent
      let safeBase = sanitizeFileName(
        base.isEmpty ? "shared-image-\(index + 1)" : base,
        fallbackExtension: "jpg"
      )
      let name = safeBase.lowercased().hasSuffix(".jpg") ? safeBase : "\(safeBase).jpg"
      let item = SharedFileItem(
        fileName: name,
        relativePath: "files/\(index + 1)-\(name)",
        mimeType: "image/jpeg",
        isImage: true,
        byteCount: Int64(jpeg.count)
      )
      return ExtractedBlob(item: item, data: jpeg, thumbnailData: nil)
    }

    if detectedVideo, let prepared = try? await AttachmentPreparation.prepareVideo(sourceURL),
      prepared.data.count <= Self.maxSingleVideoBytes
    {
      let fallbackExt = prepared.mime == "video/quicktime" ? "mov" : (prepared.mime == "video/webm" ? "webm" : "mp4")
      let safeName = sanitizeFileName(prepared.name, fallbackExtension: fallbackExt)
      let item = SharedFileItem(
        fileName: safeName,
        relativePath: "files/\(index + 1)-\(safeName)",
        mimeType: prepared.mime,
        isImage: false,
        byteCount: Int64(prepared.data.count)
      )
      return ExtractedBlob(item: item, data: prepared.data, thumbnailData: prepared.thumbnailData)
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
      return nil
    }
    let item = SharedFileItem(
      fileName: safeName,
      relativePath: "files/\(index + 1)-\(safeName)",
      mimeType: mime,
      isImage: detectedImage,
      byteCount: Int64(data.count)
    )
    return ExtractedBlob(item: item, data: data, thumbnailData: nil)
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
        continuation.resume(returning: ExtractedBlob(item: saved, data: data, thumbnailData: nil))
      }
    }
  }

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
