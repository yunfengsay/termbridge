import XCTest
import Security
@testable import TermBridgeControlCenter

final class MacConnectionTests: XCTestCase {
    @MainActor func testSavingAnOfflineProfileDoesNotDependOnHandshakeOrChangeActiveConnection() async throws {
        guard ProcessInfo.processInfo.environment["TB_MACOS_TEST_KEYCHAIN"] == "1" else { throw XCTSkip("Explicit test Keychain") }
        let service = "dev.termbridge.test.offline." + UUID().uuidString, store = MacConnectionStore(service: service)
        defer { SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = ControlCenterModel(contextURL: root, profiles: [], startServices: false, connectionStore: store)
        defer { model.disconnectTerminals() }
        let profile = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "", secret: "2468", tlsFingerprint: "", mode: .direct)
        let saved = try model.saveProfile(profile, connect: false)
        XCTAssertEqual(saved, profile); XCTAssertNil(model.activeProfileID)
        do { _ = try await MacConnectionTest.run(saved, discoverCertificate: false); XCTFail("Closed port must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("建立 WebSocket 连接")) }
        XCTAssertEqual(try store.load(), [profile]); XCTAssertEqual(model.profiles, [profile])
    }
    func testCLIImportMatchesCLIDefaultAndAddressNormalization() throws {
        XCTAssertEqual(MacConnectionStore.cliProfile(data: Data("{}".utf8), environment: [:])?.relayURL, "ws://localhost:7400")
        let cli = Data(#"{"middle":"  WSS://example.test/room  ","secret":"test-only"}"#.utf8)
        XCTAssertEqual(MacConnectionStore.cliProfile(data: cli, environment: [:])?.relayURL, "WSS://example.test/room")
        XCTAssertEqual(MacConnectionStore.cliProfile(data: cli, environment: ["RELAY_URL": "", "TB_SECRET": ""])?.secret, "test-only")
    }

    func testCLIImportReportsMissingMalformedAndInvalidFilesSeparately() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try MacConnectionStore.loadCLIProfile(from: missing, environment: [:])) {
            guard case MacConnectionStore.CLIImportError.missingFile = $0 else { return XCTFail("Expected missing file") }
        }
        XCTAssertThrowsError(try MacConnectionStore.decodeCLIProfile(data: Data("not json".utf8), environment: [:])) {
            guard case MacConnectionStore.CLIImportError.malformedFile = $0 else { return XCTFail("Expected malformed file") }
        }
        XCTAssertThrowsError(try MacConnectionStore.decodeCLIProfile(data: Data(#"{"middle":"invalid address"}"#.utf8), environment: [:])) {
            guard case MacConnectionStore.CLIImportError.invalidConnection = $0 else { return XCTFail("Expected invalid connection") }
        }
        let env = ["RELAY_URL": "wss://override.example.test", "TB_SECRET": "test-only"]
        XCTAssertEqual(try MacConnectionStore.loadCLIProfile(from: missing, environment: env).secret, "test-only")
    }

    private func profile(_ host: String = "", relay: String = "ws://localhost:7400") -> ConnectionSettings {
        ConnectionSettings(relayURL: relay, hostID: host, secret: "test-only", tlsFingerprint: "", hostName: "")
    }

    func testDiscoveryResolvesSelectedHostWithoutLosingEarlierRosterItems() {
        let base = profile()
        let state = ConnectionProfileState(profiles: [base], activeID: base.id)
        let hosts = [HostInfo(hostID: "first", name: "Mac mini"), HostInfo(hostID: "second", name: "Mac mini")]
        let result = MacConnectionCatalog.merging(state, base: base, hosts: hosts, selectedHostID: "second")
        XCTAssertEqual(Set(result.profiles.map(\.hostID)), Set(["first", "second"]))
        XCTAssertEqual(result.active?.hostID, "second")
        XCTAssertEqual(result.activeID, base.id)
        let repeated = MacConnectionCatalog.merging(result, base: result.active!, hosts: hosts.reversed(), selectedHostID: "second")
        XCTAssertEqual(repeated, result)
    }

    func testSameHostAcrossDifferentSourcesMergesIntoSingleEntryWithAlternateRoutes() throws {
        let lan = ConnectionSettings(relayURL: "ws://192.168.0.108:7400", hostID: "ub", secret: "lan-secret", tlsFingerprint: "", hostName: "ub", mode: .direct, origin: .manual)
        let relay = ConnectionSettings(relayURL: "wss://example.test/room", hostID: "ub", secret: "relay-secret", tlsFingerprint: "", hostName: "ub.local", mode: .relay, origin: .manual)
        let state = ConnectionProfileState(profiles: [lan, relay], activeID: relay.id)
        let result = MacConnectionCatalog.merging(state, base: relay,
            hosts: [HostInfo(hostID: "ub", name: "ub")], selectedHostID: "ub", localHostID: "mac-local")
        XCTAssertEqual(result.profiles.count, 1)
        let merged = try XCTUnwrap(result.profiles.first)
        XCTAssertEqual(merged.hostID, "ub")
        XCTAssertEqual(merged.hostName, "ub")
        XCTAssertEqual(merged.allRoutes.count, 2)
        XCTAssertEqual(merged.routeSummary, "中继 · 内网直连可用")
        let switched = merged.switchingRoute(to: try XCTUnwrap(merged.alternateRoutes.first))
        XCTAssertTrue(switched.isDirectConnection)
        XCTAssertEqual(switched.relayURL, "ws://192.168.0.108:7400")
        XCTAssertEqual(switched.routeSummary, "内网直连 · 中继可用")
        // Verify multi-route + origin survive Keychain JSON round-trip.
        let data = try JSONEncoder().encode([MacConnectionStore.Record(switched)])
        let restored = try XCTUnwrap(JSONDecoder().decode([MacConnectionStore.Record].self, from: data).first?.settings)
        XCTAssertEqual(restored, switched)
    }

    func testLocalHostIsExcludedFromDiscoveryAndSanitizedOutOfSavedProfiles() throws {
        let localID = "mac-self-1234"
        let selfProfile = ConnectionSettings(relayURL: "wss://relay.example", hostID: localID, secret: "s", tlsFingerprint: "", hostName: "U-VGDG2WNW-580.local", mode: .relay)
        let remoteProfile = ConnectionSettings(relayURL: "wss://relay.example", hostID: "ub", secret: "s", tlsFingerprint: "", hostName: "ub", mode: .relay)

        // Pre-existing saved self profile is stripped on sanitize and active selection returns to local (nil).
        let sanitized = MacConnectionCatalog.sanitizing(
            ConnectionProfileState(profiles: [selfProfile, remoteProfile], activeID: selfProfile.id),
            localHostID: localID)
        XCTAssertEqual(sanitized.profiles.map(\.hostID), ["ub"])
        XCTAssertNil(sanitized.activeID)

        // Discovering both self and ub on an anonymous relay ignores self and binds to ub.
        let base = ConnectionSettings(relayURL: "wss://relay.example", hostID: "", secret: "s", tlsFingerprint: "", hostName: "TB Relay", mode: .relay, origin: .manual)
        let discovered = MacConnectionCatalog.merging(
            ConnectionProfileState(profiles: [base], activeID: base.id),
            base: base,
            hosts: [
                HostInfo(hostID: localID, name: "U-VGDG2WNW-0500"),
                HostInfo(hostID: "ub", name: "ub"),
                HostInfo(hostID: "mac-office", name: "Office Mac"),
            ],
            selectedHostID: localID,
            localHostID: localID)
        XCTAssertEqual(Set(discovered.profiles.map(\.hostID)), Set(["ub", "mac-office"]))
        XCTAssertFalse(discovered.profiles.contains { $0.hostID == localID })
        XCTAssertEqual(discovered.active?.hostID, "ub")
        // Primary resolved entry stays manual; extra discovered sibling is tagged discovered.
        XCTAssertEqual(discovered.profiles.first(where: { $0.hostID == "ub" })?.origin, .manual)
        XCTAssertEqual(discovered.profiles.first(where: { $0.hostID == "mac-office" })?.origin, .discovered)
    }

    func testDeduplicatesByHostIDNotByNameAndDisambiguatesDistinctHostsWithSameName() {
        let a = ConnectionSettings(relayURL: "wss://relay.example", hostID: "mac-aaaa1111", secret: "s", tlsFingerprint: "", hostName: "Mac mini")
        let b = ConnectionSettings(relayURL: "wss://relay.example", hostID: "mac-bbbb2222", secret: "s", tlsFingerprint: "", hostName: "Mac mini")
        let titleA = MacConnectionCatalog.tabTitle(a, in: [a, b])
        let titleB = MacConnectionCatalog.tabTitle(b, in: [a, b])
        XCTAssertNotEqual(titleA, titleB)
        XCTAssertTrue(titleA.contains("aa1111"))
        XCTAssertTrue(titleB.contains("bb2222"))

        // Same hostID with two different names (LocalHostName vs ComputerName) folds into one entry with clean name.
        let oldName = ConnectionSettings(relayURL: "wss://relay.example", hostID: "mac-remote", secret: "s", tlsFingerprint: "", hostName: "U-VGDG2WNW-580.local")
        let newName = ConnectionSettings(relayURL: "ws://192.168.0.99:7400", hostID: "mac-remote", secret: "lan", tlsFingerprint: "", hostName: "U-VGDG2WNW-0500", mode: .direct)
        let folded = MacConnectionCatalog.sanitizing(ConnectionProfileState(profiles: [oldName, newName], activeID: oldName.id), localHostID: "mac-self")
        XCTAssertEqual(folded.profiles.count, 1)
        XCTAssertEqual(folded.profiles.first?.hostName, "U-VGDG2WNW-0500")
        XCTAssertEqual(folded.profiles.first?.allRoutes.count, 2)
    }

    @MainActor func testDeleteGuardProtectsLastAndOnlyReachableConnections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = ConnectionSettings(relayURL: "wss://relay.example", hostID: "ub", secret: "s", tlsFingerprint: "", hostName: "ub", mode: .relay, origin: .manual)
        let second = ConnectionSettings(relayURL: "wss://relay.example", hostID: "stale-dead", secret: "s", tlsFingerprint: "", hostName: "Old Mac", mode: .relay, origin: .discovered)
        let model = ControlCenterModel(
            contextURL: root,
            profiles: [first, second],
            startServices: false,
            localHostIDProvider: { "mac-local-self" })
        defer { model.disconnectTerminals() }

        // Saving self hostID is blocked.
        let selfAttempt = ConnectionSettings(relayURL: "wss://relay.example", hostID: "mac-local-self", secret: "s", tlsFingerprint: "", hostName: "Self")
        XCTAssertThrowsError(try model.saveProfile(selfAttempt, connect: false))

        // Deleting discovered second profile while first is manual is safe; deleting only manual/reachable first is guarded.
        XCTAssertEqual(model.removalRisk(for: second.id), .safe)
        XCTAssertEqual(model.removalRisk(for: first.id), .lastManualConnection)
        model.markProfileReachable(first.id, reachable: true)
        XCTAssertEqual(model.removalRisk(for: first.id), .lastReachableConnection)
        XCTAssertThrowsError(try model.removeProfile(first.id)) { error in
            guard case ControlCenterModel.RemovalError.lastUsableConnection(.lastReachableConnection) = error else {
                return XCTFail("Expected lastReachableConnection guard, got \(error)")
            }
        }

        // With only 1 profile left, deleting it is guarded as lastConnection.
        let singleModel = ControlCenterModel(
            contextURL: root,
            profiles: [first],
            startServices: false,
            localHostIDProvider: { "mac-local-self" })
        defer { singleModel.disconnectTerminals() }
        XCTAssertEqual(singleModel.removalRisk(for: first.id), .lastConnection)
        XCTAssertThrowsError(try singleModel.removeProfile(first.id)) { error in
            guard case ControlCenterModel.RemovalError.lastUsableConnection(.lastConnection) = error else {
                return XCTFail("Expected lastConnection guard, got \(error)")
            }
        }
    }

    @MainActor func testTargetHostUnavailableDetectionAndComputerNameHasNoLocalSuffix() {
        XCTAssertTrue(ConnectionFailure.isTargetHostUnavailable("host not found"))
        XCTAssertTrue(ConnectionFailure.isTargetHostUnavailable("no host online"))
        XCTAssertTrue(ConnectionFailure.isTargetHostUnavailable(ConnectionFailure.description("host not found")))
        XCTAssertFalse(ConnectionFailure.isTargetHostUnavailable("authentication failed"))
        XCTAssertFalse(MachineIdentity.computerName.isEmpty)
        XCTAssertFalse(MachineIdentity.computerName.lowercased().hasSuffix(".local"))
    }

    @MainActor func testRealRelayEndToEndExcludesLocalHostMergesChannelsRecoversDeadIDAndGuardsDelete() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["TB_MACOS_TEST_KEYCHAIN"] == "1",
              let relayA = env["TB_MACOS_TEST_LIVE_RELAY_A"],
              let relayB = env["TB_MACOS_TEST_LIVE_RELAY_B"] else {
            throw XCTSkip("Set TB_MACOS_TEST_KEYCHAIN=1 and TB_MACOS_TEST_LIVE_RELAY_A/B for live relay E2E acceptance")
        }
        let localID = try TerminalLaunch.localHostId()
        XCTAssertFalse(localID.isEmpty)
        let service = "dev.termbridge.test.e2e." + UUID().uuidString
        let store = MacConnectionStore(service: service)
        let savedDefault = UserDefaults.standard.string(forKey: "activeMacConnection")
        defer {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
            if let savedDefault { UserDefaults.standard.set(savedDefault, forKey: "activeMacConnection") }
            else { UserDefaults.standard.removeObject(forKey: "activeMacConnection") }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tb-e2e-" + UUID().uuidString)
        let dead = ConnectionSettings(
            relayURL: relayA, hostID: "vanished-dead-id-999", secret: "e2e-secret",
            tlsFingerprint: "", hostName: "Dead Host", mode: .relay, origin: .manual)
        try store.save([dead])
        let model = ControlCenterModel(
            contextURL: root,
            profiles: [dead],
            startServices: true,
            connectionStore: store,
            loadLocalAgents: { [] })
        defer { model.disconnectTerminals() }

        func until(_ timeout: TimeInterval = 12, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !predicate() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(predicate(), "Timed out waiting for live relay state (state=\(model.state), profiles=\(model.profiles))")
        }

        // 1. Dead bound Host ID surfaces one-click recovery state.
        model.selectProfile(dead.id)
        try await until {
            if case .error(let msg) = model.state {
                return model.canClearHostIDAndRediscover && msg.contains("目标 Host 不在线")
            }
            return false
        }

        // 2. One-click clear & rediscover skips this Mac's real ~/.termbridge/host-id and binds to remote "ub".
        _ = try model.clearActiveHostIDAndRediscover()
        try await until {
            model.state == .ready && model.activeProfile?.hostID == "ub"
        }
        XCTAssertEqual(model.profiles.map(\.hostID), ["ub"])
        XCTAssertFalse(model.profiles.contains { $0.hostID == localID })
        XCTAssertFalse(model.canClearHostIDAndRediscover)

        // 3. MacConnectionTest with empty hostID also skips local Mac and verifies "ub".
        let probeCandidate = ConnectionSettings(
            relayURL: relayA, hostID: "", secret: "e2e-secret",
            tlsFingerprint: "", hostName: "", mode: .relay)
        let verified = try await MacConnectionTest.run(
            probeCandidate, discoverCertificate: false, excludeHostID: localID)
        XCTAssertEqual(verified.hostID, "ub")

        // 4. Adding/discovering the same "ub" over LAN Relay B merges into ONE entry with 2 channels.
        let lanProfile = ConnectionSettings(
            relayURL: relayB, hostID: "ub", secret: "e2e-secret",
            tlsFingerprint: "", hostName: "ub", mode: .direct, origin: .manual)
        let merged = try model.saveProfile(lanProfile, connect: true)
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertEqual(merged.hostID, "ub")
        XCTAssertEqual(merged.allRoutes.count, 2)
        XCTAssertEqual(merged.routeSummary, "内网直连 · 中继可用")
        let switched = try model.switchProfileRoute(merged.id, to: try XCTUnwrap(merged.alternateRoutes.first))
        XCTAssertEqual(switched.routeSummary, "中继 · 内网直连可用")

        // 5. Deleting the last remaining usable connection is blocked by the guard.
        XCTAssertEqual(model.removalRisk(for: merged.id), .lastConnection)
        XCTAssertThrowsError(try model.removeProfile(merged.id)) { error in
            guard case ControlCenterModel.RemovalError.lastUsableConnection(.lastConnection) = error else {
                return XCTFail("Expected lastConnection guard, got \(error)")
            }
        }
        XCTAssertEqual(model.profiles.count, 1)
    }

    func testKeychainPersistsEditsWithoutTouchingOtherConnections() throws {
        guard ProcessInfo.processInfo.environment["TB_MACOS_TEST_KEYCHAIN"] == "1" else {
            throw XCTSkip("Enable explicit Mac Keychain acceptance")
        }
        let service = "dev.termbridge.test.connections." + UUID().uuidString
        let store = MacConnectionStore(service: service)
        defer { SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary) }
        let first = profile("first"), second = profile("second")
        try store.save([first, second])
        XCTAssertEqual(try store.load(), [first, second])
        var edited = second; edited.hostName = "Office Mac"
        try store.save([first, edited])
        XCTAssertEqual(try store.load(), [first, edited])
        try store.save([edited])
        XCTAssertEqual(try store.load(), [edited])
    }

    func testRecordRoundTripAndCLIImportOnlyUsesTransportSettings() throws {
        let original = profile("mini")
        let data = try JSONEncoder().encode([MacConnectionStore.Record(original)])
        XCTAssertEqual(try JSONDecoder().decode([MacConnectionStore.Record].self, from: data).first?.settings, original)
        let cli = Data(#"{"middle":"example.test:9000","secret":"test-only","voice":{"unexpected":"ignored"}}"#.utf8)
        let imported = MacConnectionStore.cliProfile(data: cli, environment: [:])
        XCTAssertEqual(imported?.relayURL, "ws://example.test:9000")
        XCTAssertEqual(imported?.secret, "test-only")
        XCTAssertEqual(MacConnectionStore.cliProfile(data: cli, environment: ["RELAY_URL": "wss://override.test"])?.relayURL, "wss://override.test")
        XCTAssertNil(MacConnectionStore.cliProfile(data: Data(#"{"middle":"invalid address"}"#.utf8), environment: [:]))
    }
}
