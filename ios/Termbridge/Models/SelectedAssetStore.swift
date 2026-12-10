import CryptoKit
import Foundation

/// Persistent per-device Peer ID shared by Global image attachments and Reverse Phone Actions.
enum IOSDeviceIdentity {
  static let defaultsKey = "ios.phone.device-id"

  static func deviceID(defaults: UserDefaults = .standard) -> String {
    if let existing = defaults.string(forKey: defaultsKey), existing.count >= 16 {
      return existing
    }
    let created = UUID().uuidString.lowercased()
    defaults.set(created, forKey: defaultsKey)
    return created
  }
}

/// Holds explicitly user-selected images for Global turns so Host can pull encrypted chunks via
/// `phone.asset.read` without ever accessing the device photo library directly.
final class IOSSelectedAssetStore: @unchecked Sendable {
  static let shared = IOSSelectedAssetStore()
  static let maxItems = 20
  static let maxAssetBytes = 8 * 1024 * 1024
  static let maxVideoAssetBytes = 24 * 1024 * 1024
  static let maxBatchBytes = 64 * 1024 * 1024
  static let defaultReadBytes = 64 * 1024
  static let maxReadBytes = 96 * 1024
  static let retentionSeconds: TimeInterval = 30 * 60

  struct ImportInput: Equatable, Sendable {
    let name: String
    let mime: String
    let data: Data
  }

  enum StoreError: LocalizedError {
    case invalidID
    case emptySelection
    case imageTooLarge
    case videoTooLarge
    case batchTooLarge
    case unsupportedType
    case notFound
    case outOfRange
    case missingCryptoParams

    var errorDescription: String? {
      switch self {
      case .invalidID: return "无效的附件标识"
      case .emptySelection: return "未选择任何图片或视频"
      case .imageTooLarge: return "单张图片不能超过 8 MB"
      case .videoTooLarge: return "单个视频不能超过 24 MB"
      case .batchTooLarge: return "所选媒体总大小超过 64 MB"
      case .unsupportedType: return "仅支持图片（JPEG / PNG / WebP）或视频（MP4 / MOV / WebM）"
      case .notFound: return "所选附件已过期或不存在"
      case .outOfRange: return "附件读取偏移超出范围"
      case .missingCryptoParams: return "缺少加密传输参数"
      }
    }
  }

  private let lock = NSLock()
  private let rootURL: URL
  private let fileManager: FileManager

  init(rootURL: URL? = nil, fileManager: FileManager = .default) {
    self.fileManager = fileManager
    if let rootURL {
      self.rootURL = rootURL
    } else {
      let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? fileManager.temporaryDirectory
      self.rootURL = base.appendingPathComponent("termbridge-selected-assets", isDirectory: true)
    }
  }

  func importBatch(
    inputs: [ImportInput],
    deviceID: String = IOSDeviceIdentity.deviceID()
  ) throws -> BrainImageAttachmentInfo {
    let bounded = Array(inputs.prefix(Self.maxItems))
    guard !bounded.isEmpty else { throw StoreError.emptySelection }
    let actionID = "brain-image-\(UUID().uuidString.lowercased())"
    guard Self.isSafeID(actionID) else { throw StoreError.invalidID }

    return try lock.withLock {
      cleanupExpiredLocked()
      let actionDir = rootURL.appendingPathComponent(actionID, isDirectory: true)
      try fileManager.createDirectory(at: actionDir, withIntermediateDirectories: true)
      var totalBytes = 0
      var assets: [BrainImageAssetInfo] = []
      do {
        for input in bounded {
          let mime = Self.normalizeMime(input.mime)
          let isVideo = Self.allowedVideoMimes.contains(mime)
          guard Self.allowedImageMimes.contains(mime) || isVideo else { throw StoreError.unsupportedType }
          let maxBytes = isVideo ? Self.maxVideoAssetBytes : Self.maxAssetBytes
          guard !input.data.isEmpty, input.data.count <= maxBytes else {
            throw isVideo ? StoreError.videoTooLarge : StoreError.imageTooLarge
          }
          totalBytes += input.data.count
          guard totalBytes <= Self.maxBatchBytes else { throw StoreError.batchTooLarge }

          let assetID = UUID().uuidString.lowercased()
          let safeName = Self.sanitizeName(input.name, fallbackMime: mime)
          let sha256 = SHA256.hash(data: input.data).map { String(format: "%02x", $0) }.joined()
          let asset = BrainImageAssetInfo(
            assetID: assetID,
            name: safeName,
            mime: mime,
            size: input.data.count,
            sha256: sha256
          )
          let dataURL = actionDir.appendingPathComponent("\(assetID).data")
          let metaURL = actionDir.appendingPathComponent("\(assetID).json")
          try input.data.write(to: dataURL, options: .atomic)
          let encodedMeta = try JSONEncoder().encode(asset)
          try encodedMeta.write(to: metaURL, options: .atomic)
          assets.append(asset)
        }
        return BrainImageAttachmentInfo(actionID: actionID, deviceID: deviceID, assets: assets)
      } catch {
        try? fileManager.removeItem(at: actionDir)
        throw error
      }
    }
  }

  func readChunk(args: [String: MessagePackValue]) throws -> [String: MessagePackValue] {
    guard let actionID = args["actionId"]?.stringValue, Self.isSafeID(actionID),
      let assetID = args["assetId"]?.stringValue, Self.isSafeID(assetID)
    else { throw StoreError.invalidID }
    guard let clientPublicKey = args["clientPublicKey"]?.stringValue, !clientPublicKey.isEmpty,
      let salt = args["salt"]?.stringValue, !salt.isEmpty
    else { throw StoreError.missingCryptoParams }

    let offset = max(0, args["offset"]?.intValue ?? 0)
    let requestedLength = args["length"]?.intValue ?? Self.defaultReadBytes
    let length = min(max(1, requestedLength), Self.maxReadBytes)

    let (asset, chunkData, totalSize): (BrainImageAssetInfo, Data, Int) = try lock.withLock {
      let actionDir = rootURL.appendingPathComponent(actionID, isDirectory: true)
      let metaURL = actionDir.appendingPathComponent("\(assetID).json")
      let dataURL = actionDir.appendingPathComponent("\(assetID).data")
      guard fileManager.fileExists(atPath: metaURL.path),
        fileManager.fileExists(atPath: dataURL.path)
      else { throw StoreError.notFound }

      let metaBytes = try Data(contentsOf: metaURL)
      let asset = try JSONDecoder().decode(BrainImageAssetInfo.self, from: metaBytes)
      let handle = try FileHandle(forReadingFrom: dataURL)
      defer { try? handle.close() }
      let fileEnd = Int(try handle.seekToEnd())
      guard offset < fileEnd else { throw StoreError.outOfRange }
      try handle.seek(toOffset: UInt64(offset))
      let toRead = min(length, fileEnd - offset)
      let chunk = try handle.read(upToCount: toRead) ?? Data()
      guard !chunk.isEmpty else { throw StoreError.outOfRange }
      return (asset, chunk, fileEnd)
    }

    let receiver = try ArtifactCrypto.createReceiver(
      senderPublicKeyBase64: clientPublicKey,
      saltBase64: salt
    )
    let encrypted = try ArtifactCrypto.encrypt(
      key: receiver.symmetricKey,
      artifactID: assetID,
      offset: offset,
      plaintext: chunkData
    )
    let nextOffset = offset + chunkData.count
    return [
      "actionId": .string(actionID),
      "assetId": .string(asset.assetID),
      "name": .string(asset.name),
      "mime": .string(asset.mime),
      "size": .int(Int64(totalSize)),
      "sha256": .string(asset.sha256),
      "offset": .int(Int64(offset)),
      "nextOffset": .int(Int64(nextOffset)),
      "eof": .bool(nextOffset == totalSize),
      "encrypted": .bool(true),
      "phonePublicKey": .string(receiver.publicKeyBase64),
      "iv": .string(encrypted.ivBase64),
      "ciphertext": .string(encrypted.ciphertextBase64),
      "plainBytes": .int(Int64(encrypted.plainBytes)),
    ]
  }

  @discardableResult
  func delete(actionID: String) -> Bool {
    guard Self.isSafeID(actionID) else { return false }
    return lock.withLock {
      let actionDir = rootURL.appendingPathComponent(actionID, isDirectory: true)
      guard fileManager.fileExists(atPath: actionDir.path) else { return false }
      return (try? fileManager.removeItem(at: actionDir)) != nil
    }
  }

  func delete(args: [String: MessagePackValue]) throws -> [String: MessagePackValue] {
    guard let actionID = args["actionId"]?.stringValue, Self.isSafeID(actionID) else {
      throw StoreError.invalidID
    }
    let deleted = delete(actionID: actionID)
    return ["actionId": .string(actionID), "deleted": .bool(deleted)]
  }

  private func cleanupExpiredLocked() {
    guard let dirs = try? fileManager.contentsOfDirectory(
      at: rootURL, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return }
    let cutoff = Date().addingTimeInterval(-Self.retentionSeconds)
    for url in dirs {
      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      if let modified = values?.contentModificationDate, modified < cutoff {
        try? fileManager.removeItem(at: url)
      }
    }
  }

  private static let allowedImageMimes: Set<String> = ["image/jpeg", "image/png", "image/webp"]
  private static let allowedVideoMimes: Set<String> = ["video/mp4", "video/quicktime", "video/webm"]

  private static func normalizeMime(_ mime: String) -> String {
    let lowered = mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lowered == "image/jpg" { return "image/jpeg" }
    if lowered == "video/x-m4v" { return "video/mp4" }
    return lowered
  }

  private static func sanitizeName(_ raw: String, fallbackMime: String) -> String {
    let cleaned = raw
      .components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\")))
      .joined(separator: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleaned.isEmpty {
      return String(cleaned.prefix(160))
    }
    switch fallbackMime {
    case "image/png": return "image.png"
    case "image/webp": return "image.webp"
    case "video/mp4": return "video.mp4"
    case "video/quicktime": return "video.mov"
    case "video/webm": return "video.webm"
    default: return "image.jpg"
    }
  }

  static func isSafeID(_ value: String) -> Bool {
    guard (1...128).contains(value.count) else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
      (scalar.value >= 0x30 && scalar.value <= 0x39)
        || (scalar.value >= 0x41 && scalar.value <= 0x5A)
        || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        || scalar == "-" || scalar == "_"
    }
  }
}
