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
  static let directVideoPassthroughBytes = 3 * 1024 * 1024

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

    // Fast path: already a compact MP4/MOV/WebM under 3 MiB — upload immediately with zero transcode wait.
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

    // Fast single-pass hardware H.264 transcode (720p max, 30fps cap, adaptive ~1.5 Mbps).
    // Typically shrinks a 15-30s iPhone screen recording from 15-30 MB down to ~2-4 MB in ~1-2s.
    try Task.checkCancellation()
    let hwOutputURL = tempDir.appendingPathComponent("hw-export.mp4")
    if let transcoded = await transcodeHardwareMP4(
      asset: asset,
      durationSeconds: durationSeconds,
      outputURL: hwOutputURL
    ), !transcoded.isEmpty, transcoded.count <= maximumVideoBytes {
      if fileSize <= maximumVideoBytes, fileSize < transcoded.count, let detectedDirect,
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
        data: transcoded,
        thumbnailData: thumbnailData,
        durationSeconds: durationSeconds
      )
    }

    // Fallback export for exotic containers/codecs where AVAssetReader cannot read tracks directly.
    let fallbackPresets = [AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]
    var smallestExport: Data?
    for (index, preset) in fallbackPresets.enumerated() {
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

  private final class HardwareTranscodeBox: @unchecked Sendable {
    let reader: AVAssetReader
    let writer: AVAssetWriter
    let videoOutput: AVAssetReaderTrackOutput
    let videoInput: AVAssetWriterInput
    let audioOutput: AVAssetReaderTrackOutput?
    let audioInput: AVAssetWriterInput?
    init(
      reader: AVAssetReader,
      writer: AVAssetWriter,
      videoOutput: AVAssetReaderTrackOutput,
      videoInput: AVAssetWriterInput,
      audioOutput: AVAssetReaderTrackOutput?,
      audioInput: AVAssetWriterInput?
    ) {
      self.reader = reader
      self.writer = writer
      self.videoOutput = videoOutput
      self.videoInput = videoInput
      self.audioOutput = audioOutput
      self.audioInput = audioInput
    }
  }

  private static func evenDimension(_ value: CGFloat) -> Int {
    max(16, (Int(value.rounded()) / 2) * 2)
  }

  private static func transcodeHardwareMP4(
    asset: AVAsset,
    durationSeconds: Double?,
    outputURL: URL
  ) async -> Data? {
    try? FileManager.default.removeItem(at: outputURL)
    guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
      let naturalSize = try? await videoTrack.load(.naturalSize),
      let preferredTransform = try? await videoTrack.load(.preferredTransform),
      naturalSize.width > 0, naturalSize.height > 0
    else { return nil }

    let duration = max(durationSeconds ?? 10.0, 1.0)
    let maxLongEdge: CGFloat = duration > 120 ? 720 : (duration > 45 ? 960 : 1280)
    let displaySize = naturalSize.applying(preferredTransform)
    let displayLong = max(abs(displaySize.width), abs(displaySize.height))
    let scale = displayLong > maxLongEdge ? (maxLongEdge / displayLong) : 1.0
    let encodedWidth = evenDimension(naturalSize.width * scale)
    let encodedHeight = evenDimension(naturalSize.height * scale)

    // Target ~1.5 Mbps for crisp 720p UI text; taper smoothly for long clips so output fits comfortably in <= 14 MiB.
    let budgetBitrate = Int((14.0 * 1024.0 * 1024.0 * 8.0) / duration)
    let videoBitrate = min(1_500_000, max(500_000, budgetBitrate))

    guard let reader = try? AVAssetReader(asset: asset),
      let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    else { return nil }
    writer.shouldOptimizeForNetworkUse = true

    let readerVideoSettings: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    ]
    let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerVideoSettings)
    videoOutput.alwaysCopiesSampleData = false
    guard reader.canAdd(videoOutput) else { return nil }
    reader.add(videoOutput)

    let videoSettings: [String: Any] = [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: encodedWidth,
      AVVideoHeightKey: encodedHeight,
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: videoBitrate,
        AVVideoMaxKeyFrameIntervalKey: 60,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoExpectedSourceFrameRateKey: 30,
      ],
    ]
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false
    videoInput.transform = preferredTransform
    guard writer.canAdd(videoInput) else { return nil }
    writer.add(videoInput)

    var audioOutput: AVAssetReaderTrackOutput?
    var audioInput: AVAssetWriterInput?
    if let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
      let readerAudioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsNonInterleaved: false,
      ]
      let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerAudioSettings)
      aOut.alwaysCopiesSampleData = false
      let writerAudioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: 44_100,
        AVEncoderBitRateKey: 64_000,
      ]
      let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: writerAudioSettings)
      aIn.expectsMediaDataInRealTime = false
      if reader.canAdd(aOut), writer.canAdd(aIn) {
        reader.add(aOut)
        writer.add(aIn)
        audioOutput = aOut
        audioInput = aIn
      }
    }

    guard writer.startWriting(), reader.startReading() else { return nil }
    writer.startSession(atSourceTime: .zero)

    let box = HardwareTranscodeBox(
      reader: reader,
      writer: writer,
      videoOutput: videoOutput,
      videoInput: videoInput,
      audioOutput: audioOutput,
      audioInput: audioInput
    )

    let completed: Bool = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let group = DispatchGroup()
        let videoQueue = DispatchQueue(label: "com.termbridge.video.transcode.video", qos: .userInitiated)
        group.enter()
        var videoFinished = false
        var lastVideoPTS = CMTime.invalid
        let minFrameInterval = CMTime(seconds: 1.0 / 32.0, preferredTimescale: 600)

        box.videoInput.requestMediaDataWhenReady(on: videoQueue) {
          while box.videoInput.isReadyForMoreMediaData {
            guard box.reader.status == .reading,
              let sample = box.videoOutput.copyNextSampleBuffer()
            else {
              if !videoFinished {
                videoFinished = true
                box.videoInput.markAsFinished()
                group.leave()
              }
              return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if lastVideoPTS.isValid && pts.isValid {
              let delta = CMTimeSubtract(pts, lastVideoPTS)
              if CMTimeCompare(delta, minFrameInterval) < 0 {
                continue
              }
            }
            if box.videoInput.append(sample) {
              lastVideoPTS = pts
            } else if !videoFinished {
              videoFinished = true
              box.videoInput.markAsFinished()
              group.leave()
              return
            }
          }
        }

        if let aOut = box.audioOutput, let aIn = box.audioInput {
          let audioQueue = DispatchQueue(label: "com.termbridge.video.transcode.audio", qos: .userInitiated)
          group.enter()
          var audioFinished = false
          aIn.requestMediaDataWhenReady(on: audioQueue) {
            while aIn.isReadyForMoreMediaData {
              guard box.reader.status == .reading,
                let sample = aOut.copyNextSampleBuffer()
              else {
                if !audioFinished {
                  audioFinished = true
                  aIn.markAsFinished()
                  group.leave()
                }
                return
              }
              if !aIn.append(sample), !audioFinished {
                audioFinished = true
                aIn.markAsFinished()
                group.leave()
                return
              }
            }
          }
        }

        group.notify(queue: videoQueue) {
          if box.reader.status == .cancelled || box.reader.status == .failed {
            box.writer.cancelWriting()
            continuation.resume(returning: false)
            return
          }
          box.writer.finishWriting {
            continuation.resume(returning: box.writer.status == .completed)
          }
        }
      }
    } onCancel: {
      box.reader.cancelReading()
      box.writer.cancelWriting()
    }

    guard completed else { return nil }
    guard let data = try? Data(contentsOf: outputURL, options: .mappedIfSafe), !data.isEmpty else {
      return nil
    }
    return data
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
  static let uploadChunkBytes = 256 * 1024

  struct UploadChunk: Equatable, Sendable {
    let request: String
    let session: String
    let mime: String
    let fileName: String
    let data: Data
    let chunkIndex: Int
    let totalChunks: Int
    let totalBytes: Int
    let isVideo: Bool

    var controlFields: [String: MessagePackValue] {
      var fields: [String: MessagePackValue] = [
        "t": .string("session_upload"),
        "id": .string(request),
        "sessionId": .string(session),
        "mime": .string(mime),
        "fileName": .string(fileName),
        "data": .binary(data),
      ]
      if totalChunks > 1 {
        fields["chunkIndex"] = .int(Int64(chunkIndex))
        fields["totalChunks"] = .int(Int64(totalChunks))
        fields["totalBytes"] = .int(Int64(totalBytes))
      }
      return fields
    }
  }

  enum State: Equatable {
    case preparing, waiting, uploading(request: String, session: String, sentChunks: Int = 0, totalChunks: Int = 1)
    case ready(String), failed(String)

    var label: String {
      switch self {
      case .preparing: return "处理中"
      case .waiting: return "等待上传"
      case .uploading(_, _, let sentChunks, let totalChunks):
        guard totalChunks > 1 else { return "上传中" }
        let pct = min(99, max(1, Int((Double(sentChunks) / Double(totalChunks)) * 100.0)))
        return "上传中 \(pct)%"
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
    var statusLabel: String {
      if isVideo && state == .preparing { return "压缩中" }
      return state.label
    }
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
      let index = items.firstIndex(where: { $0.state == .waiting && $0.prepared != nil }),
      let prepared = items[index].prepared else { return nil }
    let totalChunks = Self.chunkCount(for: prepared.data.count)
    items[index].state = .uploading(
      request: UUID().uuidString.lowercased(),
      session: session,
      sentChunks: 0,
      totalChunks: totalChunks
    )
    return items[index]
  }
  mutating func nextChunk(session: String) -> UploadChunk? {
    guard let item = next(session: session),
      let prepared = item.prepared,
      case .uploading(let request, _, _, let totalChunks) = item.state
    else { return nil }
    return Self.makeChunk(
      request: request,
      session: session,
      prepared: prepared,
      chunkIndex: 0,
      totalChunks: totalChunks
    )
  }
  mutating func acknowledgeChunk(request: String, session: String, chunkIndex: Int) -> UploadChunk? {
    guard let index = items.firstIndex(where: {
      if case .uploading(let r, let s, let sent, _) = $0.state {
        return r == request && s == session && sent == chunkIndex
      }
      return false
    }), let prepared = items[index].prepared,
      case .uploading(_, _, _, let totalChunks) = items[index].state
    else { return nil }
    let nextIndex = chunkIndex + 1
    guard nextIndex < totalChunks else { return nil }
    items[index].state = .uploading(
      request: request,
      session: session,
      sentChunks: nextIndex,
      totalChunks: totalChunks
    )
    return Self.makeChunk(
      request: request,
      session: session,
      prepared: prepared,
      chunkIndex: nextIndex,
      totalChunks: totalChunks
    )
  }
  @discardableResult
  mutating func finish(request: String, session: String, path: String?, error: String?) -> Bool {
    guard let index = items.firstIndex(where: {
      if case .uploading(let r, let s, _, _) = $0.state { return r == request && s == session }
      return false
    }) else { return false }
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
  private static func chunkCount(for byteCount: Int) -> Int {
    guard byteCount > uploadChunkBytes else { return 1 }
    return (byteCount + uploadChunkBytes - 1) / uploadChunkBytes
  }
  private static func makeChunk(
    request: String,
    session: String,
    prepared: PreparedAttachment,
    chunkIndex: Int,
    totalChunks: Int
  ) -> UploadChunk {
    let start = chunkIndex * uploadChunkBytes
    let end = min(prepared.data.count, start + uploadChunkBytes)
    let slice = totalChunks == 1 ? prepared.data : prepared.data.subdata(in: start..<end)
    return UploadChunk(
      request: request,
      session: session,
      mime: prepared.mime,
      fileName: prepared.name,
      data: slice,
      chunkIndex: chunkIndex,
      totalChunks: totalChunks,
      totalBytes: prepared.data.count,
      isVideo: prepared.isVideo
    )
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
