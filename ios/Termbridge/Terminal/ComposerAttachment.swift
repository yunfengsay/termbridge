import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PreparedAttachment: Sendable {
  let name: String
  let mime: String
  let data: Data
  let thumbnailData: Data?
  let durationSeconds: Double?

  init(
    name: String,
    mime: String,
    data: Data,
    thumbnailData: Data? = nil,
    durationSeconds: Double? = nil
  ) {
    self.name = name
    self.mime = mime
    self.data = data
    self.thumbnailData = thumbnailData
    self.durationSeconds = durationSeconds
  }

  var isImage: Bool { mime.hasPrefix("image/") }
  var isVideo: Bool { mime.hasPrefix("video/") }
}

enum AttachmentPreparation {
  static let maximumBytes = 4 * 1024 * 1024
  static let maximumVideoBytes = 24 * 1024 * 1024
  static let directVideoPassthroughBytes = 6 * 1024 * 1024

  enum Failure: String, Error, LocalizedError {
    case tooLarge = "文件超过 4 MB，请选择较小的文件"
    case videoTooLarge = "视频压缩后仍超过 24 MB，请裁剪后再试"
    case invalid = "无法读取附件，请重新选择"
    case image = "无法处理图片，请换一张图片"
    case video = "无法处理视频，请换一段录屏或视频"
    var errorDescription: String? { rawValue }
  }

  static func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    let minutes = total / 60
    let remainder = total % 60
    return String(format: "%d:%02d", minutes, remainder)
  }

  static func isVideoURL(_ url: URL, contentType: UTType? = nil) -> Bool {
    if let contentType, contentType.conforms(to: .movie) || contentType.conforms(to: .video) {
      return true
    }
    let ext = url.pathExtension.lowercased()
    if ["mp4", "mov", "m4v", "webm"].contains(ext) {
      return true
    }
    if let inferred = UTType(filenameExtension: ext),
      inferred.conforms(to: .movie) || inferred.conforms(to: .video)
    {
      return true
    }
    return false
  }

  /// Async media entry point supporting images, videos/screen recordings, and generic files.
  static func readMedia(
    _ url: URL,
    forceImage: Bool = false,
    forceVideo: Bool = false
  ) async throws -> PreparedAttachment {
    if !forceImage {
      let scoped = url.startAccessingSecurityScopedResource()
      let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
      if scoped { url.stopAccessingSecurityScopedResource() }
      if forceVideo || isVideoURL(url, contentType: contentType) {
        return try await prepareVideo(url)
      }
    }
    return try read(url, forceImage: forceImage)
  }

  /// Called off the interaction thread. ImageIO downsamples before decoding, so
  /// a large camera image never becomes a full-resolution UIKit bitmap.
  static func read(_ url: URL, forceImage: Bool = false) throws -> PreparedAttachment {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
    guard values.isRegularFile == true else { throw Failure.invalid }
    let name = String(url.lastPathComponent.prefix(255))
    let isImage = forceImage || values.contentType?.conforms(to: .image) == true
      || UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    if isImage {
      guard let source = CGImageSourceCreateWithURL(url as CFURL,
        [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Failure.image }
      return try encode(source, name: name)
    }
    guard let size = values.fileSize, size > 0 else { throw Failure.invalid }
    guard size <= maximumBytes else { throw Failure.tooLarge }
    // A second bounded read protects against the file growing after stat().
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
    guard !data.isEmpty else { throw Failure.invalid }
    guard data.count <= maximumBytes else { throw Failure.tooLarge }
    return PreparedAttachment(name: name, mime: "application/octet-stream", data: data)
  }

  static func imageData(_ data: Data) throws -> PreparedAttachment {
    guard let source = CGImageSourceCreateWithData(data as CFData,
      [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Failure.image }
    return try encode(source, name: "粘贴的图片.jpg")
  }

  static func prepareVideo(_ url: URL) async throws -> PreparedAttachment {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }

    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true else { throw Failure.invalid }

    let rawExt = url.pathExtension.lowercased()
    let workExt = rawExt.isEmpty ? "mov" : rawExt
    let baseName = (url.lastPathComponent as NSString).deletingPathExtension
    let cleanBase = baseName.isEmpty ? "录屏" : String(baseName.prefix(240))

    // Clone to a private temp file (O(1) on APFS) so PhotosPicker / FileProvider URLs
    // remain valid across async AVAssetExportSession transcoding.
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("termbridge-video-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let workingURL = tempDir.appendingPathComponent("source.\(workExt)")
    try FileManager.default.copyItem(at: url, to: workingURL)

    let asset = AVURLAsset(url: workingURL)
    let duration = try? await asset.load(.duration)
    let durationSeconds: Double? = {
      guard let duration else { return nil }
      let seconds = CMTimeGetSeconds(duration)
      return (seconds.isFinite && seconds > 0) ? seconds : nil
    }()
    let thumbnailData = await extractVideoThumbnail(asset: asset)

    let fileSize = (try? workingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    guard fileSize > 0 else { throw Failure.invalid }

    let headerData = readPrefix(url: workingURL, maxBytes: 16)
    let detectedDirect = detectVideoFormat(header: headerData, ext: rawExt)

    // Fast path: already a compact MP4/MOV/WebM under 6 MiB — upload immediately with zero transcode wait.
    if fileSize <= directVideoPassthroughBytes, let detectedDirect {
      let data = try Data(contentsOf: workingURL, options: .mappedIfSafe)
      if !data.isEmpty, data.count <= maximumVideoBytes {
        return PreparedAttachment(
          name: "\(cleanBase).\(detectedDirect.ext)",
          mime: detectedDirect.mime,
          data: data,
          thumbnailData: thumbnailData,
          durationSeconds: durationSeconds
        )
      }
    }

    // Adaptive H.264 MP4 transcoding: keeps iPhone screen recording text legible while shrinking size.
    let presets = [
      AVAssetExportPreset1280x720,
      AVAssetExportPreset960x540,
      AVAssetExportPresetMediumQuality,
    ]
    var smallestExport: Data?
    for (index, preset) in presets.enumerated() {
      try Task.checkCancellation()
      guard await AVAssetExportSession.compatibility(
        ofExportPreset: preset,
        with: asset,
        outputFileType: .mp4
      ) else { continue }
      let outputURL = tempDir.appendingPathComponent("export-\(index).mp4")
      guard let exported = await exportMP4(asset: asset, preset: preset, outputURL: outputURL) else {
        continue
      }
      if exported.count <= maximumVideoBytes {
        // If original valid MP4/MOV was already smaller than the transcoded file, keep the smaller one.
        if fileSize <= maximumVideoBytes, fileSize < exported.count, let detectedDirect,
          let original = try? Data(contentsOf: workingURL, options: .mappedIfSafe),
          !original.isEmpty
        {
          return PreparedAttachment(
            name: "\(cleanBase).\(detectedDirect.ext)",
            mime: detectedDirect.mime,
            data: original,
            thumbnailData: thumbnailData,
            durationSeconds: durationSeconds
          )
        }
        return PreparedAttachment(
          name: "\(cleanBase).mp4",
          mime: "video/mp4",
          data: exported,
          thumbnailData: thumbnailData,
          durationSeconds: durationSeconds
        )
      }
      if smallestExport == nil || exported.count < smallestExport!.count {
        smallestExport = exported
      }
    }

    // Fallback: if the source file itself is already a valid MP4/MOV/WebM under the 24 MiB cap.
    if fileSize <= maximumVideoBytes, let detectedDirect {
      let data = try Data(contentsOf: workingURL, options: .mappedIfSafe)
      if !data.isEmpty, data.count <= maximumVideoBytes {
        return PreparedAttachment(
          name: "\(cleanBase).\(detectedDirect.ext)",
          mime: detectedDirect.mime,
          data: data,
          thumbnailData: thumbnailData,
          durationSeconds: durationSeconds
        )
      }
    }

    if smallestExport != nil || fileSize > maximumVideoBytes {
      throw Failure.videoTooLarge
    }
    throw Failure.video
  }

  static func detectVideoFormat(header: Data, ext: String) -> (mime: String, ext: String)? {
    let loweredExt = ext.lowercased()
    if header.count >= 4,
      header[header.startIndex] == 0x1a,
      header[header.startIndex + 1] == 0x45,
      header[header.startIndex + 2] == 0xdf,
      header[header.startIndex + 3] == 0xa3
    {
      return ("video/webm", "webm")
    }
    if header.count >= 12,
      let box = String(data: header.subdata(in: 4..<8), encoding: .ascii),
      ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains(box)
    {
      if loweredExt == "mov" {
        return ("video/quicktime", "mov")
      }
      return ("video/mp4", "mp4")
    }
    return nil
  }

  private static func readPrefix(url: URL, maxBytes: Int) -> Data {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: maxBytes)) ?? Data()
  }

  private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
  }

  private static func exportMP4(asset: AVAsset, preset: String, outputURL: URL) async -> Data? {
    try? FileManager.default.removeItem(at: outputURL)
    guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
    session.shouldOptimizeForNetworkUse = true
    if #available(iOS 18.0, macOS 15.0, *) {
      do {
        try await session.export(to: outputURL, as: .mp4)
      } catch {
        return nil
      }
    } else {
      guard session.supportedFileTypes.contains(.mp4) else { return nil }
      session.outputURL = outputURL
      session.outputFileType = .mp4
      let box = ExportSessionBox(session)
      let status: AVAssetExportSession.Status = await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          box.session.exportAsynchronously {
            continuation.resume(returning: box.session.status)
          }
        }
      } onCancel: {
        box.session.cancelExport()
      }
      guard status == .completed else { return nil }
    }
    guard let data = try? Data(contentsOf: outputURL, options: .mappedIfSafe), !data.isEmpty else {
      return nil
    }
    return data
  }

  private static func extractVideoThumbnail(asset: AVAsset) async -> Data? {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 240, height: 240)
    let cgImage: CGImage? = await withCheckedContinuation { continuation in
      generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
        continuation.resume(returning: image)
      }
    }
    guard let cgImage else { return nil }
    return encodeThumbnailJPEG(cgImage)
  }

  private static func encodeThumbnailJPEG(_ cgImage: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination,
      cgImage,
      [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary
    )
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
  }

  private static func encode(_ source: CGImageSource, name: String) throws -> PreparedAttachment {
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 2048,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary) else { throw Failure.image }
    let previewThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 180,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary).flatMap(encodeThumbnailJPEG)
    for quality in [0.85, 0.65, 0.45] {
      let data = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
      else { throw Failure.image }
      CGImageDestinationAddImage(destination, image,
        [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
      guard CGImageDestinationFinalize(destination) else { throw Failure.image }
      if data.length <= maximumBytes {
        let base = (name as NSString).deletingPathExtension
        return PreparedAttachment(
          name: String(base.prefix(245)) + ".jpg",
          mime: "image/jpeg",
          data: data as Data,
          thumbnailData: previewThumb
        )
      }
    }
    throw Failure.tooLarge
  }
}

/// Pure queue state. The owner pins the Host; each upload additionally pins its
/// session and request. Removed, interrupted and superseded results cannot win.
struct ComposerAttachmentQueue {
  enum State: Equatable {
    case preparing, waiting, uploading(request: String, session: String)
    case ready(String), failed(String)

    var label: String {
      switch self {
      case .preparing: return "处理中"
      case .waiting: return "等待上传"
      case .uploading: return "上传中"
      case .ready: return "已上传"
      case .failed(let message): return message
      }
    }
    var busy: Bool {
      switch self { case .preparing, .uploading: return true; default: return false }
    }
  }
  struct Item: Identifiable {
    let id: UUID
    var name: String
    var prepared: PreparedAttachment?
    var isImage = false
    var isVideo = false
    var thumbnailData: Data?
    var durationSeconds: Double?
    var state: State = .preparing
    var canRetry: Bool {
      if case .failed = state { return prepared != nil }
      return false
    }
  }
  static let limit = 6
  private(set) var items: [Item] = []
  var allReady: Bool { items.allSatisfy { if case .ready = $0.state { return true }; return false } }
  var references: [ComposerPayload.Attachment] {
    items.compactMap { item in
      guard case .ready(let path) = item.state else { return nil }
      return ComposerPayload.Attachment(path: path, isImage: item.isImage, isVideo: item.isVideo)
    }
  }
  mutating func add(name: String, isVideo: Bool = false) -> UUID? {
    guard items.count < Self.limit else { return nil }
    let id = UUID()
    items.append(Item(id: id, name: name, isVideo: isVideo))
    return id
  }
  mutating func prepared(_ id: UUID, result: Result<PreparedAttachment, Error>) {
    guard let index = items.firstIndex(where: { $0.id == id && $0.state == .preparing }) else { return }
    switch result {
    case .success(let attachment):
      let maxAllowed = attachment.isVideo ? AttachmentPreparation.maximumVideoBytes : AttachmentPreparation.maximumBytes
      guard !attachment.data.isEmpty, attachment.data.count <= maxAllowed else {
        let failure: AttachmentPreparation.Failure = attachment.isVideo ? .videoTooLarge : .tooLarge
        items[index].state = .failed(failure.localizedDescription)
        return
      }
      items[index].name = attachment.name
      items[index].isImage = attachment.isImage
      items[index].isVideo = attachment.isVideo
      items[index].thumbnailData = attachment.thumbnailData
      items[index].durationSeconds = attachment.durationSeconds
      items[index].prepared = attachment
      items[index].state = .waiting
    case .failure(let error): items[index].state = .failed(error.localizedDescription)
    }
  }
  mutating func next(session: String) -> Item? {
    guard !items.contains(where: { if case .uploading = $0.state { return true }; return false }),
      let index = items.firstIndex(where: { $0.state == .waiting && $0.prepared != nil }) else { return nil }
    items[index].state = .uploading(request: UUID().uuidString.lowercased(), session: session)
    return items[index]
  }
  @discardableResult
  mutating func finish(request: String, session: String, path: String?, error: String?) -> Bool {
    guard let index = items.firstIndex(where: { $0.state == .uploading(request: request, session: session) }) else { return false }
    if let error {
      let detail = error.trimmingCharacters(in: .whitespacesAndNewlines)
      items[index].state = .failed(detail.isEmpty ? "上传失败，请重试" : String(detail.prefix(200)))
    } else if let path, Self.validPath(path) {
      items[index].state = .ready(path)
      items[index].prepared = nil
    } else {
      items[index].state = .failed("上传结果无效，未发送附件")
    }
    return true
  }
  mutating func interrupt() {
    for index in items.indices {
      if case .uploading = items[index].state {
        items[index].state = .failed("连接中断，结果未确认；可重新上传")
      }
    }
  }
  mutating func retry(_ id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id && $0.canRetry }) else { return }
    items[index].state = .waiting
  }
  mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }
  mutating func clear() { items.removeAll() }
  static func validPath(_ path: String) -> Bool {
    path.hasPrefix("/") && path.utf8.count <= 4096
      && path.rangeOfCharacter(from: CharacterSet(charactersIn: "[]\"'`$\\;|&<>(){}!*?")) == nil
      && path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
  }
}
