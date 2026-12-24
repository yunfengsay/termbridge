import XCTest
@testable import Termbridge

final class LANConnectionTests: XCTestCase {
  func testDirectEndpointsUseWSAndPreserveExplicitLegacyTLS() throws {
    XCTAssertEqual(try LANConnection.endpoint(address: "192.168.1.20", port: "7400"), "ws://192.168.1.20:7400")
    XCTAssertEqual(try LANConnection.endpoint(address: "30.20.30.40", port: "7400"), "ws://30.20.30.40:7400")
    XCTAssertEqual(try LANConnection.endpoint(address: "30.20.30.40", port: "7400", useTLS: true), "wss://30.20.30.40:7400")
    XCTAssertTrue(LANConnection.isDirectEndpoint("ws://30.20.30.40:7400"))
    XCTAssertTrue(LANConnection.isDirectEndpoint("wss://30.20.30.40:7400"))
    XCTAssertFalse(LANConnection.isDirectEndpoint("ws://30.20.30.40:7400/r/room"))
    for value in ["0.0.0.0", "224.0.0.1", "255.255.255.255", "010.0.0.1", "192.168.1.256", "mac.local", "10.1.2.3/path"] {
      XCTAssertThrowsError(try LANConnection.endpoint(address: value, port: "7400"))
    }
    XCTAssertThrowsError(try LANConnection.endpoint(address: "10.1.2.3", port: "80"))
  }
  func testPlainLANDoesNotStartCertificateDiscovery() async {
    do {
      _ = try await LANConnection.probe("ws://127.0.0.1:7400")
      XCTFail("WS must not be probed as HTTPS")
    } catch { XCTAssertEqual((error as? URLError)?.code, .badURL) }
  }
  func testLANAndRemoteConnectionsToSameMacMergeIntoSingleHostWithAlternateRoutes() {
    let remote = ConnectionSettings(relayURL: "wss://relay.example", hostID: "same-mac", secret: "remote", tlsFingerprint: "", mode: .relay)
    let lan = ConnectionSettings(relayURL: "wss://192.168.1.20:7400", hostID: "same-mac", secret: "local", tlsFingerprint: String(repeating: "a", count: 64), mode: .direct)
    let state = ConnectionProfileState(profiles: [], activeID: nil).upserting(remote).upserting(lan)
    XCTAssertEqual(state.profiles.count, 1)
    XCTAssertEqual(state.active?.relayURL, lan.relayURL)
    XCTAssertEqual(state.active?.alternateRoutes.count, 1)
    XCTAssertEqual(state.active?.alternateRoutes.first?.relayURL, remote.relayURL)
    XCTAssertEqual(state.active?.routeSummary, "内网直连 · 中继可用")
  }
  func testDesktopPasswordsAreBoundToHostEndpointAndTrustButNotDisplayName() {
    let base = ConnectionSettings(relayURL: "wss://192.168.1.20:7400", hostID: "mac-one", secret: "pairing", tlsFingerprint: String(repeating: "a", count: 64))
    let key = DesktopCredentialStore.account(for: base)
    var renamed = base; renamed.hostName = "New display name"; renamed.profileID = UUID()
    XCTAssertEqual(key, DesktopCredentialStore.account(for: renamed))
    var host = base; host.hostID = "mac-two"
    var endpoint = base; endpoint.relayURL = "wss://relay.example"
    var secret = base; secret.secret = "rotated"
    var certificate = base; certificate.tlsFingerprint = String(repeating: "b", count: 64)
    for changed in [host, endpoint, secret, certificate] {
      XCTAssertNotEqual(key, DesktopCredentialStore.account(for: changed))
    }
  }

  func testCertificateProbeAgainstExplicitLocalFixture() async throws {
    guard let endpoint = ProcessInfo.processInfo.environment["TB_TEST_LAN_ENDPOINT"],
      let expected = ProcessInfo.processInfo.environment["TB_TEST_LAN_PIN"] else { throw XCTSkip("Explicit local TLS fixture only") }
    let pin = try await LANConnection.probe(endpoint)
    XCTAssertEqual(pin, expected)
  }

  func testSmartRouteCacheSkipsLANOnCellularAndPrefersCachedDirectOnHomeWiFi() {
    final class TestClock: @unchecked Sendable {
      var now = Date(timeIntervalSince1970: 1_000)
    }
    let clock = TestClock()
    let cache = RouteSelectionCache(now: { clock.now })
    let remote = ConnectionSettings(relayURL: "wss://relay.example/r/" + String(repeating: "a", count: 64), hostID: "mac-1", secret: "remote", tlsFingerprint: "", mode: .relay)
    let lan = ConnectionSettings(relayURL: "ws://192.168.1.50:8001", hostID: "mac-1", secret: "local", tlsFingerprint: "", mode: .direct)
    let merged = ConnectionProfileState(profiles: [], activeID: nil).upserting(lan).upserting(remote).active!
    XCTAssertTrue(merged.hasSmartRouteCandidates)
    XCTAssertEqual(merged.primaryRoute.relayURL, remote.relayURL)
    XCTAssertEqual(merged.directRoutes.first?.relayURL, lan.relayURL)

    let cellular = NetworkPathSnapshot(signature: "satisfied|cellular:pdp_ip0|lan:false", allowsLAN: false)
    let homeWifi = NetworkPathSnapshot(signature: "satisfied|wifi:en0|lan:true", allowsLAN: true)
    let cafeWifi = NetworkPathSnapshot(signature: "satisfied|wifi:en0:cafe|lan:true", allowsLAN: true)

    // 1. On cellular, 0ms straight to Relay (never races LAN).
    if case .single(let primary, let fallback, let bg) = cache.plan(for: merged, network: cellular) {
      XCTAssertEqual(primary.relayURL, remote.relayURL)
      XCTAssertNil(fallback)
      XCTAssertNil(bg)
    } else {
      XCTFail("Expected .single(relay) on cellular")
    }

    // 2. First connect on unknown Wi-Fi races LAN with 350ms head start.
    if case .race(let direct, let relay, let headStart) = cache.plan(for: merged, network: homeWifi) {
      XCTAssertEqual(direct.relayURL, lan.relayURL)
      XCTAssertEqual(relay.relayURL, remote.relayURL)
      XCTAssertEqual(headStart, RouteSelectionCache.raceHeadStart, accuracy: 0.001)
    } else {
      XCTFail("Expected .race on unknown Wi-Fi")
    }

    // 3. After LAN succeeds, subsequent connects on same Wi-Fi go straight to LAN with Relay failover.
    XCTAssertTrue(cache.recordDirectSuccess(for: merged, route: merged.directRoutes[0], network: homeWifi))
    XCTAssertFalse(cache.recordDirectSuccess(for: merged, route: merged.directRoutes[0], network: homeWifi))
    if case .single(let primary, let fallback, let bg) = cache.plan(for: merged, network: homeWifi) {
      XCTAssertEqual(primary.relayURL, lan.relayURL)
      XCTAssertEqual(fallback?.relayURL, remote.relayURL)
      XCTAssertNil(bg)
    } else {
      XCTFail("Expected cached .single(direct, fallback: relay)")
    }

    // 4. Switching network invalidates old Wi-Fi cache and races cleanly on new Wi-Fi.
    cache.invalidateForNetworkChange(newSignature: cafeWifi.signature)
    if case .race = cache.plan(for: merged, network: cafeWifi) {
      // expected
    } else {
      XCTFail("Expected .race after switching Wi-Fi")
    }

    // 5. After LAN fails on cafe Wi-Fi, caches Relay for 45s (0ms, no background probe), then re-probes asynchronously.
    cache.recordDirectFailure(for: merged, fallbackRelay: merged.relayRoutes[0], network: cafeWifi)
    clock.now = clock.now.addingTimeInterval(10)
    if case .single(let primary, let fallback, let bg) = cache.plan(for: merged, network: cafeWifi) {
      XCTAssertEqual(primary.relayURL, remote.relayURL)
      XCTAssertNil(fallback)
      XCTAssertNil(bg)
    } else {
      XCTFail("Expected cached .single(relay) during backoff")
    }

    clock.now = clock.now.addingTimeInterval(40) // total 50s > 45s base TTL
    if case .single(let primary, let fallback, let bg) = cache.plan(for: merged, network: cafeWifi) {
      XCTAssertEqual(primary.relayURL, remote.relayURL)
      XCTAssertNil(fallback)
      XCTAssertEqual(bg?.relayURL, lan.relayURL)
    } else {
      XCTFail("Expected .single(relay, backgroundProbeDirect: lan) after backoff expires")
    }
  }

  func testSessionFileChunkParsesPreviewMetadataAndDefaults() {
    let previewMsg = ControlMessage(fields: [
      "t": .string("session_file_result"),
      "name": .string("launch-live-late.png"),
      "size": .int(120_000),
      "version": .string("v1:preview:1600"),
      "offset": .int(0),
      "data": .binary(Data(repeating: 0xff, count: 120_000)),
      "eof": .bool(true),
      "isPreview": .bool(true),
      "originalSize": .int(5_400_000),
    ])
    let chunk = SessionFileChunk(message: previewMsg)
    XCTAssertNotNil(chunk)
    XCTAssertEqual(chunk?.isPreview, true)
    XCTAssertEqual(chunk?.originalSize, 5_400_000)

    let legacyMsg = ControlMessage(fields: [
      "t": .string("session_file_result"),
      "name": .string("notes.txt"),
      "size": .int(5),
      "version": .string("v1"),
      "offset": .int(0),
      "data": .binary(Data("hello".utf8)),
      "eof": .bool(true),
    ])
    let legacy = SessionFileChunk(message: legacyMsg)
    XCTAssertNotNil(legacy)
    XCTAssertEqual(legacy?.isPreview, false)
    XCTAssertEqual(legacy?.originalSize, 5)
  }
}
