import Foundation
import Security

/// The Mac uses its own Keychain item; it never reads the mobile app's settings.
struct MacConnectionStore {
    let service: String
    init(service: String = "dev.termbridge.controlcenter.connections") { self.service = service }

    struct Record: Codable {
        let id: UUID
        let name: String
        let relay: String
        let host: String
        let secret: String
        let fingerprint: String
        let mode: ConnectionMode?
        let origin: ConnectionOrigin?
        let routes: [ConnectionRoute]?
        init(_ settings: ConnectionSettings) {
            let normalized = settings.normalized()
            id = normalized.profileID; name = normalized.hostName; relay = normalized.relayURL
            host = normalized.hostID; secret = normalized.secret; fingerprint = normalized.tlsFingerprint
            mode = normalized.mode; origin = normalized.origin
            routes = normalized.alternateRoutes.isEmpty ? nil : normalized.alternateRoutes
        }
        var settings: ConnectionSettings {
            ConnectionSettings(profileID: id, relayURL: relay, hostID: host, secret: secret,
                               tlsFingerprint: fingerprint, hostName: name, mode: mode,
                               origin: origin ?? .manual, alternateRoutes: routes ?? []).normalized()
        }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "profiles"]
    }
    func load() throws -> [ConnectionSettings] {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = value as? Data else { throw failure(status) }
        return try JSONDecoder().decode([Record].self, from: data).map(\.settings)
    }
    func save(_ profiles: [ConnectionSettings]) throws {
        let data = try JSONEncoder().encode(profiles.map(Record.init))
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw failure(added) }
        } else if status != errSecSuccess { throw failure(status) }
    }
    private func failure(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey:
            "Unable to access saved connections in Keychain (\(status))."])
    }

    /// Only import the CLI's documented transport fields, never Host voice credentials.
    static func cliProfile(data: Data?, environment: [String: String]) -> ConnectionSettings? {
        try? decodeCLIProfile(data: data, environment: environment)
    }

    enum CLIImportError: LocalizedError {
        case missingFile, unreadableFile, malformedFile, missingRelay, invalidConnection(String)
        var errorDescription: String? {
            switch self {
            case .missingFile: return "未找到本机 TB 配置。若 CLI 使用了自定义位置，请点击「选择配置文件」。"
            case .unreadableFile: return "无法读取 TB 配置文件，请检查文件权限或重新选择文件。"
            case .malformedFile: return "TB 配置文件格式不正确，需要包含连接配置的 JSON 文件。"
            case .missingRelay: return "未找到 TB 连接配置，请选择配置文件或粘贴配对码。"
            case .invalidConnection(let reason): return "TB 连接配置无效：\(reason)"
            }
        }
    }

    static func loadCLIProfile(from url: URL, environment: [String: String]) throws -> ConnectionSettings {
        let data: Data?
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard environment["RELAY_URL"]?.isEmpty == false else { throw CLIImportError.missingFile }
            data = nil
        } catch { throw CLIImportError.unreadableFile }
        return try decodeCLIProfile(data: data, environment: environment)
    }

    /// Preserve Host-owned settings, and never turn an unreadable config into an empty one.
    static func saveCLIProfile(_ profile: ConnectionSettings, to url: URL) throws {
        let candidate = profile.normalized()
        if let error = candidate.validationError { throw CLIImportError.invalidConnection(error) }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw CLIInstallationError(message: "CLI 配置是符号链接，请直接修改其目标文件。")
        }
        let previous: Data? = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        var settings: [String: Any] = [:]
        if let previous {
            guard let object = try JSONSerialization.jsonObject(with: previous) as? [String: Any] else {
                throw CLIImportError.malformedFile
            }
            settings = object
        }
        settings["middle"] = candidate.relayURL
        settings["secret"] = candidate.secret
        settings["tlsPin"] = candidate.normalizedFingerprint.isEmpty ? nil : candidate.normalizedFingerprint
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func privateFile(_ data: Data, at path: URL) throws {
            guard fm.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CLIInstallationError(message: "无法保存 CLI 配置，请检查文件权限。")
            }
        }
        if let previous {
            try privateFile(previous, at: url.appendingPathExtension("termbridge-" + UUID().uuidString + ".bak"))
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".tb-settings-" + UUID().uuidString)
        try privateFile(data, at: temporary)
        defer { try? fm.removeItem(at: temporary) }
        let current = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        guard current == previous else { throw CLIInstallationError(message: "CLI 配置刚被其他程序修改，请重新同步。") }
        guard rename(temporary.path, url.path) == 0 else { throw CLIInstallationError(message: "无法更新 CLI 配置，请检查文件权限。") }
    }

    static func decodeCLIProfile(data: Data?, environment: [String: String]) throws -> ConnectionSettings {
        struct CLI: Decodable { let middle: String?; let secret: String?; let tlsPin: String? }
        let cli: CLI?
        do { cli = try data.map { try JSONDecoder().decode(CLI.self, from: $0) } }
        catch { throw CLIImportError.malformedFile }
        func nonempty(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }
        guard cli != nil || nonempty(environment["RELAY_URL"]) != nil else { throw CLIImportError.missingRelay }
        let address = (nonempty(environment["RELAY_URL"]) ?? nonempty(cli?.middle) ?? "ws://localhost:7400")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let relay: String
        if address.lowercased().hasPrefix("ws://") || address.lowercased().hasPrefix("wss://") { relay = address }
        else { relay = "ws://" + address + (address.range(of: #":\d+$"#, options: .regularExpression) == nil ? ":8001" : "") }
        let profile = ConnectionSettings(relayURL: relay, hostID: "", secret: nonempty(environment["TB_SECRET"]) ?? cli?.secret ?? "",
            tlsFingerprint: nonempty(environment["TB_TLS_PIN"]) ?? cli?.tlsPin ?? "", hostName: "TB Relay").normalized()
        if let error = profile.validationError { throw CLIImportError.invalidConnection(error) }
        return profile
    }
}

/// A connection is identified strictly by stable Host ID, never by display name.
/// Same-host entries across multiple channels (e.g., Relay + LAN) fold into one
/// machine entry carrying alternate routes; the local machine is never listed as remote.
enum MacConnectionCatalog {
    static func isLocalHost(_ hostID: String, localHostID: String?) -> Bool {
        guard let local = localHostID?.trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty else {
            return false
        }
        return hostID.trimmingCharacters(in: .whitespacesAndNewlines) == local
    }

    static func tabTitle(_ profile: ConnectionSettings, in profiles: [ConnectionSettings]) -> String {
        let matches = profiles.filter { $0.displayName == profile.displayName }
        guard matches.count > 1 else { return profile.displayName }
        let hostID = profile.hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostID.isEmpty {
            let suffix = hostID.count <= 8 ? hostID : String(hostID.suffix(6))
            let sameSuffix = matches.filter {
                let other = $0.hostID.trimmingCharacters(in: .whitespacesAndNewlines)
                return (other.count <= 8 ? other : String(other.suffix(6))) == suffix
            }
            return "\(profile.displayName) (\(sameSuffix.count > 1 ? hostID : suffix))"
        }
        guard let index = matches.firstIndex(where: { $0.id == profile.id }) else { return profile.displayName }
        return "\(profile.displayName) · \(profile.channelLabel) \(index + 1)"
    }

    static func terminalKey(profileID: UUID?, sessionID: String) -> String {
        "\(profileID?.uuidString ?? "local"):\(sessionID)"
    }

    /// Removes any profile pointing to this Mac's own Host ID and merges duplicate
    /// profiles that share the same non-empty Host ID into a single multi-route entry.
    static func sanitizing(_ state: ConnectionProfileState, localHostID: String?) -> ConnectionProfileState {
        var result: [ConnectionSettings] = []
        var remappedIDs: [UUID: UUID] = [:]
        var removedLocalIDs = Set<UUID>()

        for raw in state.profiles {
            let profile = raw.normalized()
            if isLocalHost(profile.hostID, localHostID: localHostID) {
                removedLocalIDs.insert(profile.id)
                continue
            }
            if !profile.hostID.isEmpty,
               let existingIndex = result.firstIndex(where: { $0.hostID == profile.hostID })
            {
                var merged = result[existingIndex]
                // Prefer keeping the currently active profile or a manually paired profile as primary route.
                let preferIncomingAsPrimary =
                    (profile.id == state.activeID && merged.id != state.activeID)
                    || (merged.origin == .discovered && profile.origin == .manual && merged.id != state.activeID)
                if preferIncomingAsPrimary {
                    let oldPrimary = merged.primaryRoute
                    let oldAlternates = merged.alternateRoutes
                    let oldName = merged.hostName
                    var updated = ConnectionSettings(
                        profileID: merged.id,
                        relayURL: profile.relayURL,
                        hostID: merged.hostID,
                        secret: profile.secret,
                        tlsFingerprint: profile.tlsFingerprint,
                        hostName: preferredDisplayName(primary: profile.hostName, fallback: oldName),
                        mode: profile.mode,
                        origin: (merged.origin == .manual || profile.origin == .manual) ? .manual : .discovered,
                        alternateRoutes: profile.alternateRoutes
                    ).normalized()
                    updated = updated.addingAlternateRoute(oldPrimary)
                    for route in oldAlternates { updated = updated.addingAlternateRoute(route) }
                    merged = updated
                } else {
                    if profile.origin == .manual { merged.origin = .manual }
                    merged.hostName = preferredDisplayName(primary: merged.hostName, fallback: profile.hostName)
                    for route in profile.allRoutes {
                        merged = merged.addingAlternateRoute(route)
                    }
                }
                result[existingIndex] = merged.normalized()
                remappedIDs[profile.id] = merged.id
            } else {
                result.append(profile)
            }
        }

        let nextActive: UUID?
        if let activeID = state.activeID {
            if removedLocalIDs.contains(activeID) {
                nextActive = nil
            } else if let mapped = remappedIDs[activeID] {
                nextActive = mapped
            } else if result.contains(where: { $0.id == activeID }) {
                nextActive = activeID
            } else {
                nextActive = nil
            }
        } else {
            nextActive = nil
        }
        return ConnectionProfileState(profiles: result, activeID: nextActive)
    }

    static func merging(_ state: ConnectionProfileState, base: ConnectionSettings,
                        hosts: [HostInfo], selectedHostID: String,
                        localHostID: String? = nil) -> ConnectionProfileState {
        let sanitized = sanitizing(state, localHostID: localHostID)
        let remoteHosts = hosts.filter { !isLocalHost($0.hostID, localHostID: localHostID) }
        guard !remoteHosts.isEmpty else { return sanitized }

        let effectiveSelected: String
        if !selectedHostID.isEmpty, !isLocalHost(selectedHostID, localHostID: localHostID),
           remoteHosts.contains(where: { $0.hostID == selectedHostID })
        {
            effectiveSelected = selectedHostID
        } else if base.hostID.isEmpty, let firstRemote = remoteHosts.first {
            effectiveSelected = firstRemote.hostID
        } else {
            effectiveSelected = ""
        }

        var profiles = sanitized.profiles
        var selected = sanitized.activeID
        let normalizedBase = base.normalized()

        for host in remoteHosts {
            let sameHost = profiles.firstIndex { !$0.hostID.isEmpty && $0.hostID == host.hostID }
            let resolvesBase = (host.hostID == effectiveSelected && normalizedBase.hostID.isEmpty)
                ? profiles.firstIndex { $0.id == normalizedBase.id }
                : nil

            if let index = sameHost {
                var existing = profiles[index]
                let keepCustomName = existing.origin == .manual
                    && !existing.hostID.isEmpty
                    && !existing.hostName.isEmpty
                    && !existing.hostName.lowercased().hasSuffix(".local")
                let nextName = keepCustomName ? existing.hostName : host.name
                let nextOrigin: ConnectionOrigin =
                    (existing.origin == .manual || (host.hostID == effectiveSelected && normalizedBase.hostID.isEmpty && normalizedBase.origin == .manual))
                    ? .manual : .discovered

                if existing.sharesEndpoint(with: normalizedBase) {
                    existing = ConnectionSettings(
                        profileID: existing.id,
                        relayURL: normalizedBase.relayURL,
                        hostID: host.hostID,
                        secret: normalizedBase.secret,
                        tlsFingerprint: normalizedBase.tlsFingerprint,
                        hostName: nextName,
                        mode: normalizedBase.mode,
                        origin: nextOrigin,
                        alternateRoutes: existing.alternateRoutes
                    ).normalized()
                } else {
                    existing.hostName = nextName
                    existing.origin = nextOrigin
                    existing = existing.addingAlternateRoute(normalizedBase.primaryRoute)
                }
                profiles[index] = existing
                if host.hostID == effectiveSelected {
                    selected = existing.id
                    if normalizedBase.hostID.isEmpty && existing.id != normalizedBase.id {
                        profiles.removeAll { $0.id == normalizedBase.id }
                    }
                }
            } else if let index = resolvesBase {
                let existing = profiles[index]
                let resolved = ConnectionSettings(
                    profileID: existing.id,
                    relayURL: normalizedBase.relayURL,
                    hostID: host.hostID,
                    secret: normalizedBase.secret,
                    tlsFingerprint: normalizedBase.tlsFingerprint,
                    hostName: host.name,
                    mode: normalizedBase.mode,
                    origin: existing.origin,
                    alternateRoutes: existing.alternateRoutes
                ).normalized()
                profiles[index] = resolved
                selected = resolved.id
            } else {
                let discovered = ConnectionSettings(
                    profileID: UUID(),
                    relayURL: normalizedBase.relayURL,
                    hostID: host.hostID,
                    secret: normalizedBase.secret,
                    tlsFingerprint: normalizedBase.tlsFingerprint,
                    hostName: host.name,
                    mode: normalizedBase.mode,
                    origin: .discovered
                ).normalized()
                profiles.append(discovered)
                if host.hostID == effectiveSelected {
                    selected = discovered.id
                }
            }
        }
        return sanitizing(ConnectionProfileState(profiles: profiles, activeID: selected), localHostID: localHostID)
    }

    private static func preferredDisplayName(primary: String, fallback: String) -> String {
        let p = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return f }
        if p.lowercased().hasSuffix(".local"), !f.isEmpty, !f.lowercased().hasSuffix(".local") {
            return f
        }
        return p
    }
}
