import Foundation
import Security

/// A web link / share card shared from another iOS app (X, Safari, Xiaohongshu, etc.).
struct SharedLinkCard: Identifiable, Codable, Equatable, Hashable, Sendable {
  let id: UUID
  let url: String
  let title: String?

  init(id: UUID = UUID(), url: String, title: String? = nil) {
    self.id = id
    self.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.title = (trimmed?.isEmpty == false) ? trimmed : nil
  }

  /// Normalized domain shown as compact card metadata (e.g. `x.com`, `github.com`).
  var host: String {
    guard let parsed = URL(string: url), let rawHost = parsed.host, !rawHost.isEmpty else {
      return url
    }
    if rawHost.lowercased().hasPrefix("www.") {
      return String(rawHost.dropFirst(4))
    }
    return rawHost
  }

  var displayTitle: String {
    if let title, !title.isEmpty, title != url {
      return title
    }
    return host
  }

  /// Single-line safe representation with whitespace around the URL so agents/parsers
  /// never glue trailing punctuation onto the link.
  var formattedInline: String {
    if let title, !title.isEmpty, title != url, title.lowercased() != host.lowercased() {
      let cleanTitle = title
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleanTitle.isEmpty {
        return "\(cleanTitle) \(url)"
      }
    }
    return url
  }

  /// Multi-line representation used in Global conversation messages.
  var formattedBlock: String {
    if let title, !title.isEmpty, title != url, title.lowercased() != host.lowercased() {
      return "\(title)\n\(url)"
    }
    return url
  }
}

/// A file or image shared by the Share Extension.
struct SharedFileItem: Identifiable, Codable, Equatable, Hashable, Sendable {
  let id: UUID
  let fileName: String
  let relativePath: String
  let mimeType: String
  let isImage: Bool
  let byteCount: Int64

  var isVideo: Bool {
    mimeType.lowercased().hasPrefix("video/")
  }

  init(
    id: UUID = UUID(),
    fileName: String,
    relativePath: String,
    mimeType: String,
    isImage: Bool,
    byteCount: Int64
  ) {
    self.id = id
    self.fileName = fileName
    self.relativePath = relativePath
    self.mimeType = mimeType
    self.isImage = isImage
    self.byteCount = byteCount
  }
}

/// Target conversation selected inside the floating Share Extension sheet.
enum ShareTargetDestination: Codable, Equatable, Hashable, Sendable {
  case global
  case session(id: String, displayName: String, source: String)

  var displayLabel: String {
    switch self {
    case .global: return "Global 对话"
    case .session(_, let name, _): return name
    }
  }
}

/// Codable mirror of `ConnectionSettings` stored inside the shared Keychain group so
/// `TermbridgeShare` can connect directly to the paired Mac without leaving the source app.
struct SharedConnectionSnapshot: Codable, Equatable, Sendable {
  let profileID: UUID
  let relayURL: String
  let hostID: String
  let secret: String
  let tlsFingerprint: String
  let hostName: String
  let modeRawValue: String?
  let originRawValue: String
  let alternateRoutes: [SharedRouteSnapshot]

  struct SharedRouteSnapshot: Codable, Equatable, Sendable {
    let relayURL: String
    let secret: String
    let tlsFingerprint: String
    let modeRawValue: String?
  }
}

/// Lightweight Codable mirror of `SessionInfo` cached in the shared Keychain group so the
/// floating Share Extension displays the live session list immediately on frame 1.
struct SharedSessionSnapshot: Codable, Equatable, Identifiable, Sendable {
  let sessionID: String
  let command: String
  let cols: Int
  let rows: Int
  let createdAtMilliseconds: Double
  let viewers: Int
  let source: String
  let name: String?
  let workspace: String?
  let paneID: String?
  let agent: String?
  let status: String?
  let statusKind: String?
  let progress: Int?
  let statusTitle: String?
  let statusApp: String?
  let cwd: String?
  let completedAtMilliseconds: Double?
  let preview: String?

  var id: String { sessionID }
}

/// Shared state mirrored from the main app into the shared Keychain group for `TermbridgeShare`.
struct SharedExtensionContext: Codable, Equatable, Sendable {
  var activeSettings: SharedConnectionSnapshot?
  var sessions: [SharedSessionSnapshot]
  var updatedAt: Date
  var lastDestination: ShareTargetDestination?

  init(
    activeSettings: SharedConnectionSnapshot? = nil,
    sessions: [SharedSessionSnapshot] = [],
    updatedAt: Date = Date(),
    lastDestination: ShareTargetDestination? = nil
  ) {
    self.activeSettings = activeSettings
    self.sessions = sessions
    self.updatedAt = updatedAt
    self.lastDestination = lastDestination
  }
}

/// Unified payload passed from the iOS Share Extension (or `termbridge://share` URL)
/// into the main Termbridge app.
struct SharedIncomingPayload: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let createdAt: Date
  var text: String
  var links: [SharedLinkCard]
  var files: [SharedFileItem]
  /// Optional destination already selected in the floating Share Extension sheet.
  var destination: ShareTargetDestination?
  /// Local directory containing `files` once materialized into the main app's temporary workspace.
  /// Not persisted to JSON; populated by `SharedInboxStore.takePayload`.
  var baseDirectoryPath: String?

  enum CodingKeys: String, CodingKey {
    case id, createdAt, text, links, files, destination
  }

  init(
    id: UUID = UUID(),
    createdAt: Date = Date(),
    text: String = "",
    links: [SharedLinkCard] = [],
    files: [SharedFileItem] = [],
    destination: ShareTargetDestination? = nil,
    baseDirectoryPath: String? = nil
  ) {
    self.id = id
    self.createdAt = createdAt
    self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    self.links = links
    self.files = files
    self.destination = destination
    self.baseDirectoryPath = baseDirectoryPath
  }

  var isEmpty: Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && links.isEmpty
      && files.isEmpty
  }

  var hasImages: Bool { files.contains(where: \.isImage) }
  var hasVideos: Bool { files.contains(where: \.isVideo) }
  var hasNonImageFiles: Bool { files.contains { !$0.isImage } }
  var hasNonMediaFiles: Bool { files.contains { !$0.isImage && !$0.isVideo } }

  var resolvedFileURLs: [URL] {
    guard let baseDirectoryPath else { return [] }
    let base = URL(fileURLWithPath: baseDirectoryPath, isDirectory: true)
    return files.map { base.appendingPathComponent($0.relativePath) }
  }

  var resolvedImageFileURLs: [URL] {
    guard let baseDirectoryPath else { return [] }
    let base = URL(fileURLWithPath: baseDirectoryPath, isDirectory: true)
    return files.filter(\.isImage).map { base.appendingPathComponent($0.relativePath) }
  }

  var resolvedMediaFileURLs: [URL] {
    guard let baseDirectoryPath else { return [] }
    let base = URL(fileURLWithPath: baseDirectoryPath, isDirectory: true)
    return files.filter { $0.isImage || $0.isVideo }.map { base.appendingPathComponent($0.relativePath) }
  }

  /// Merges raw shared plain text alongside already-captured URLs:
  /// - Deduplicates text that merely repeats an already-captured URL (common on X / Safari).
  /// - Extracts bare `http(s)://` URLs embedded inside text (common on Xiaohongshu / WeChat)
  ///   into `SharedLinkCard` entries while preserving remaining caption prose.
  static func mergeSharedText(
    _ rawText: String,
    existingLinks: [SharedLinkCard],
    fallbackTitle: String? = nil
  ) -> (text: String, links: [SharedLinkCard]) {
    var links = existingLinks
    var knownURLs = Set(existingLinks.map { normalizedURLKey($0.url) })
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ("", links) }

    if knownURLs.contains(normalizedURLKey(trimmed)) {
      return ("", links)
    }

    let extracted = extractHTTPURLs(from: trimmed)
    guard !extracted.isEmpty else {
      return (trimmed, links)
    }

    var remaining = trimmed
    for match in extracted {
      let key = normalizedURLKey(match)
      if !knownURLs.contains(key) {
        knownURLs.insert(key)
        links.append(SharedLinkCard(url: match, title: fallbackTitle))
      }
      remaining = remaining.replacingOccurrences(of: match, with: "")
    }

    let cleaned = remaining
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
    return (cleaned, links)
  }

  /// Composes a Global conversation message from user draft + attached link cards + images/videos.
  static func composeGlobalMessage(
    draft: String,
    links: [SharedLinkCard],
    hasImages: Bool,
    hasVideos: Bool = false
  ) -> String {
    let cleanDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let linkBlocks = links.map(\.formattedBlock).filter { !$0.isEmpty }
    var parts: [String] = []
    if !cleanDraft.isEmpty { parts.append(cleanDraft) }
    if !linkBlocks.isEmpty { parts.append(linkBlocks.joined(separator: "\n\n")) }
    let combined = parts.joined(separator: "\n\n")
    if combined.isEmpty && (hasImages || hasVideos) {
      if hasVideos && hasImages { return "请帮我看看附上的图片和视频。" }
      if hasVideos { return "请帮我看看附上的视频。" }
      return "请帮我看看附上的图片。"
    }
    return combined
  }

  private static func normalizedURLKey(_ raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while value.hasSuffix("/") && value.count > 8 {
      value.removeLast()
    }
    return value.lowercased()
  }

  static func extractHTTPURLs(from text: String) -> [String] {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    else { return [] }
    let nsText = text as NSString
    let range = NSRange(location: 0, length: nsText.length)
    var urls: [String] = []
    for match in detector.matches(in: text, options: [], range: range) {
      guard let url = match.url,
        let scheme = url.scheme?.lowercased(),
        scheme == "http" || scheme == "https"
      else { continue }
      let raw = nsText.substring(with: match.range)
      urls.append(raw)
    }
    return urls
  }
}

/// Parses `termbridge://share?id=<uuid>` (shared inbox) and/or inline fallback
/// `termbridge://share?url=<url>&title=<title>&text=<text>`.
struct ShareDeepLink: Equatable, Sendable {
  let payloadID: UUID?
  let inlinePayload: SharedIncomingPayload?

  init?(url: URL) {
    guard url.scheme?.lowercased() == "termbridge",
      url.host?.lowercased() == "share",
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }

    let value: (String) -> String? = { name in
      components.queryItems?.first(where: { $0.name == name })?.value
    }

    if let rawID = value("id"), let uuid = UUID(uuidString: rawID) {
      payloadID = uuid
    } else {
      payloadID = nil
    }

    let rawURL = value("url")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let rawTitle = value("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawText = value("text")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    var links: [SharedLinkCard] = []
    if !rawURL.isEmpty,
      let parsed = URL(string: rawURL),
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    {
      links.append(SharedLinkCard(url: rawURL, title: rawTitle))
    }
    let merged = SharedIncomingPayload.mergeSharedText(rawText, existingLinks: links, fallbackTitle: rawTitle)
    let candidate = SharedIncomingPayload(text: merged.text, links: merged.links)
    inlinePayload = candidate.isEmpty ? nil : candidate

    guard payloadID != nil || inlinePayload != nil else { return nil }
  }

  static func buildURL(id: UUID?, fallbackPayload: SharedIncomingPayload? = nil) -> URL? {
    var components = URLComponents()
    components.scheme = "termbridge"
    components.host = "share"
    var items: [URLQueryItem] = []
    if let id {
      items.append(URLQueryItem(name: "id", value: id.uuidString))
    }
    if let payload = fallbackPayload, payload.files.isEmpty {
      if let firstLink = payload.links.first {
        items.append(URLQueryItem(name: "url", value: firstLink.url))
        if let title = firstLink.title, !title.isEmpty {
          items.append(URLQueryItem(name: "title", value: String(title.prefix(200))))
        }
      }
      if !payload.text.isEmpty {
        items.append(URLQueryItem(name: "text", value: String(payload.text.prefix(1500))))
      }
    }
    guard !items.isEmpty else { return nil }
    components.queryItems = items
    return components.url
  }
}

/// Envelope stored in the shared Keychain access group when handing off from
/// `TermbridgeShare` to `Termbridge` (requires zero Apple Developer Portal App Group setup).
private struct SharedKeychainEnvelope: Codable {
  let payload: SharedIncomingPayload
  /// Maps `SharedFileItem.relativePath` to raw bytes (compressed images / small files).
  let fileBlobs: [String: Data]
}

/// Manages handoff payloads between `TermbridgeShare` and `Termbridge`.
/// Uses the shared Keychain access group (`<TeamID>.com.termbridge.ios.sharebox`) on iOS so
/// sharing works out-of-the-box on any Apple team without portal App Group registration,
/// and supports file-directory storage for deterministic unit tests.
enum SharedInboxStore {
  static let keychainService = "com.termbridge.ios.share.inbox"
  static let keychainGroupSuffix = "com.termbridge.ios.sharebox"
  static let maxPayloadAgeSeconds: TimeInterval = 24 * 60 * 60

  /// Resolves `<TeamID>.com.termbridge.ios.sharebox` from `TermbridgeTeamID` build setting
  /// (injected into Info.plist) so open-source builds never hardcode a team ID.
  static var keychainAccessGroup: String? {
    guard let teamID = Bundle.main.object(forInfoDictionaryKey: "TermbridgeTeamID") as? String else {
      return nil
    }
    let clean = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, !clean.contains("$(") else { return nil }
    return "\(clean).\(keychainGroupSuffix)"
  }

  /// Creates the working directory for directory-backed tests or storage (`<root>/<id>/files/`).
  static func prepareDirectory(for id: UUID, inboxRoot: URL) throws -> (payloadDir: URL, filesDir: URL) {
    let payloadDir = inboxRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    let filesDir = payloadDir.appendingPathComponent("files", isDirectory: true)
    try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
    return (payloadDir, filesDir)
  }

  /// Writes a payload (and optional file blobs) to a directory root (tests) or Shared Keychain (iOS).
  static func save(
    _ payload: SharedIncomingPayload,
    fileBlobs: [String: Data] = [:],
    inboxRoot: URL? = nil
  ) throws {
    if let inboxRoot {
      let (payloadDir, _) = try prepareDirectory(for: payload.id, inboxRoot: inboxRoot)
      for (relPath, bytes) in fileBlobs {
        let dest = payloadDir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
          at: dest.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        try bytes.write(to: dest, options: .atomic)
      }
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let data = try encoder.encode(payload)
      try data.write(to: payloadDir.appendingPathComponent("payload.json"), options: .atomic)
      return
    }

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let envelope = SharedKeychainEnvelope(payload: payload, fileBlobs: fileBlobs)
    let encoded = try encoder.encode(envelope)
    try writeKeychainItem(account: payload.id.uuidString, data: encoded)
  }

  /// Consumes a specific payload by ID and materializes any attached files into `stagingRoot`.
  static func takePayload(
    id: UUID,
    inboxRoot: URL? = nil,
    stagingRoot: URL? = nil
  ) -> SharedIncomingPayload? {
    if let inboxRoot {
      return takeDirectoryPayload(id: id, inboxRoot: inboxRoot, stagingRoot: stagingRoot)
    }
    return takeKeychainPayload(account: id.uuidString, stagingRoot: stagingRoot)
  }

  /// Consumes the newest pending payload (used on app foreground as a safety net).
  static func takeLatestPending(
    inboxRoot: URL? = nil,
    stagingRoot: URL? = nil,
    now: Date = Date()
  ) -> SharedIncomingPayload? {
    if let inboxRoot {
      return takeLatestDirectoryPayload(inboxRoot: inboxRoot, stagingRoot: stagingRoot, now: now)
    }
    return takeLatestKeychainPayload(stagingRoot: stagingRoot, now: now)
  }

  static func purgeExpired(inboxRoot: URL? = nil, now: Date = Date()) {
    if let inboxRoot {
      purgeExpiredDirectory(inboxRoot: inboxRoot, now: now)
      return
    }
    purgeExpiredKeychain(now: now)
  }

  // MARK: - Keychain Handoff Implementation

  private static func baseKeychainQuery(account: String? = nil) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
    ]
    if let account {
      query[kSecAttrAccount as String] = account
    }
    if let group = keychainAccessGroup {
      query[kSecAttrAccessGroup as String] = group
    }
    return query
  }

  private static func writeKeychainItem(account: String, data: Data) throws {
    let deleteQuery = baseKeychainQuery(account: account)
    SecItemDelete(deleteQuery as CFDictionary)

    var addQuery = baseKeychainQuery(account: account)
    addQuery[kSecValueData as String] = data
    addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(addQuery as CFDictionary, nil)
    guard status == errSecSuccess else {
      throw NSError(
        domain: "TermbridgeShare",
        code: Int(status),
        userInfo: [NSLocalizedDescriptionKey: "写入共享暂存失败（\(status)）"]
      )
    }
  }

  private static func takeKeychainPayload(account: String, stagingRoot: URL?) -> SharedIncomingPayload? {
    var query = baseKeychainQuery(account: account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else { return nil }

    // Always delete immediately so the same share is never re-delivered.
    SecItemDelete(baseKeychainQuery(account: account) as CFDictionary)

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let envelope = try? decoder.decode(SharedKeychainEnvelope.self, from: data) else {
      return nil
    }
    return materialize(envelope: envelope, stagingRoot: stagingRoot)
  }

  private static func takeLatestKeychainPayload(stagingRoot: URL?, now: Date) -> SharedIncomingPayload? {
    var query = baseKeychainQuery()
    query[kSecReturnAttributes as String] = true
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitAll

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let rows = result as? [[String: Any]] else { return nil }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    var newest: (account: String, envelope: SharedKeychainEnvelope)?
    for row in rows {
      guard let account = row[kSecAttrAccount as String] as? String,
        let data = row[kSecValueData as String] as? Data
      else { continue }
      guard let envelope = try? decoder.decode(SharedKeychainEnvelope.self, from: data) else {
        SecItemDelete(baseKeychainQuery(account: account) as CFDictionary)
        continue
      }
      if now.timeIntervalSince(envelope.payload.createdAt) > maxPayloadAgeSeconds {
        SecItemDelete(baseKeychainQuery(account: account) as CFDictionary)
        continue
      }
      if newest == nil || envelope.payload.createdAt > newest!.envelope.payload.createdAt {
        newest = (account, envelope)
      }
    }

    guard let target = newest else { return nil }
    SecItemDelete(baseKeychainQuery(account: target.account) as CFDictionary)
    return materialize(envelope: target.envelope, stagingRoot: stagingRoot)
  }

  private static func purgeExpiredKeychain(now: Date) {
    var query = baseKeychainQuery()
    query[kSecReturnAttributes as String] = true
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitAll

    var result: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let rows = result as? [[String: Any]]
    else { return }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for row in rows {
      guard let account = row[kSecAttrAccount as String] as? String,
        let data = row[kSecValueData as String] as? Data
      else { continue }
      if let envelope = try? decoder.decode(SharedKeychainEnvelope.self, from: data),
        now.timeIntervalSince(envelope.payload.createdAt) <= maxPayloadAgeSeconds
      {
        continue
      }
      SecItemDelete(baseKeychainQuery(account: account) as CFDictionary)
    }
  }

  private static func materialize(
    envelope: SharedKeychainEnvelope,
    stagingRoot: URL?
  ) -> SharedIncomingPayload {
    var payload = envelope.payload
    guard !envelope.fileBlobs.isEmpty else { return payload }
    let baseDir = (stagingRoot ?? FileManager.default.temporaryDirectory)
      .appendingPathComponent("TermbridgeShared", isDirectory: true)
      .appendingPathComponent(payload.id.uuidString, isDirectory: true)
    try? FileManager.default.removeItem(at: baseDir)
    for (relPath, bytes) in envelope.fileBlobs {
      let target = baseDir.appendingPathComponent(relPath)
      try? FileManager.default.createDirectory(
        at: target.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try? bytes.write(to: target, options: .atomic)
    }
    payload.baseDirectoryPath = baseDir.path
    return payload
  }

  // MARK: - Directory-Backed Implementation (Unit Tests)

  private static func takeDirectoryPayload(
    id: UUID,
    inboxRoot: URL,
    stagingRoot: URL?
  ) -> SharedIncomingPayload? {
    let sourceDir = inboxRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    let manifestURL = sourceDir.appendingPathComponent("payload.json")
    guard let data = try? Data(contentsOf: manifestURL) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard var payload = try? decoder.decode(SharedIncomingPayload.self, from: data) else {
      try? FileManager.default.removeItem(at: sourceDir)
      return nil
    }

    let targetParent = (stagingRoot ?? FileManager.default.temporaryDirectory)
      .appendingPathComponent("TermbridgeShared", isDirectory: true)
    try? FileManager.default.createDirectory(at: targetParent, withIntermediateDirectories: true)
    let targetDir = targetParent.appendingPathComponent(id.uuidString, isDirectory: true)
    try? FileManager.default.removeItem(at: targetDir)

    if (try? FileManager.default.moveItem(at: sourceDir, to: targetDir)) != nil {
      payload.baseDirectoryPath = targetDir.path
    } else {
      payload.baseDirectoryPath = sourceDir.path
    }
    return payload
  }

  private static func takeLatestDirectoryPayload(
    inboxRoot: URL,
    stagingRoot: URL?,
    now: Date
  ) -> SharedIncomingPayload? {
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: inboxRoot,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) else { return nil }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    var newest: (id: UUID, createdAt: Date)?
    for dir in entries {
      let manifest = dir.appendingPathComponent("payload.json")
      guard let data = try? Data(contentsOf: manifest),
        let payload = try? decoder.decode(SharedIncomingPayload.self, from: data)
      else { continue }
      if now.timeIntervalSince(payload.createdAt) > maxPayloadAgeSeconds {
        try? FileManager.default.removeItem(at: dir)
        continue
      }
      if newest == nil || payload.createdAt > newest!.createdAt {
        newest = (payload.id, payload.createdAt)
      }
    }

    guard let target = newest else { return nil }
    return takeDirectoryPayload(id: target.id, inboxRoot: inboxRoot, stagingRoot: stagingRoot)
  }

  private static func purgeExpiredDirectory(inboxRoot: URL, now: Date) {
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: inboxRoot,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) else { return }

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for dir in entries {
      let manifest = dir.appendingPathComponent("payload.json")
      guard let data = try? Data(contentsOf: manifest),
        let payload = try? decoder.decode(SharedIncomingPayload.self, from: data)
      else { continue }
      if now.timeIntervalSince(payload.createdAt) > maxPayloadAgeSeconds {
        try? FileManager.default.removeItem(at: dir)
      }
    }
  }
}

/// Persists the active connection snapshot, recent session list, and last chosen share target
/// inside the shared Keychain group (`<TeamID>.com.termbridge.ios.sharebox`) so `TermbridgeShare`
/// can render destinations and send directly while floating over the source app.
enum SharedExtensionContextStore {
  static let keychainService = "com.termbridge.ios.share.context"
  static let keychainAccount = "active-context"

  static func load(fileURL: URL? = nil) -> SharedExtensionContext? {
    let data: Data?
    if let fileURL {
      data = try? Data(contentsOf: fileURL)
    } else {
      data = readKeychain()
    }
    guard let data else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(SharedExtensionContext.self, from: data)
  }

  static func save(_ context: SharedExtensionContext, fileURL: URL? = nil) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(context) else { return }
    if let fileURL {
      try? FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try? data.write(to: fileURL, options: .atomic)
      return
    }
    writeKeychain(data)
  }

  static func updateLastDestination(_ destination: ShareTargetDestination, fileURL: URL? = nil) {
    var context = load(fileURL: fileURL) ?? SharedExtensionContext()
    context.lastDestination = destination
    save(context, fileURL: fileURL)
  }

  static func sync(
    settings: ConnectionSettings,
    sessions: [SessionInfo],
    fileURL: URL? = nil
  ) {
    var context = load(fileURL: fileURL) ?? SharedExtensionContext()
    if settings.validationError == nil {
      context.activeSettings = SharedConnectionSnapshot(settings: settings)
    }
    if !sessions.isEmpty {
      context.sessions = sessions.map(SharedSessionSnapshot.init(session:))
    }
    context.updatedAt = Date()
    save(context, fileURL: fileURL)
  }

  private static func baseQuery() -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: keychainAccount,
    ]
    if let group = SharedInboxStore.keychainAccessGroup {
      query[kSecAttrAccessGroup as String] = group
    }
    return query
  }

  private static func readKeychain() -> Data? {
    var query = baseQuery()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess else { return nil }
    return result as? Data
  }

  private static func writeKeychain(_ data: Data) {
    SecItemDelete(baseQuery() as CFDictionary)
    var add = baseQuery()
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}

extension SharedConnectionSnapshot {
  init(settings: ConnectionSettings) {
    profileID = settings.profileID
    relayURL = settings.relayURL
    hostID = settings.hostID
    secret = settings.secret
    tlsFingerprint = settings.tlsFingerprint
    hostName = settings.hostName
    modeRawValue = settings.mode?.rawValue
    originRawValue = settings.origin.rawValue
    alternateRoutes = settings.alternateRoutes.map {
      SharedRouteSnapshot(
        relayURL: $0.relayURL,
        secret: $0.secret,
        tlsFingerprint: $0.tlsFingerprint,
        modeRawValue: $0.mode?.rawValue
      )
    }
  }

  var connectionSettings: ConnectionSettings {
    ConnectionSettings(
      profileID: profileID,
      relayURL: relayURL,
      hostID: hostID,
      secret: secret,
      tlsFingerprint: tlsFingerprint,
      hostName: hostName,
      mode: modeRawValue.flatMap(ConnectionMode.init(rawValue:)),
      origin: ConnectionOrigin(rawValue: originRawValue) ?? .manual,
      alternateRoutes: alternateRoutes.map {
        ConnectionRoute(
          relayURL: $0.relayURL,
          secret: $0.secret,
          tlsFingerprint: $0.tlsFingerprint,
          mode: $0.modeRawValue.flatMap(ConnectionMode.init(rawValue:))
        )
      }
    )
  }
}

extension SharedSessionSnapshot {
  init(session: SessionInfo) {
    sessionID = session.sessionID
    command = session.command
    cols = session.cols
    rows = session.rows
    createdAtMilliseconds = session.createdAtMilliseconds
    viewers = session.viewers
    source = session.source
    name = session.name
    workspace = session.workspace
    paneID = session.paneID
    agent = session.agent
    status = session.status
    statusKind = session.statusKind
    progress = session.progress
    statusTitle = session.statusTitle
    statusApp = session.statusApp
    cwd = session.cwd
    completedAtMilliseconds = session.completedAtMilliseconds
    preview = session.preview
  }

  var sessionInfo: SessionInfo {
    SessionInfo(
      sessionID: sessionID,
      command: command,
      cols: cols,
      rows: rows,
      createdAtMilliseconds: createdAtMilliseconds,
      viewers: viewers,
      source: source,
      name: name,
      workspace: workspace,
      paneID: paneID,
      agent: agent,
      status: status,
      statusKind: statusKind,
      progress: progress,
      statusTitle: statusTitle,
      statusApp: statusApp,
      cwd: cwd,
      completedAtMilliseconds: completedAtMilliseconds,
      preview: preview
    )
  }
}
