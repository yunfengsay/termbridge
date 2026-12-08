import Foundation
import XCTest
@testable import Termbridge

final class PhaseP2Tests: XCTestCase {
  func testArtifactTargetParsingClassificationAndTruncation() {
    let swiftTarget = ArtifactTarget.parse("ios/Termbridge/Views/SessionListView.swift:42:5-68:10")
    XCTAssertEqual(swiftTarget?.path, "ios/Termbridge/Views/SessionListView.swift")
    XCTAssertEqual(swiftTarget?.line, 42)
    XCTAssertEqual(swiftTarget?.endLine, 68)
    XCTAssertEqual(swiftTarget?.lineBadge, "L42-68")
    XCTAssertEqual(swiftTarget?.kind, .code)

    let hashTarget = ArtifactTarget.parse("docs/plan.md#L12-L20")
    XCTAssertEqual(hashTarget?.path, "docs/plan.md")
    XCTAssertEqual(hashTarget?.line, 12)
    XCTAssertEqual(hashTarget?.endLine, 20)
    XCTAssertEqual(hashTarget?.kind, .markdown)

    XCTAssertEqual(ArtifactTarget.parse("diagram.svg")?.kind, .svg)
    XCTAssertEqual(ArtifactTarget.parse("report.html")?.kind, .html)
    XCTAssertEqual(ArtifactTarget.parse("spec.pdf")?.kind, .pdf)
    XCTAssertEqual(ArtifactTarget.parse("shot.png")?.kind, .image)
    XCTAssertEqual(ArtifactTarget.parse("demo.mp4")?.kind, .video)
    XCTAssertEqual(ArtifactTarget.parse("clip.m4a")?.kind, .audio)
    XCTAssertEqual(ArtifactTarget.parse("archive.zip")?.kind, .binary)

    // Large text file triggers truncation flag cleanly; binary NUL bytes return nil
    let largeText = Data(repeating: UInt8(ascii: "a"), count: ArtifactPreviewLimits.maxTextDisplayBytes + 512)
    let decoded = ArtifactTarget.decodeTextPreview(data: largeText)
    XCTAssertEqual(decoded?.truncated, true)
    XCTAssertEqual(decoded?.text.count, ArtifactPreviewLimits.maxTextDisplayBytes)

    let binary = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01])
    XCTAssertNil(ArtifactTarget.decodeTextPreview(data: binary))
  }

  func testRemoteBrowserPolicyInterceptionAndLoopbackRewriteRoundTrip() throws {
    XCTAssertTrue(RemoteBrowserPolicy.shouldIntercept(URL(string: "http://localhost:3000/app")!))
    XCTAssertTrue(RemoteBrowserPolicy.shouldIntercept(URL(string: "http://127.0.0.1:8080")!))
    XCTAssertTrue(RemoteBrowserPolicy.shouldIntercept(URL(string: "http://192.168.0.144:18080")!))
    XCTAssertTrue(RemoteBrowserPolicy.shouldIntercept(URL(string: "http://devbox.local:5173")!))
    XCTAssertFalse(RemoteBrowserPolicy.shouldIntercept(URL(string: "https://github.com/yunfengsay/termbridge")!))

    XCTAssertEqual(
      RemoteBrowserPolicy.normalizeEntryURL("0.0.0.0:3000/docs")?.absoluteString,
      "http://127.0.0.1:3000/docs"
    )

    let localhost = URL(string: "http://localhost:5173/dashboard?tab=1")!
    let rewrittenLocalhost = RemoteBrowserPolicy.toWebViewProxyableURL(localhost)
    XCTAssertEqual(rewrittenLocalhost.host, "host.loopback.localhost")
    XCTAssertEqual(RemoteBrowserPolicy.toDisplayURL(rewrittenLocalhost), localhost)

    let ipv4Loopback = URL(string: "http://127.0.1.5:8000/api")!
    let rewrittenIPv4 = RemoteBrowserPolicy.toWebViewProxyableURL(ipv4Loopback)
    XCTAssertEqual(rewrittenIPv4.host, "127-0-1-5.loopback.localhost")
    let unwrapped = try XCTUnwrap(RemoteBrowserPolicy.unwrapLoopbackProxyHost(rewrittenIPv4.host!))
    XCTAssertEqual(unwrapped.upstreamHost, "127.0.1.5")
    XCTAssertEqual(RemoteBrowserPolicy.toDisplayURL(rewrittenIPv4), ipv4Loopback)

    let ipv6Loopback = URL(string: "http://[::1]:3000/")!
    let rewrittenIPv6 = RemoteBrowserPolicy.toWebViewProxyableURL(ipv6Loopback)
    XCTAssertEqual(rewrittenIPv6.host, "ip6.loopback.localhost")
    XCTAssertEqual(RemoteBrowserPolicy.unwrapLoopbackProxyHost("ip6.loopback.localhost")?.upstreamHost, "::1")
  }

  func testRemoteDesktopQualityTierAndTelemetryParsing() {
    XCTAssertEqual(RemoteDesktopQualityTier.resolve(15), .dataSaver)
    XCTAssertEqual(RemoteDesktopQualityTier.resolve(30), .balanced)
    XCTAssertEqual(RemoteDesktopQualityTier.resolve(60), .ultraSmooth)
    XCTAssertEqual(RemoteDesktopQualityTier.resolve(999), .ultraSmooth)

    let telemetry = RemoteDesktopTelemetry.parse(
      status: "已连接 · HEVC · 60 FPS · 320 KB/s",
      codec: "hevc",
      isVideo: true,
      width: 2560,
      height: 1440
    )
    XCTAssertEqual(telemetry.codecLabel, "HEVC")
    XCTAssertEqual(telemetry.resolutionText, "2560×1440")
    XCTAssertEqual(telemetry.fpsText, "60 FPS")
    XCTAssertEqual(telemetry.throughputText, "320 KB/s")
    XCTAssertEqual(telemetry.compactReadout, "HEVC 硬解 · 2560×1440 · 60 FPS · 320 KB/s")

    XCTAssertEqual(RemoteDesktopQualityPreset.resolve(rawPreset: "sharp"), .sharp)
    XCTAssertEqual(RemoteDesktopQualityPreset.resolve(rawPreset: nil, fallbackFPS: 15), .saver)
    XCTAssertEqual(RemoteDesktopQualityPreset.sharp.fps, 30)

    XCTAssertTrue(RemoteDesktopReconnectPolicy.shouldAutoReconnect(reason: "Desktop capture stopped", attempt: 0))
    XCTAssertFalse(RemoteDesktopReconnectPolicy.shouldAutoReconnect(reason: "Desktop capture stopped", attempt: 5))
    XCTAssertFalse(RemoteDesktopReconnectPolicy.shouldAutoReconnect(reason: "Screen Recording permission required", attempt: 0))
    XCTAssertEqual(RemoteDesktopReconnectPolicy.delaySeconds(forAttempt: 0), 1.0)
    XCTAssertEqual(RemoteDesktopReconnectPolicy.delaySeconds(forAttempt: 3), 8.0)
  }

  func testPhoneActionRequestStrictAllowlistAndDurableLedger() throws {
    let base: [String: MessagePackValue] = [
      "actionId": .string("act-1"),
      "requestId": .string("req-1"),
      "callId": .string("call-1"),
      "toolResultId": .string("tr-1"),
    ]

    // Accepts valid calendar.list within 31-day window
    var cal = base
    cal["action"] = .string("calendar.list")
    cal["startsAt"] = .string("2026-12-07T00:00:00Z")
    cal["endsAt"] = .string("2026-12-08T00:00:00Z")
    let calReq = try IOSPhoneActionRequest(fields: cal)
    XCTAssertEqual(calReq.action, "calendar.list")

    // Accepts photo.count with screenshots, rejects camera-only provenance
    var photoOK = base
    photoOK["action"] = .string("photo.count")
    photoOK["startsAt"] = .string("2026-12-07T00:00:00Z")
    photoOK["endsAt"] = .string("2026-12-08T00:00:00Z")
    photoOK["collection"] = .string("screenshots")
    XCTAssertNoThrow(try IOSPhoneActionRequest(fields: photoOK))

    var photoCamera = photoOK
    photoCamera["collection"] = .string("camera")
    XCTAssertThrowsError(try IOSPhoneActionRequest(fields: photoCamera))

    // Rejects unsupported Android-only actions (alarm.create, screen.capture, photo.fetch)
    for unsupported in ["alarm.create", "screen.capture", "photo.fetch", "photo.edit"] {
      var bad = base
      bad["action"] = .string(unsupported)
      XCTAssertThrowsError(try IOSPhoneActionRequest(fields: bad))
    }

    // Durable ledger round-trip
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("termbridge-ledger-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let ledgerURL = dir.appendingPathComponent("scope.msgpack")

    let ledger = try PhoneActionLedger(url: ledgerURL)
    try ledger.save(["state": .string("completed"), "createdAt": .int(1_765_000_000_000)], id: "act-1")
    let reloaded = try PhoneActionLedger(url: ledgerURL)
    XCTAssertEqual(reloaded.record("act-1")?["state"]?.stringValue, "completed")
    XCTAssertEqual(reloaded.record("act-1")?["createdAt"]?.intValue, 1_765_000_000_000)
  }

  func testAgentBrandDetectionAndOfficialVectorPaths() {
    XCTAssertEqual(
      AgentBrand.detect(agent: "claude", statusApp: nil, command: "zsh", name: nil),
      .claude
    )
    XCTAssertEqual(
      AgentBrand.detect(agent: nil, statusApp: nil, command: "herdr", name: "清理磁盘 · codex"),
      .codex
    )
    XCTAssertEqual(
      AgentBrand.detect(agent: nil, statusApp: nil, command: "herdr", name: "实时流模型 · agy"),
      .antigravity
    )
    XCTAssertEqual(
      AgentBrand.detect(agent: "antigravity", statusApp: nil, command: "agy", name: nil),
      .antigravity
    )
    XCTAssertEqual(
      AgentBrand.detect(agent: "shell", statusApp: nil, command: "zsh", name: "My Shell"),
      .shell
    )

    let targetRect = CGRect(x: 0, y: 0, width: 24, height: 24)
    let claudePath = AgentBrandPaths.cgPath(
      from: AgentBrandPaths.claudePathData,
      viewport: AgentBrandPaths.claudeViewport,
      in: targetRect
    )
    XCTAssertFalse(claudePath.isEmpty)
    XCTAssertTrue(claudePath.boundingBoxOfPath.width > 12)

    let codexPath = AgentBrandPaths.cgPath(
      from: AgentBrandPaths.codexPathData,
      viewport: AgentBrandPaths.codexViewport,
      in: targetRect
    )
    XCTAssertFalse(codexPath.isEmpty)
    XCTAssertTrue(codexPath.boundingBoxOfPath.width > 18)
  }
}
