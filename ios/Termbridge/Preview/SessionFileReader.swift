import CryptoKit
import Foundation
import UIKit

/// Bounded local disk LRU cache (80 MiB) for remote preview files, validated via Host `ifNoneMatchVersion`.
private final class PreviewFileCache: @unchecked Sendable {
  static let shared = PreviewFileCache()
  private static let maxTotalBytes = 80 * 1024 * 1024

  struct Metadata: Codable, Sendable {
    let version: String
    let resolvedPath: String
    let name: String
    let size: Int
    let sha256: String
    let fileName: String
    let isPreview: Bool
    let originalSize: Int

    init(
      version: String,
      resolvedPath: String,
      name: String,
      size: Int,
      sha256: String,
      fileName: String,
      isPreview: Bool = false,
      originalSize: Int? = nil
    ) {
      self.version = version
      self.resolvedPath = resolvedPath
      self.name = name
      self.size = size
      self.sha256 = sha256
      self.fileName = fileName
      self.isPreview = isPreview
      self.originalSize = originalSize ?? size
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      version = try c.decode(String.self, forKey: .version)
      resolvedPath = try c.decode(String.self, forKey: .resolvedPath)
      name = try c.decode(String.self, forKey: .name)
      size = try c.decode(Int.self, forKey: .size)
      sha256 = try c.decode(String.self, forKey: .sha256)
      fileName = try c.decode(String.self, forKey: .fileName)
      isPreview = try c.decodeIfPresent(Bool.self, forKey: .isPreview) ?? false
      originalSize = try c.decodeIfPresent(Int.self, forKey: .originalSize) ?? size
    }
  }

  struct CachedEntry: Sendable {
    let metadata: Metadata
    let fileURL: URL
  }

  private let lock = NSLock()
  private let rootDir: URL

  private init() {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    rootDir = caches.appendingPathComponent("TermbridgePreviewCache", isDirectory: true)
    try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
  }

  private func keyDirectory(hostID: String, sessionID: String, rawPath: String, variant: String) -> URL {
    let digest = SHA256.hash(data: Data("\(hostID)|\(sessionID)|\(rawPath)|\(variant)".utf8))
      .map { String(format: "%02x", $0) }.joined()
    return rootDir.appendingPathComponent(digest, isDirectory: true)
  }

  func lookup(hostID: String, sessionID: String, rawPath: String, variant: String = "original") -> CachedEntry? {
    lock.lock()
    defer { lock.unlock() }
    let dir = keyDirectory(hostID: hostID, sessionID: sessionID, rawPath: rawPath, variant: variant)
    let metaURL = dir.appendingPathComponent(".meta.json")
    guard let raw = try? Data(contentsOf: metaURL),
      let metadata = try? JSONDecoder().decode(Metadata.self, from: raw)
    else { return nil }
    let fileURL = dir.appendingPathComponent(metadata.fileName)
    guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
    // Touch directory mtime for LRU ordering.
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
    return CachedEntry(metadata: metadata, fileURL: fileURL)
  }

  func store(
    hostID: String,
    sessionID: String,
    rawPath: String,
    variant: String = "original",
    resolvedPath: String,
    name: String,
    size: Int,
    version: String,
    sha256: String,
    isPreview: Bool = false,
    originalSize: Int? = nil,
    data: Data
  ) -> URL? {
    lock.lock()
    defer { lock.unlock() }
    let dir = keyDirectory(hostID: hostID, sessionID: sessionID, rawPath: rawPath, variant: variant)
    let safeName = name.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? "file"
    let fileName = (safeName.isEmpty || safeName == "." || safeName == "..") ? "file" : safeName
    let fileURL = dir.appendingPathComponent(fileName)
    let metaURL = dir.appendingPathComponent(".meta.json")
    do {
      if FileManager.default.fileExists(atPath: dir.path) {
        try? FileManager.default.removeItem(at: dir)
      }
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try data.write(to: fileURL, options: .atomic)
      let metadata = Metadata(
        version: version,
        resolvedPath: resolvedPath,
        name: name,
        size: size,
        sha256: sha256,
        fileName: fileName,
        isPreview: isPreview,
        originalSize: originalSize ?? size
      )
      let encoded = try JSONEncoder().encode(metadata)
      try encoded.write(to: metaURL, options: .atomic)
      evictIfNeededLocked()
      return fileURL
    } catch {
      return nil
    }
  }

  private func evictIfNeededLocked() {
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: rootDir,
      includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else { return }
    var records: [(url: URL, date: Date, size: Int)] = []
    var total = 0
    for dir in entries {
      let values = try? dir.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
      guard values?.isDirectory == true else { continue }
      let date = values?.contentModificationDate ?? .distantPast
      var dirSize = 0
      if let children = try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.fileSizeKey]
      ) {
        for child in children {
          dirSize += (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
      }
      total += dirSize
      records.append((dir, date, dirSize))
    }
    guard total > Self.maxTotalBytes else { return }
    records.sort { $0.date < $1.date }
    for item in records where total > Self.maxTotalBytes {
      try? FileManager.default.removeItem(at: item.url)
      total -= item.size
    }
  }
}

/// Keeps one authenticated `TermbridgeClient` warm across preview clicks (60s idle TTL)
/// so viewing multiple screenshots pays zero TCP/TLS/WS/auth handshake overhead.
@MainActor
private final class PreviewConnectionPool: TermbridgeClientListener {
  static let shared = PreviewConnectionPool()

  private var settingsFingerprint: String?
  private var activeRouteSetKey: String?
  private var client: TermbridgeClient?
  private var isReady = false
  private var idleDisconnectWork: DispatchWorkItem?
  private var readyWaiters: [UUID: () -> Void] = [:]
  private var failureListeners: [UUID: (String) -> Void] = [:]
  private var requestHandlers: [String: (ControlMessage) -> Void] = [:]
  private var directUpgradeObserver: NSObjectProtocol?

  var activeTransportIsDirect: Bool {
    client?.isUsingDirectRoute ?? false
  }

  private init() {
    directUpgradeObserver = NotificationCenter.default.addObserver(
      forName: .termbridgeDirectRouteDidBecomeAvailable,
      object: nil,
      queue: .main
    ) { [weak self] note in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let key = note.userInfo?["routeSetKey"] as? String,
           let activeKey = self.activeRouteSetKey,
           key != activeKey {
          return
        }
        if let client = self.client,
           !client.isUsingDirectRoute,
           self.requestHandlers.isEmpty,
           self.readyWaiters.isEmpty {
          self.tearDown(error: nil)
        }
      }
    }
  }

  private static func fingerprint(for settings: ConnectionSettings) -> String {
    let routesSummary = settings.allRoutes
      .map { "\($0.relayURL)|\($0.tlsFingerprint)|\($0.secret)" }
      .sorted()
      .joined(separator: ";")
    let raw = "\(settings.profileID.uuidString)|\(settings.hostID)|\(settings.routeSetKey)|\(routesSummary)"
    return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func ensureReady(
    settings: ConnectionSettings,
    token: UUID,
    onReady: @escaping () -> Void,
    onFailure: @escaping (String) -> Void
  ) {
    idleDisconnectWork?.cancel()
    idleDisconnectWork = nil
    failureListeners[token] = onFailure

    let fp = Self.fingerprint(for: settings)
    if settingsFingerprint == fp, let client {
      let cachedPreferred = RouteSelectionCache.shared.preferredCachedRoute(
        for: settings,
        network: NetworkPathObserver.shared.currentSnapshot
      )
      let shouldUpgradeToDirect = cachedPreferred?.isDirectConnection == true
        && !client.isUsingDirectRoute
        && requestHandlers.isEmpty
      if !shouldUpgradeToDirect {
        if isReady {
          if !client.isUsingDirectRoute && settings.hasSmartRouteCandidates {
            SmartRouteProber.shared.probeIfNeeded(for: settings)
          }
          onReady()
        } else {
          readyWaiters[token] = onReady
        }
        return
      }
    }

    tearDown(error: nil)
    settingsFingerprint = fp
    activeRouteSetKey = settings.routeSetKey
    readyWaiters[token] = onReady
    let next = TermbridgeClient(settings: settings, listener: self)
    client = next
    next.connect()
  }

  func send(
    requestID: String,
    fields: [String: MessagePackValue],
    handler: @escaping (ControlMessage) -> Void
  ) -> Bool {
    guard let client, isReady else { return false }
    requestHandlers[requestID] = handler
    if client.sendControl(fields) {
      return true
    }
    requestHandlers.removeValue(forKey: requestID)
    return false
  }

  func unregister(token: UUID, requestIDs: [String]) {
    readyWaiters.removeValue(forKey: token)
    failureListeners.removeValue(forKey: token)
    for id in requestIDs {
      requestHandlers.removeValue(forKey: id)
    }
    scheduleIdleDisconnectIfUnused()
  }

  func forceReconnect() {
    tearDown(error: nil)
  }

  private func scheduleIdleDisconnectIfUnused() {
    guard failureListeners.isEmpty && requestHandlers.isEmpty && readyWaiters.isEmpty else { return }
    idleDisconnectWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.failureListeners.isEmpty, self.requestHandlers.isEmpty else { return }
      self.tearDown(error: nil)
    }
    idleDisconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
  }

  private func tearDown(error: String?) {
    idleDisconnectWork?.cancel()
    idleDisconnectWork = nil
    let listeners = Array(failureListeners.values)
    readyWaiters.removeAll()
    requestHandlers.removeAll()
    failureListeners.removeAll()
    isReady = false
    settingsFingerprint = nil
    activeRouteSetKey = nil
    client?.disconnect()
    client = nil
    if let error {
      for notify in listeners { notify(error) }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch state {
      case .failed(let message):
        self.tearDown(error: message)
      case .disconnected:
        self.tearDown(error: "连接已断开。")
      default:
        break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      self.isReady = true
      let waiters = Array(self.readyWaiters.values)
      self.readyWaiters.removeAll()
      for wake in waiters { wake() }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch message.type {
      case "session_file_result":
        if let id = message.string("requestId"), let handler = self.requestHandlers.removeValue(forKey: id) {
          handler(message)
        }
      case "error":
        let detail = message.string("message") ?? "Host 拒绝了文件读取请求。"
        let listeners = Array(self.failureListeners.values)
        for notify in listeners { notify(detail) }
      default:
        break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}

/// Fetches a remote file via Host `session_file_read` / `session_file_result` with:
/// - Shared warm connection pooling (zero handshake per tap)
/// - 512 KiB chunks + lossless gzip transport compression
/// - 6-way concurrent sliding-window chunk pipelining
/// - Local 80 MiB LRU disk cache validated via `ifNoneMatchVersion` (HTTP 304 style)
/// - Off-main-thread SHA-256, caching, and `UIImage.preparingForDisplay()` decoding
@MainActor
final class SessionFileReader: ObservableObject {
  struct LoadedFile {
    let resolvedPath: String
    let name: String
    let size: Int
    let version: String
    let data: Data
    let sha256: String
    let tempFileURL: URL?
    let predecodedImage: UIImage?
    let isPreview: Bool
    let originalSize: Int
  }

  enum LoadState {
    case idle
    case loading(progress: Double)
    case loaded(LoadedFile)
    case failed(String)
  }

  private static let directMaxInFlightChunks = 6
  private static let relayMaxInFlightChunks = 3

  @Published private(set) var state: LoadState = .idle
  @Published private(set) var isUsingDirectRoute = false

  private let settings: ConnectionSettings
  private let sessionID: String
  private let target: ArtifactTarget
  private let listenerToken = UUID()
  private var inFlightRequests: [String: Int] = [:] // requestID -> requestedOffset
  private var receivedChunks: [Int: Data] = [:] // offset -> decoded bytes
  private var receivedBytes = 0
  private var expectedVersion: String?
  private var expectedSize: Int?
  private var resolvedPath: String?
  private var resolvedName: String?
  private var receivedIsPreview = false
  private var receivedOriginalSize: Int?
  private var negotiatedChunkSize = SessionFileChunk.maxChunkBytes
  private var activeMaxInFlightChunks = SessionFileReader.directMaxInFlightChunks
  private var activePreviewDimension: Int?
  private var activeCacheVariant = "original"
  private var preferOriginal = false
  private var nextRequestOffset = 0
  private var cachedEntry: PreviewFileCache.CachedEntry?
  private var finishTask: Task<Void, Never>?
  private var timeoutWork: DispatchWorkItem?
  private var started = false
  private var active = false

  init(settings: ConnectionSettings, sessionID: String, target: ArtifactTarget) {
    self.settings = settings
    self.sessionID = sessionID
    self.target = target
  }

  func start() {
    guard !started else { return }
    started = true
    reload()
  }

  func loadOriginal() {
    preferOriginal = true
    reload()
  }

  func reload() {
    cancelActiveWork()
    if let error = settings.validationError {
      state = .failed(error)
      return
    }
    active = true
    state = .loading(progress: 0)

    PreviewConnectionPool.shared.ensureReady(
      settings: settings,
      token: listenerToken,
      onReady: { [weak self] in
        self?.requestInitialChunk()
      },
      onFailure: { [weak self] message in
        self?.fail(message)
      }
    )
  }

  func stop() {
    started = false
    cancelActiveWork()
  }

  private func cancelActiveWork() {
    active = false
    timeoutWork?.cancel()
    timeoutWork = nil
    finishTask?.cancel()
    finishTask = nil
    let ids = Array(inFlightRequests.keys)
    inFlightRequests.removeAll()
    PreviewConnectionPool.shared.unregister(token: listenerToken, requestIDs: ids)
    receivedChunks.removeAll()
    receivedBytes = 0
    expectedVersion = nil
    expectedSize = nil
    resolvedPath = nil
    resolvedName = nil
    receivedIsPreview = false
    receivedOriginalSize = nil
    negotiatedChunkSize = SessionFileChunk.maxChunkBytes
    activeMaxInFlightChunks = Self.directMaxInFlightChunks
    activePreviewDimension = nil
    activeCacheVariant = "original"
    nextRequestOffset = 0
    cachedEntry = nil
  }

  private func requestInitialChunk() {
    guard active else { return }
    let direct = PreviewConnectionPool.shared.activeTransportIsDirect
    isUsingDirectRoute = direct

    // Tune chunk size, concurrency, and preview mode to the actual transport.
    // Over LAN Direct, pull full lossless originals at max speed; over WAN Relay,
    // use bounded 256 KiB x 3 pipelining and request a fast 1600px JPEG preview for images
    // unless the user asked for the original or we already cached the lossless original locally.
    let cachedOriginal = PreviewFileCache.shared.lookup(
      hostID: settings.hostID,
      sessionID: sessionID,
      rawPath: target.rawPath,
      variant: "original"
    )
    if direct || preferOriginal || target.kind != .image || cachedOriginal != nil {
      activePreviewDimension = nil
      activeCacheVariant = "original"
      cachedEntry = cachedOriginal
    } else {
      let dim = SessionFileChunk.defaultRelayImagePreviewDimension
      activePreviewDimension = dim
      activeCacheVariant = "preview-\(dim)"
      cachedEntry = PreviewFileCache.shared.lookup(
        hostID: settings.hostID,
        sessionID: sessionID,
        rawPath: target.rawPath,
        variant: activeCacheVariant
      )
    }

    if direct {
      negotiatedChunkSize = SessionFileChunk.maxChunkBytes
      activeMaxInFlightChunks = Self.directMaxInFlightChunks
    } else {
      negotiatedChunkSize = SessionFileChunk.relayChunkBytes
      activeMaxInFlightChunks = Self.relayMaxInFlightChunks
    }

    sendChunkRequest(offset: 0, ifNoneMatchVersion: cachedEntry?.metadata.version)
  }

  private func sendChunkRequest(offset: Int, ifNoneMatchVersion: String? = nil) {
    guard active else { return }
    let requestID = UUID().uuidString.lowercased()
    var fields: [String: MessagePackValue] = [
      "t": .string("session_file_read"),
      "requestId": .string(requestID),
      "sessionId": .string(sessionID),
      "path": .string(target.rawPath),
      "offset": .int(Int64(offset)),
      "chunkSize": .int(Int64(negotiatedChunkSize)),
      "acceptEncoding": .string(SessionFileChunk.encodingGzip),
    ]
    if let previewDim = activePreviewDimension {
      fields["previewMaxDimension"] = .int(Int64(previewDim))
    }
    if let version = expectedVersion, offset > 0 {
      fields["version"] = .string(version)
    }
    if let ifNoneMatchVersion, offset == 0 {
      fields["ifNoneMatchVersion"] = .string(ifNoneMatchVersion)
    }
    inFlightRequests[requestID] = offset
    let sent = PreviewConnectionPool.shared.send(requestID: requestID, fields: fields) { [weak self] message in
      self?.handleFileResult(requestID: requestID, message: message)
    }
    guard sent else {
      inFlightRequests.removeValue(forKey: requestID)
      PreviewConnectionPool.shared.forceReconnect()
      fail("无法向 Host 发送文件读取请求。")
      return
    }
    armTimeout()
  }

  private func armTimeout() {
    timeoutWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.active else { return }
      PreviewConnectionPool.shared.forceReconnect()
      self.fail("读取文件超时，请检查连接后重试。")
    }
    timeoutWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
  }

  private func handleFileResult(requestID: String, message: ControlMessage) {
    guard active, let requestedOffset = inFlightRequests.removeValue(forKey: requestID) else { return }
    if let error = message.string("error"), !error.isEmpty {
      fail(error)
      return
    }
    guard let chunk = SessionFileChunk(message: message) else {
      fail("Host 返回了无效的文件分片。")
      return
    }
    guard chunk.size <= ArtifactPreviewLimits.maxPreviewBytes else {
      fail("文件大小超过预览上限（20 MB）。")
      return
    }
    guard chunk.offset == requestedOffset else {
      fail("文件分片偏移不一致。")
      return
    }

    if chunk.notModified, let entry = cachedEntry, entry.metadata.version == chunk.version {
      finishFromCache(entry: entry, chunk: chunk)
      return
    }

    if let expectedVersion, expectedVersion != chunk.version {
      fail("文件在读取过程中发生变化，请刷新重试。")
      return
    }
    if let expectedSize, expectedSize != chunk.size {
      fail("文件大小在读取过程中发生变化，请刷新重试。")
      return
    }

    let isFirstChunk = (expectedVersion == nil)
    expectedVersion = chunk.version
    expectedSize = chunk.size
    resolvedPath = chunk.path ?? target.path
    resolvedName = chunk.name
    if isFirstChunk {
      receivedIsPreview = chunk.isPreview
      receivedOriginalSize = chunk.originalSize
      if !chunk.isPreview {
        activeCacheVariant = "original"
      }
    }

    if receivedChunks[chunk.offset] == nil {
      receivedChunks[chunk.offset] = chunk.data
      receivedBytes += chunk.data.count
    }

    if isFirstChunk {
      // Automatically adapt step size to both 512 KiB new Hosts and 128 KiB legacy Hosts.
      if !chunk.eof && chunk.data.count > 0 {
        let cap = isUsingDirectRoute ? SessionFileChunk.maxChunkBytes : SessionFileChunk.relayChunkBytes
        negotiatedChunkSize = min(cap, max(SessionFileChunk.defaultChunkBytes, chunk.data.count))
      }
      nextRequestOffset = chunk.offset + chunk.data.count
    }

    let totalSize = chunk.size
    if totalSize == 0 || receivedBytes >= totalSize {
      finishFromChunks(
        path: resolvedPath ?? target.path,
        name: resolvedName ?? target.fileName,
        size: totalSize,
        version: chunk.version,
        isPreview: receivedIsPreview,
        originalSize: receivedOriginalSize ?? totalSize
      )
      return
    }

    let progress = min(0.99, Double(receivedBytes) / Double(max(1, totalSize)))
    state = .loading(progress: progress)
    fillPipeline(totalSize: totalSize)
    if !inFlightRequests.isEmpty {
      armTimeout()
    }
  }

  private func fillPipeline(totalSize: Int) {
    while active, inFlightRequests.count < activeMaxInFlightChunks, nextRequestOffset < totalSize {
      let offset = nextRequestOffset
      nextRequestOffset += negotiatedChunkSize
      sendChunkRequest(offset: offset)
    }
  }

  private func finishFromCache(entry: PreviewFileCache.CachedEntry, chunk: SessionFileChunk) {
    timeoutWork?.cancel()
    timeoutWork = nil
    active = false
    PreviewConnectionPool.shared.unregister(token: listenerToken, requestIDs: [])
    let isImage = target.kind == .image
    let fileURL = entry.fileURL
    let meta = entry.metadata
    let resolvedPath = chunk.path ?? meta.resolvedPath
    let name = chunk.name
    let isPreview = chunk.isPreview || meta.isPreview
    let originalSize = max(meta.originalSize, chunk.originalSize)
    finishTask = Task.detached(priority: .userInitiated) { [weak self] in
      guard let data = try? Data(contentsOf: fileURL) else {
        await MainActor.run {
          self?.reload()
        }
        return
      }
      let decodedImage: UIImage? = isImage ? (UIImage(data: data)?.preparingForDisplay() ?? UIImage(data: data)) : nil
      if Task.isCancelled { return }
      let loaded = LoadedFile(
        resolvedPath: resolvedPath,
        name: name,
        size: data.count,
        version: meta.version,
        data: data,
        sha256: meta.sha256,
        tempFileURL: fileURL,
        predecodedImage: decodedImage,
        isPreview: isPreview,
        originalSize: originalSize
      )
      await MainActor.run {
        guard let self else { return }
        self.state = .loaded(loaded)
      }
    }
  }

  private func finishFromChunks(
    path: String,
    name: String,
    size: Int,
    version: String,
    isPreview: Bool,
    originalSize: Int
  ) {
    timeoutWork?.cancel()
    timeoutWork = nil
    active = false
    let pendingIds = Array(inFlightRequests.keys)
    inFlightRequests.removeAll()
    PreviewConnectionPool.shared.unregister(token: listenerToken, requestIDs: pendingIds)

    let chunks = receivedChunks
    receivedChunks.removeAll()
    let hostID = settings.hostID
    let sessionID = self.sessionID
    let rawPath = target.rawPath
    let cacheVariant = activeCacheVariant
    let isImage = target.kind == .image

    finishTask = Task.detached(priority: .userInitiated) { [weak self] in
      var assembled = Data()
      assembled.reserveCapacity(size)
      var cursor = 0
      while cursor < size {
        guard let part = chunks[cursor], !part.isEmpty else {
          await MainActor.run { self?.fail("文件分片不完整，请重试。") }
          return
        }
        assembled.append(part)
        cursor += part.count
      }
      if Task.isCancelled { return }
      let sha = SHA256.hash(data: assembled).map { String(format: "%02x", $0) }.joined()
      let cachedURL = PreviewFileCache.shared.store(
        hostID: hostID,
        sessionID: sessionID,
        rawPath: rawPath,
        variant: cacheVariant,
        resolvedPath: path,
        name: name,
        size: size,
        version: version,
        sha256: sha,
        isPreview: isPreview,
        originalSize: originalSize,
        data: assembled
      )
      let decodedImage: UIImage? = isImage ? (UIImage(data: assembled)?.preparingForDisplay() ?? UIImage(data: assembled)) : nil
      if Task.isCancelled { return }
      let loaded = LoadedFile(
        resolvedPath: path,
        name: name,
        size: size,
        version: version,
        data: assembled,
        sha256: sha,
        tempFileURL: cachedURL,
        predecodedImage: decodedImage,
        isPreview: isPreview,
        originalSize: originalSize
      )
      await MainActor.run {
        guard let self else { return }
        self.state = .loaded(loaded)
      }
    }
  }

  private func fail(_ message: String) {
    cancelActiveWork()
    state = .failed(message)
  }
}
