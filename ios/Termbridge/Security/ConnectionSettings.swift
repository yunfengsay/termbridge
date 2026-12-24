import Foundation
import Security
import CryptoKit
#if os(macOS)
  import SystemConfiguration
#endif

enum MachineIdentity {
  /// Single authoritative machine display name on macOS (`ComputerName`, matching `scutil --get ComputerName`).
  static var computerName: String {
    #if os(macOS)
      if let name = SCDynamicStoreCopyComputerName(nil, nil) as String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
      }
      if let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
         !localized.isEmpty
      {
        return localized
      }
      let raw = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
      let stripped = raw.lowercased().hasSuffix(".local") ? String(raw.dropLast(6)) : raw
      return stripped.isEmpty ? "Mac" : stripped
    #else
      return "TermBridge"
    #endif
  }
}

enum ConnectionMode: String, Codable { case relay, direct }

enum ConnectionOrigin: String, Codable, Equatable {
  case manual
  case discovered

  var label: String { self == .discovered ? "自动发现" : "手动配对" }
}

struct ConnectionRoute: Codable, Equatable, Hashable {
  var relayURL: String
  var secret: String
  var tlsFingerprint: String
  var mode: ConnectionMode?

  var normalizedFingerprint: String {
    tlsFingerprint.filter { $0.isLetter || $0.isNumber }.lowercased()
  }

  var isDirectConnection: Bool {
    if let mode { return mode == .direct }
    return LANConnection.isDirectEndpoint(relayURL)
      && LANConnection.isPrivate(URL(string: relayURL)?.host ?? "")
  }

  var channelLabel: String { isDirectConnection ? "内网直连" : "中继" }

  var endpointSummary: String {
    let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else { return trimmed }
    if let port = url.port { return "\(host):\(port)" }
    return host
  }

  func normalized() -> ConnectionRoute {
    ConnectionRoute(
      relayURL: relayURL.trimmingCharacters(in: .whitespacesAndNewlines),
      secret: secret,
      tlsFingerprint: normalizedFingerprint,
      mode: mode)
  }

  func sameEndpoint(as other: ConnectionRoute) -> Bool {
    sameURL(as: other)
      && secret == other.secret
      && normalizedFingerprint == other.normalizedFingerprint
  }

  func sameURL(as other: ConnectionRoute) -> Bool {
    relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
      .caseInsensitiveCompare(other.relayURL.trimmingCharacters(in: .whitespacesAndNewlines))
      == .orderedSame
  }
}

struct ConnectionSettings: Equatable, Identifiable {
  var profileID: UUID
  var relayURL: String
  var hostID: String
  var secret: String
  var tlsFingerprint: String
  var hostName: String
  var mode: ConnectionMode?
  var origin: ConnectionOrigin
  var alternateRoutes: [ConnectionRoute]

  // Old records did not store the user's selection. Preserve the historical
  // private-address default; a public/corporate IPv4 alone never implies LAN.
  var isDirectConnection: Bool {
    if let mode { return mode == .direct }
    return LANConnection.isDirectEndpoint(relayURL)
      && LANConnection.isPrivate(URL(string: relayURL)?.host ?? "")
  }

  var id: UUID { profileID }
  var isDiscovered: Bool { origin == .discovered }
  var originLabel: String { origin.label }
  var channelLabel: String { isDirectConnection ? "内网直连" : "中继" }

  var primaryRoute: ConnectionRoute {
    ConnectionRoute(
      relayURL: relayURL,
      secret: secret,
      tlsFingerprint: normalizedFingerprint,
      mode: mode
    ).normalized()
  }

  var allRoutes: [ConnectionRoute] {
    var routes = [primaryRoute]
    for route in alternateRoutes.map({ $0.normalized() }) where !route.relayURL.isEmpty {
      if !routes.contains(where: { $0.sameURL(as: route) }) {
        routes.append(route)
      }
    }
    return routes
  }

  var directRoutes: [ConnectionRoute] {
    allRoutes.filter { $0.isDirectConnection && !$0.relayURL.isEmpty }
  }

  var relayRoutes: [ConnectionRoute] {
    allRoutes.filter { !$0.isDirectConnection && !$0.relayURL.isEmpty }
  }

  var hasSmartRouteCandidates: Bool {
    !directRoutes.isEmpty && !relayRoutes.isEmpty
  }

  /// Stable non-secret key identifying this profile's Host ID and configured route URLs/pins.
  var routeSetKey: String {
    let host = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
    let routeDesc = allRoutes
      .map { "\($0.relayURL.lowercased())|\($0.tlsFingerprint)|\($0.mode?.rawValue ?? "auto")" }
      .sorted()
      .joined(separator: ";")
    let raw = "\(host)||\(routeDesc)"
    return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func applyingRoute(_ route: ConnectionRoute) -> ConnectionSettings {
    let target = route.normalized()
    guard !target.relayURL.isEmpty else { return normalized() }
    return ConnectionSettings(
      profileID: profileID,
      relayURL: target.relayURL,
      hostID: hostID,
      secret: target.secret,
      tlsFingerprint: target.tlsFingerprint,
      hostName: hostName,
      mode: target.mode,
      origin: origin,
      alternateRoutes: alternateRoutes
    ).normalized()
  }

  func removingAlternateRoute(_ route: ConnectionRoute) -> ConnectionSettings {
    let target = route.normalized()
    var next = normalized()
    next.alternateRoutes.removeAll { $0.sameURL(as: target) }
    return next.normalized()
  }

  var routeSummary: String {
    let alternates = allRoutes.dropFirst()
    guard !alternates.isEmpty else { return channelLabel }
    let hasAlternateDirect = alternates.contains(where: \.isDirectConnection)
    let hasAlternateRelay = alternates.contains(where: { !$0.isDirectConnection })
    if isDirectConnection && hasAlternateRelay { return "内网直连 · 中继可用" }
    if !isDirectConnection && hasAlternateDirect { return "中继 · 内网直连可用" }
    return "\(channelLabel) · 共 \(allRoutes.count) 条通道"
  }

  init(
    profileID: UUID = UUID(), relayURL: String, hostID: String, secret: String,
    tlsFingerprint: String, hostName: String = "", mode: ConnectionMode? = nil,
    origin: ConnectionOrigin = .manual, alternateRoutes: [ConnectionRoute] = []
  ) {
    self.profileID = profileID
    self.relayURL = relayURL
    self.hostID = hostID
    self.secret = secret
    self.tlsFingerprint = tlsFingerprint
    self.hostName = hostName
    self.mode = mode
    self.origin = origin
    self.alternateRoutes = alternateRoutes
  }

  var normalizedFingerprint: String {
    tlsFingerprint.filter { $0.isLetter || $0.isNumber }.lowercased()
  }

  var displayName: String {
    let name = hostName
      .replacingOccurrences(of: "+", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !name.isEmpty { return name }
    let host = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !host.isEmpty { return host }
    return URL(string: relayURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host
      ?? "Termbridge Mac"
  }

  var isHostedRoom: Bool {
    guard let url = URL(string: relayURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      return false
    }
    return url.scheme?.lowercased() == "wss"
      && url.path.range(of: #"^/r/[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
  }

  var validationError: String? {
    guard
      let components = URLComponents(
        string: relayURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      ["ws", "wss"].contains(components.scheme?.lowercased() ?? ""),
      components.host?.isEmpty == false
    else { return "Relay URL must start with ws:// or wss://" }
    let normalizedHost = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !normalizedHost.isEmpty,
      normalizedHost.range(of: #"^[a-zA-Z0-9._:-]{1,128}$"#, options: .regularExpression)
        == nil
    { return "Host ID contains unsupported characters" }
    if hostName.count > 128 { return "Host name is too long" }
    if !normalizedFingerprint.isEmpty && normalizedFingerprint.count != 64 {
      return "TLS fingerprint must contain 64 hexadecimal characters"
    }
    if normalizedFingerprint.unicodeScalars.contains(where: {
      !CharacterSet(charactersIn: "0123456789abcdef").contains($0)
    }) { return "TLS fingerprint is not hexadecimal" }
    return nil
  }

  func normalized() -> ConnectionSettings {
    let primary = ConnectionRoute(
      relayURL: relayURL.trimmingCharacters(in: .whitespacesAndNewlines),
      secret: secret,
      tlsFingerprint: normalizedFingerprint,
      mode: mode)
    var deduplicatedAlternates: [ConnectionRoute] = []
    for route in alternateRoutes.map({ $0.normalized() }) where !route.relayURL.isEmpty {
      if route.sameURL(as: primary) { continue }
      if let index = deduplicatedAlternates.firstIndex(where: { $0.sameURL(as: route) }) {
        deduplicatedAlternates[index] = route
      } else {
        deduplicatedAlternates.append(route)
      }
    }
    return ConnectionSettings(
      profileID: profileID,
      relayURL: primary.relayURL,
      hostID: hostID.trimmingCharacters(in: .whitespacesAndNewlines), secret: secret,
      tlsFingerprint: primary.tlsFingerprint,
      hostName: hostName.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode,
      origin: origin, alternateRoutes: deduplicatedAlternates)
  }

  func addingAlternateRoute(_ route: ConnectionRoute) -> ConnectionSettings {
    let candidate = route.normalized()
    guard !candidate.relayURL.isEmpty else { return normalized() }
    var next = normalized()
    if next.primaryRoute.sameURL(as: candidate) {
      return next
    }
    if let index = next.alternateRoutes.firstIndex(where: { $0.sameURL(as: candidate) }) {
      next.alternateRoutes[index] = candidate
    } else {
      next.alternateRoutes.append(candidate)
    }
    return next
  }

  func switchingRoute(to route: ConnectionRoute) -> ConnectionSettings {
    let target = route.normalized()
    guard !target.relayURL.isEmpty else { return normalized() }
    let current = normalized()
    guard !current.primaryRoute.sameURL(as: target) else { return current }
    var alternates = current.alternateRoutes.filter { !$0.sameURL(as: target) }
    if !current.primaryRoute.relayURL.isEmpty {
      alternates.insert(current.primaryRoute, at: 0)
    }
    return ConnectionSettings(
      profileID: current.profileID,
      relayURL: target.relayURL,
      hostID: current.hostID,
      secret: target.secret,
      tlsFingerprint: target.tlsFingerprint,
      hostName: current.hostName,
      mode: target.mode,
      origin: current.origin,
      alternateRoutes: alternates
    ).normalized()
  }

  func sharesEndpoint(with other: ConnectionSettings) -> Bool {
    relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
      .caseInsensitiveCompare(other.relayURL.trimmingCharacters(in: .whitespacesAndNewlines))
      == .orderedSame
      && secret == other.secret && normalizedFingerprint == other.normalizedFingerprint
  }

  func hasRoute(matching endpoint: ConnectionRoute) -> Bool {
    allRoutes.contains { $0.sameEndpoint(as: endpoint) }
  }

  static let defaults = ConnectionSettings(
    profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
    relayURL: "ws://127.0.0.1:7400", hostID: "", secret: "", tlsFingerprint: "")
}

struct ConnectionProfileState: Equatable {
  var profiles: [ConnectionSettings]
  var activeID: UUID?

  var active: ConnectionSettings? {
    profiles.first { $0.profileID == activeID } ?? profiles.first
  }

  func upserting(_ candidate: ConnectionSettings, select: Bool = true) -> ConnectionProfileState {
    let normalized = candidate.normalized()
    var result = profiles
    let activeIndex = result.firstIndex { $0.profileID == activeID }
    let sameID = result.firstIndex { $0.profileID == normalized.profileID }
    // Deduplicate strictly by hostID (never by name or splitting one hostID across endpoints).
    let sameHost = normalized.hostID.isEmpty ? nil : result.firstIndex {
      !$0.hostID.isEmpty && $0.hostID == normalized.hostID
    }
    let sameAnonymous = normalized.hostID.isEmpty ? result.firstIndex {
      $0.hostID.isEmpty && $0.sharesEndpoint(with: normalized)
    } : nil
    let resolvesActiveAnonymous = activeIndex.flatMap { index -> Int? in
      let active = result[index]
      return normalized.hostID.isEmpty || !active.hostID.isEmpty
        || !active.sharesEndpoint(with: normalized) ? nil : index
    }
    let index = sameID ?? sameHost ?? sameAnonymous ?? resolvesActiveAnonymous
    let stored: ConnectionSettings
    if let index {
      let existing = result[index]
      var merged = ConnectionSettings(
        profileID: existing.profileID,
        relayURL: normalized.relayURL,
        hostID: normalized.hostID,
        secret: normalized.secret,
        tlsFingerprint: normalized.tlsFingerprint,
        hostName: normalized.hostName.isEmpty ? existing.hostName : normalized.hostName,
        mode: normalized.mode,
        origin: (existing.origin == .manual || normalized.origin == .manual) ? .manual : .discovered,
        alternateRoutes: normalized.alternateRoutes
      ).normalized()
      // Preserve any previously known channel(s) on the same machine as alternate routes.
      if !existing.hostID.isEmpty && existing.hostID == normalized.hostID {
        if !existing.primaryRoute.sameURL(as: merged.primaryRoute) {
          merged = merged.addingAlternateRoute(existing.primaryRoute)
        }
        for route in existing.alternateRoutes {
          merged = merged.addingAlternateRoute(route)
        }
      }
      result[index] = merged
      // If editing a profile gave it the same hostID as another existing profile, fold that duplicate in.
      if !merged.hostID.isEmpty {
        var duplicateIndices: [Int] = []
        for (otherIndex, other) in result.enumerated()
        where otherIndex != index && other.hostID == merged.hostID {
          if other.origin == .manual { merged.origin = .manual }
          for route in other.allRoutes {
            merged = merged.addingAlternateRoute(route)
          }
          duplicateIndices.append(otherIndex)
        }
        result[index] = merged
        for duplicateIndex in duplicateIndices.reversed() {
          result.remove(at: duplicateIndex)
        }
      }
      stored = merged
    } else {
      stored = normalized
      result.append(stored)
    }
    return ConnectionProfileState(
      profiles: result, activeID: select ? stored.profileID : (activeID ?? result.first?.profileID))
  }

  func mergingHosts(
    base: ConnectionSettings, hosts: [HostInfo], selectedHostID: String?, localHostID: String? = nil
  ) -> ConnectionProfileState {
    let normalizedLocal = localHostID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let remoteHosts = hosts.filter { normalizedLocal.isEmpty || $0.hostID != normalizedLocal }
    guard !remoteHosts.isEmpty else { return self }
    let effectiveSelected: String?
    if let selectedHostID, !selectedHostID.isEmpty, selectedHostID != normalizedLocal,
       remoteHosts.contains(where: { $0.hostID == selectedHostID })
    {
      effectiveSelected = selectedHostID
    } else if base.hostID.isEmpty {
      effectiveSelected = remoteHosts.first?.hostID
    } else {
      effectiveSelected = nil
    }
    var next = self
    for host in remoteHosts {
      if let existing = next.profiles.first(where: { !$0.hostID.isEmpty && $0.hostID == host.hostID }) {
        var updated = existing
        if updated.hostName.isEmpty || updated.origin == .discovered || updated.hostName.lowercased().hasSuffix(".local") {
          updated.hostName = host.name
        }
        if updated.sharesEndpoint(with: base) {
          updated.relayURL = base.relayURL
          updated.secret = base.secret
          updated.tlsFingerprint = base.tlsFingerprint
          updated.mode = base.mode
        } else {
          updated = updated.addingAlternateRoute(base.primaryRoute)
        }
        if host.hostID == effectiveSelected && base.hostID.isEmpty && base.origin == .manual {
          updated.origin = .manual
        }
        next = next.upserting(updated, select: host.hostID == effectiveSelected)
        if host.hostID == effectiveSelected && base.hostID.isEmpty && updated.profileID != base.profileID {
          next = next.removing(base.profileID)
          next.activeID = updated.profileID
        }
      } else if host.hostID == effectiveSelected && base.hostID.isEmpty,
                next.profiles.contains(where: { $0.profileID == base.profileID })
      {
        let resolved = ConnectionSettings(
          profileID: base.profileID,
          relayURL: base.relayURL,
          hostID: host.hostID,
          secret: base.secret,
          tlsFingerprint: base.tlsFingerprint,
          hostName: host.name,
          mode: base.mode,
          origin: base.origin,
          alternateRoutes: base.alternateRoutes)
        next = next.upserting(resolved, select: true)
      } else {
        let discovered = ConnectionSettings(
          profileID: UUID(),
          relayURL: base.relayURL,
          hostID: host.hostID,
          secret: base.secret,
          tlsFingerprint: base.tlsFingerprint,
          hostName: host.name,
          mode: base.mode,
          origin: .discovered)
        next = next.upserting(discovered, select: host.hostID == effectiveSelected)
      }
    }
    return next
  }

  func selecting(_ profileID: UUID) -> ConnectionProfileState {
    profiles.contains { $0.profileID == profileID }
      ? ConnectionProfileState(profiles: profiles, activeID: profileID) : self
  }

  func removing(_ profileID: UUID) -> ConnectionProfileState {
    guard let removed = profiles.firstIndex(where: { $0.profileID == profileID }) else {
      return self
    }
    var remaining = profiles
    remaining.remove(at: removed)
    let selected = activeID == profileID
      ? (remaining.indices.contains(removed) ? remaining[removed].profileID : remaining.last?.profileID)
      : activeID
    return ConnectionProfileState(profiles: remaining, activeID: selected)
  }
}

extension Notification.Name {
  static let termbridgeSettingsDidChange = Notification.Name("termbridge.settings.changed")
  static let termbridgeDirectRouteDidBecomeAvailable = Notification.Name("termbridge.route.directBecameAvailable")
}

enum SettingsStore {
  private struct RouteMetadata: Codable {
    let relayURL: String
    let tlsFingerprint: String
    let mode: ConnectionMode?
  }

  private struct Record: Codable {
    let profileID: UUID
    let relayURL: String
    let hostID: String
    let tlsFingerprint: String
    let hostName: String
    let mode: ConnectionMode?
    let origin: ConnectionOrigin?
    let alternateRoutes: [RouteMetadata]?
  }

  private static let profilesKey = "connectionProfilesV3"
  private static let activeKey = "activeConnectionProfileV3"
  private static let legacyRelayKey = "relayURL"
  private static let legacyHostKey = "hostID"
  private static let legacyFingerprintKey = "tlsFingerprint"
  private static let legacyConfiguredKey = "configured"
  private static let keychainService = "com.termbridge.ios.connection"
  private static let legacyKeychainAccount = "relay-shared-secret"
  #if DEBUG
    private final class ProcessSecretCache: @unchecked Sendable {
      private let lock = NSLock()
      private var values: [String: String] = [:]

      func secret(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
      }

      func set(_ secret: String, for account: String) {
        lock.lock()
        defer { lock.unlock() }
        values[account] = secret
      }

      func remove(_ account: String) {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: account)
      }
    }

    // Simulator builds are commonly installed unsigned from command-line Xcode
    // builds. Their Keychain can reject SecItemAdd with errSecMissingEntitlement,
    // so retain the injected secret for this process while still preferring and
    // writing the Keychain whenever it is available.
    private static let processSecrets = ProcessSecretCache()
  #endif

  static var isConfigured: Bool { !profiles().isEmpty }
  static func load() -> ConnectionSettings { state().active ?? ConnectionSettings.defaults }
  static func profiles() -> [ConnectionSettings] { state().profiles }
  static func profile(id: UUID?) -> ConnectionSettings {
    if let id, let matched = profiles().first(where: { $0.profileID == id }) {
      return matched
    }
    return load()
  }
  static func save(_ settings: ConnectionSettings) { persist(state().upserting(settings)) }

  static func select(_ profileID: UUID) -> Bool {
    let current = state()
    let next = current.selecting(profileID)
    guard next.activeID == profileID else { return false }
    if next != current { persist(next) }
    return true
  }

  @discardableResult
  static func remove(_ profileID: UUID) -> ConnectionSettings? {
    let next = state().removing(profileID)
    persist(next)
    return next.active
  }

  static func mergeDiscoveredHosts(
    base: ConnectionSettings, hosts: [HostInfo], selectedHostID: String?
  ) {
    guard !hosts.isEmpty else { return }
    let current = state()
    let next = current.mergingHosts(base: base, hosts: hosts, selectedHostID: selectedHostID)
    if next != current { persist(next) }
  }

  @discardableResult
  static func applyDebugEnvironment() -> Bool {
    #if DEBUG
      let environment = ProcessInfo.processInfo.environment
      guard let relayURL = environment["TB_RELAY_URL"], !relayURL.isEmpty else { return false }
      let current = load()
      let candidate = ConnectionSettings(
        profileID: current.profileID == ConnectionSettings.defaults.profileID ? UUID() : current.profileID,
        relayURL: relayURL, hostID: environment["TB_HOST_ID"] ?? current.hostID,
        secret: environment["TB_SECRET"] ?? current.secret,
        tlsFingerprint: environment["TB_TLS_FINGERPRINT"] ?? current.tlsFingerprint,
        hostName: environment["TB_HOST_NAME"] ?? current.hostName)
      guard candidate.validationError == nil else { return false }
      save(candidate)
      return true
    #else
      return false
    #endif
  }

  private static func state() -> ConnectionProfileState {
    let defaults = UserDefaults.standard
    if let data = defaults.data(forKey: profilesKey),
      let records = try? JSONDecoder().decode([Record].self, from: data)
    {
      let profiles = records.map { record in
        let alternates = (record.alternateRoutes ?? []).enumerated().map { index, route in
          ConnectionRoute(
            relayURL: route.relayURL,
            secret: readSecret(account: "\(record.profileID.uuidString):route:\(index)"),
            tlsFingerprint: route.tlsFingerprint,
            mode: route.mode)
        }
        return ConnectionSettings(
          profileID: record.profileID, relayURL: record.relayURL, hostID: record.hostID,
          secret: readSecret(account: record.profileID.uuidString),
          tlsFingerprint: record.tlsFingerprint, hostName: record.hostName, mode: record.mode,
          origin: record.origin ?? .manual, alternateRoutes: alternates)
      }
      let activeID = defaults.string(forKey: activeKey).flatMap(UUID.init(uuidString:))
      return ConnectionProfileState(profiles: profiles, activeID: activeID)
    }
    guard defaults.bool(forKey: legacyConfiguredKey) else {
      return ConnectionProfileState(profiles: [], activeID: nil)
    }
    let migrated = ConnectionSettings(
      relayURL: defaults.string(forKey: legacyRelayKey) ?? ConnectionSettings.defaults.relayURL,
      hostID: defaults.string(forKey: legacyHostKey) ?? "",
      secret: readSecret(account: legacyKeychainAccount),
      tlsFingerprint: defaults.string(forKey: legacyFingerprintKey) ?? "")
    let migratedState = ConnectionProfileState(profiles: [migrated], activeID: migrated.profileID)
    persist(migratedState, notify: false)
    return migratedState
  }

  private static func persist(_ state: ConnectionProfileState, notify: Bool = true) {
    let defaults = UserDefaults.standard
    let records = state.profiles.map {
      Record(
        profileID: $0.profileID, relayURL: $0.relayURL, hostID: $0.hostID,
        tlsFingerprint: $0.normalizedFingerprint, hostName: $0.hostName, mode: $0.mode,
        origin: $0.origin,
        alternateRoutes: $0.alternateRoutes.isEmpty
          ? nil
          : $0.alternateRoutes.map {
            RouteMetadata(relayURL: $0.relayURL, tlsFingerprint: $0.normalizedFingerprint, mode: $0.mode)
          })
    }
    if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: profilesKey) }
    if let activeID = state.activeID { defaults.set(activeID.uuidString, forKey: activeKey) }
    else { defaults.removeObject(forKey: activeKey) }
    var retained = Set<String>()
    for profile in state.profiles {
      let primaryAccount = profile.profileID.uuidString
      retained.insert(primaryAccount)
      saveSecret(profile.secret, account: primaryAccount)
      for (index, route) in profile.alternateRoutes.enumerated() {
        let routeAccount = "\(primaryAccount):route:\(index)"
        retained.insert(routeAccount)
        saveSecret(route.secret, account: routeAccount)
      }
    }
    if let previous = try? keychainAccounts() {
      for account in previous where account != legacyKeychainAccount && !retained.contains(account) {
        deleteSecret(account: account)
      }
    }
    if notify { NotificationCenter.default.post(name: .termbridgeSettingsDidChange, object: nil) }
  }

  private static func readSecret(account: String) -> String {
    let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: keychainService, kSecAttrAccount: account,
      kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
    var result: CFTypeRef?
    if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data,
      let secret = String(data: data, encoding: .utf8)
    { return secret }
    #if DEBUG
      return processSecrets.secret(for: account) ?? ""
    #else
      return ""
    #endif
  }

  private static func saveSecret(_ secret: String, account: String) {
    deleteSecret(account: account)
    guard !secret.isEmpty else { return }
    #if DEBUG
      processSecrets.set(secret, for: account)
    #endif
    let value: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: keychainService, kSecAttrAccount: account,
      kSecValueData: Data(secret.utf8),
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    SecItemAdd(value as CFDictionary, nil)
  }

  private static func deleteSecret(account: String) {
    #if DEBUG
      processSecrets.remove(account)
    #endif
    SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService,
      kSecAttrAccount: account] as CFDictionary)
  }

  private static func keychainAccounts() throws -> [String] {
    let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: keychainService, kSecReturnAttributes: true,
      kSecMatchLimit: kSecMatchLimitAll]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return (result as? [[CFString: Any]])?.compactMap { $0[kSecAttrAccount] as? String } ?? []
  }
}

// Shared by the native Apple clients. Discovery never sends the connection password.
import CryptoKit

enum LANConnection {
  static func isUnicastIPv4(_ address: String) -> Bool {
    let pieces = address.split(separator: ".", omittingEmptySubsequences: false)
    guard pieces.count == 4, pieces.allSatisfy({ !$0.isEmpty && !($0.count > 1 && $0.first == "0") && $0.utf8.allSatisfy { (48...57).contains($0) } }),
      pieces.allSatisfy({ Int($0).map { (0...255).contains($0) } == true }) else { return false }
    return (1...223).contains(Int(pieces[0])!)
  }
  static func isPrivate(_ address: String) -> Bool {
    guard isUnicastIPv4(address) else { return false }
    let n = address.split(separator: ".").compactMap { Int($0) }
    return n[0] == 10 || n[0] == 127 || (n[0] == 192 && n[1] == 168)
      || (n[0] == 172 && (16...31).contains(n[1])) || (n[0] == 169 && n[1] == 254)
  }
  static func isDirectEndpoint(_ endpoint: String) -> Bool {
    guard let url = URLComponents(string: endpoint), ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
      let host = url.host, isUnicastIPv4(host), let port = url.port,
      (1024...65535).contains(port), url.user == nil, url.password == nil,
      url.query == nil, url.fragment == nil else { return false }
    return url.path.isEmpty || url.path == "/"
  }
  static func endpoint(address: String, port: String, useTLS: Bool = false) throws -> String {
    let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isUnicastIPv4(ip), let number = Int(port), (1024...65535).contains(number) else {
      throw NSError(domain: "LANConnection", code: 1, userInfo: [NSLocalizedDescriptionKey: "请输入内网 IPv4 地址和 1024–65535 范围内的端口。"])
    }
    return "\(useTLS ? "wss" : "ws")://\(ip):\(number)"
  }
  static func probe(_ endpoint: String) async throws -> String {
    guard isDirectEndpoint(endpoint), var parts = URLComponents(string: endpoint), parts.scheme == "wss" else {
      throw URLError(.badURL)
    }
    parts.scheme = "https"
    guard let url = parts.url else { throw URLError(.badURL) }
    let probe = LANCertificateProbe()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { probe.start(url, continuation: $0) }
    } onCancel: { probe.cancel() }
  }
}

private final class LANCertificateProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<String, Error>?
  private var session: URLSession?
  private var completed = false
  func start(_ url: URL, continuation: CheckedContinuation<String, Error>) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8; config.timeoutIntervalForResource = 10
    config.connectionProxyDictionary = [:]
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    var request = URLRequest(url: url); request.httpMethod = "HEAD"
    let task = session.dataTask(with: request)
    lock.lock()
    if completed {
      lock.unlock(); session.invalidateAndCancel(); continuation.resume(throwing: CancellationError()); return
    }
    self.continuation = continuation; self.session = session
    lock.unlock()
    task.resume()
  }
  func cancel() { finish(.failure(CancellationError())) }
  private func finish(_ result: Result<String, Error>) {
    lock.lock()
    guard !completed else { lock.unlock(); return }
    completed = true
    let pending = continuation, session = session
    continuation = nil; self.session = nil
    lock.unlock()
    pending?.resume(with: result)
    session?.invalidateAndCancel()
  }
  func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = certificates.first {
      let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
      // Discovery sends no HTTP request or password; authentication is a separate
      // connection pinned to this exact certificate.
      completionHandler(.cancelAuthenticationChallenge, nil)
      finish(.success(digest))
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      finish(.failure(URLError(.serverCertificateUntrusted)))
    }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    finish(.failure(error ?? URLError(.serverCertificateUntrusted)))
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil); finish(.failure(URLError(.redirectToNonExistentLocation)))
  }
}


/// Desktop login is local to the exact paired endpoint, Host and trust material.
/// It is separate from the pairing secret and never travels through Brain.
struct DesktopLoginCredentials: Codable, Equatable {
  let username: String
  let password: String
}

struct DesktopCredentialStore {
  private let settings: ConnectionSettings
  init(settings: ConnectionSettings) { self.settings = settings }
  static func account(for settings: ConnectionSettings) -> String {
    let normalized = settings.normalized()
    let scope = try! JSONEncoder().encode([normalized.relayURL, normalized.hostID, normalized.secret, normalized.tlsFingerprint])
    return SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
  }
  private var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.termbridge.ios.desktop-login",
     kSecAttrAccount as String: Self.account(for: settings)]
  }
  func load() -> DesktopLoginCredentials? {
    var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data else { return nil }
    return try? JSONDecoder().decode(DesktopLoginCredentials.self, from: data)
  }
  func save(_ credentials: DesktopLoginCredentials) throws {
    let data = try JSONEncoder().encode(credentials)
    var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var q = query; q[kSecValueData as String] = data
      q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(q as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
  func clear() { SecItemDelete(query as CFDictionary) }
}

/// Snapshot of the OS network path used to scope cached LAN reachability verdicts.
struct NetworkPathSnapshot: Equatable, Sendable {
  let signature: String
  let allowsLAN: Bool

  static let unknown = NetworkPathSnapshot(signature: "unknown", allowsLAN: true)
}

/// Immediate connection plan produced by `RouteSelectionCache` for a multi-route profile.
enum RouteConnectPlan: Equatable, Sendable {
  case single(primary: ConnectionRoute, fallback: ConnectionRoute?, backgroundProbeDirect: ConnectionRoute?)
  case race(direct: ConnectionRoute, relay: ConnectionRoute, headStart: TimeInterval)
}

/// Network-path-scoped LAN preference cache.
/// - Cellular-only paths (`allowsLAN == false`) skip LAN probing in 0ms and connect straight to Relay.
/// - Fresh verified LAN routes connect directly in 0ms, keeping Relay as a transparent pre-ready failover.
/// - Unknown Wi-Fi/Ethernet paths use a staggered Happy-Eyeballs race (350ms LAN head start).
/// - External Wi-Fi where LAN failed caches Relay with exponential backoff (45s -> 90s -> 120s) so
///   opening sessions never pays repeated probe penalties, and re-probes silently in the background.
final class RouteSelectionCache: @unchecked Sendable {
  static let shared = RouteSelectionCache()

  static let directSuccessTTL: TimeInterval = 300
  static let relayReprobeBaseTTL: TimeInterval = 45
  static let relayReprobeMaxTTL: TimeInterval = 120
  static let raceHeadStart: TimeInterval = 0.35

  private enum Verdict {
    case direct(route: ConnectionRoute, verifiedAt: Date)
    case relay(route: ConnectionRoute, checkedAt: Date, consecutiveFailures: Int)
  }

  private struct CacheKey: Hashable {
    let routeSetKey: String
    let networkSignature: String
  }

  private let lock = NSLock()
  private let now: @Sendable () -> Date
  private var entries: [CacheKey: Verdict] = [:]

  init(now: @escaping @Sendable () -> Date = Date.init) {
    self.now = now
  }

  func plan(for settings: ConnectionSettings, network: NetworkPathSnapshot) -> RouteConnectPlan {
    guard settings.hasSmartRouteCandidates,
          let direct = settings.directRoutes.first,
          let relay = settings.relayRoutes.first
    else {
      return .single(primary: settings.primaryRoute, fallback: nil, backgroundProbeDirect: nil)
    }
    guard network.allowsLAN else {
      return .single(primary: relay, fallback: nil, backgroundProbeDirect: nil)
    }

    let key = CacheKey(routeSetKey: settings.routeSetKey, networkSignature: network.signature)
    let currentTime = now()
    let cached = lock.withLock { entries[key] }

    if let cached {
      switch cached {
      case .direct(let route, let verifiedAt):
        if settings.allRoutes.contains(where: { $0.sameEndpoint(as: route) }),
           currentTime.timeIntervalSince(verifiedAt) <= Self.directSuccessTTL {
          return .single(primary: route, fallback: relay, backgroundProbeDirect: nil)
        }
      case .relay(let route, let checkedAt, let failures):
        if settings.allRoutes.contains(where: { $0.sameEndpoint(as: route) }) {
          let exponent = Double(max(0, min(failures - 1, 2)))
          let backoff = min(Self.relayReprobeMaxTTL, Self.relayReprobeBaseTTL * pow(2.0, exponent))
          let elapsed = currentTime.timeIntervalSince(checkedAt)
          if elapsed < backoff {
            return .single(primary: route, fallback: nil, backgroundProbeDirect: nil)
          }
          // Backoff expired: connect straight to Relay with 0ms delay and refresh LAN in background.
          return .single(primary: route, fallback: nil, backgroundProbeDirect: direct)
        }
      }
    }

    return .race(direct: direct, relay: relay, headStart: Self.raceHeadStart)
  }

  func preferredCachedRoute(for settings: ConnectionSettings, network: NetworkPathSnapshot) -> ConnectionRoute? {
    guard settings.hasSmartRouteCandidates else { return nil }
    if !network.allowsLAN { return settings.relayRoutes.first }
    let key = CacheKey(routeSetKey: settings.routeSetKey, networkSignature: network.signature)
    let currentTime = now()
    let cached = lock.withLock { entries[key] }
    guard let cached else { return nil }
    switch cached {
    case .direct(let route, let verifiedAt):
      guard settings.allRoutes.contains(where: { $0.sameEndpoint(as: route) }),
            currentTime.timeIntervalSince(verifiedAt) <= Self.directSuccessTTL else { return nil }
      return route
    case .relay(let route, _, _):
      guard settings.allRoutes.contains(where: { $0.sameEndpoint(as: route) }) else { return nil }
      return route
    }
  }

  func shouldBackgroundProbe(
    for settings: ConnectionSettings,
    network: NetworkPathSnapshot,
    force: Bool = false
  ) -> ConnectionRoute? {
    guard settings.hasSmartRouteCandidates,
          network.allowsLAN,
          let direct = settings.directRoutes.first
    else { return nil }
    let key = CacheKey(routeSetKey: settings.routeSetKey, networkSignature: network.signature)
    let currentTime = now()
    let cached = lock.withLock { entries[key] }
    if let cached {
      switch cached {
      case .direct(_, let verifiedAt):
        if !force && currentTime.timeIntervalSince(verifiedAt) <= Self.directSuccessTTL * 0.5 {
          return nil
        }
      case .relay(_, let checkedAt, let failures):
        if !force {
          let exponent = Double(max(0, min(failures - 1, 2)))
          let backoff = min(Self.relayReprobeMaxTTL, Self.relayReprobeBaseTTL * pow(2.0, exponent))
          if currentTime.timeIntervalSince(checkedAt) < backoff { return nil }
        }
      }
    }
    return direct
  }

  @discardableResult
  func recordDirectSuccess(
    for settings: ConnectionSettings,
    route: ConnectionRoute,
    network: NetworkPathSnapshot
  ) -> Bool {
    guard settings.hasSmartRouteCandidates, network.allowsLAN else { return false }
    let key = CacheKey(routeSetKey: settings.routeSetKey, networkSignature: network.signature)
    let currentTime = now()
    return lock.withLock {
      let wasDirect: Bool
      if case .direct(let prev, let prevTime) = entries[key],
         prev.sameEndpoint(as: route),
         currentTime.timeIntervalSince(prevTime) <= Self.directSuccessTTL {
        wasDirect = true
      } else {
        wasDirect = false
      }
      entries[key] = .direct(route: route.normalized(), verifiedAt: currentTime)
      return !wasDirect
    }
  }

  func recordDirectFailure(
    for settings: ConnectionSettings,
    fallbackRelay: ConnectionRoute,
    network: NetworkPathSnapshot
  ) {
    guard settings.hasSmartRouteCandidates else { return }
    let key = CacheKey(routeSetKey: settings.routeSetKey, networkSignature: network.signature)
    let currentTime = now()
    lock.withLock {
      let nextFailures: Int
      if case .relay(_, _, let prev) = entries[key] {
        nextFailures = min(prev + 1, 8)
      } else {
        nextFailures = 1
      }
      entries[key] = .relay(route: fallbackRelay.normalized(), checkedAt: currentTime, consecutiveFailures: nextFailures)
    }
  }

  func invalidateForNetworkChange(newSignature: String) {
    lock.withLock {
      entries = entries.filter { $0.key.networkSignature == newSignature }
    }
  }

  func reset() {
    lock.withLock { entries.removeAll() }
  }
}
