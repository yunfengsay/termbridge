import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import TermBridgeControlCenter

final class MacQuotaStoreTests: XCTestCase {
    func testReadsGeminiAndCodexQuotasAndPersistsDeduplicatedHistory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tb-quota-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let termbridgeDir = root.appendingPathComponent(".termbridge", isDirectory: true)
        let codexDayDir = root.appendingPathComponent(".codex/sessions/2026/12/26", isDirectory: true)
        try FileManager.default.createDirectory(at: termbridgeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexDayDir, withIntermediateDirectories: true)

        let agyURL = termbridgeDir.appendingPathComponent("agy-quota.json")
        let historyURL = termbridgeDir.appendingPathComponent("quota-history.jsonl")
        let rolloutURL = codexDayDir.appendingPathComponent("rollout-2026-12-26T04-30-00-01a268e2-cccd-7f91-8704-b9be3793563e.jsonl")

        let now = Date(timeIntervalSince1970: 1_798_260_000)
        try """
        {
          "updated_at": "2026-12-26T04:34:25Z",
          "plan_tier": "Google AI Ultra",
          "model": "Gemini Carbon (High)",
          "quota": {
            "gemini-5h": { "remaining_fraction": 0.7618, "reset_time": "2026-12-26T09:14:18Z", "reset_in_seconds": 16792 },
            "gemini-weekly": { "remaining_fraction": 0.8285, "reset_time": "2026-12-27T03:39:51Z", "reset_in_seconds": 83125 }
          }
        }
        """.write(to: agyURL, atomically: true, encoding: .utf8)

        let codexEvent = """
        {"timestamp":"2026-12-26T04:34:02.926Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":12000000,"cached_input_tokens":11400000,"output_tokens":450000,"total_tokens":12450000}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":4.0,"window_minutes":10080,"resets_at":1798863160},"secondary":{"used_percent":12.0,"window_minutes":300,"resets_at":1798276000}}}}
        """
        try (codexEvent + "\n").write(to: rolloutURL, atomically: true, encoding: .utf8)

        let store = MacQuotaStore(homeDirectory: root, recordHistory: true)
        let first = store.refresh(now: now, force: true)

        XCTAssertTrue(first.hasAnyData)
        XCTAssertEqual(first.gemini?.compactModelLabel, "Carbon (High)")
        XCTAssertEqual(first.gemini?.fiveHour?.roundedRemaining, 76)
        XCTAssertEqual(first.gemini?.weekly?.roundedRemaining, 83)
        XCTAssertEqual(first.codex?.fiveHour?.roundedRemaining, 88)
        XCTAssertEqual(first.codex?.weekly?.roundedRemaining, 96)
        XCTAssertEqual(first.codex?.recent7dOutputTokens, 450_000)
        XCTAssertEqual(first.codex?.recent7dTotalTokens, 12_450_000)
        XCTAssertEqual(first.history.count, 1)

        // Identical refresh a minute later must deduplicate rather than spam history.
        let second = store.refresh(now: now.addingTimeInterval(60), force: true)
        XCTAssertEqual(second.history.count, 1)

        // A >= 0.5% quota shift records a second snapshot to quota-history.jsonl with 0600 mode.
        try """
        {
          "updated_at": "2026-12-26T04:40:00Z",
          "plan_tier": "Google AI Ultra",
          "model": "Gemini Carbon (High)",
          "quota": {
            "gemini-5h": { "remaining_fraction": 0.7200, "reset_time": "2026-12-26T09:14:18Z" },
            "gemini-weekly": { "remaining_fraction": 0.8200, "reset_time": "2026-12-27T03:39:51Z" }
          }
        }
        """.write(to: agyURL, atomically: true, encoding: .utf8)

        let third = store.refresh(now: now.addingTimeInterval(360), force: true)
        XCTAssertEqual(third.gemini?.fiveHour?.roundedRemaining, 72)
        XCTAssertEqual(third.history.count, 2)
        XCTAssertEqual(MacQuotaStore.readHistoryEntries(from: historyURL).count, 2)

        let attrs = try FileManager.default.attributesOfItem(atPath: historyURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)
    }

    @MainActor
    func testRenderDesktopGroupingQuotaAndModeSwitch() async throws {
        guard let outDir = ProcessInfo.processInfo.environment["TB_MACOS_DESKTOP_QA_DIR"] else {
            throw XCTSkip("Set TB_MACOS_DESKTOP_QA_DIR to render Desktop QA snapshots")
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let home = FileManager.default.homeDirectoryForCurrentUser
        let realContext = home.appendingPathComponent(".termbridge/context.json")
        let realProjects = home.appendingPathComponent(".termbridge/projects.json")
        let quotaStore = MacQuotaStore(homeDirectory: home, recordHistory: false)
        let model = ControlCenterModel(
            contextURL: realContext,
            projectsURL: realProjects,
            quotaStore: quotaStore,
            profiles: [],
            startServices: false
        )
        model.refreshQuotaNow()
        try await Task.sleep(nanoseconds: 250_000_000)

        func saveView(_ nsView: NSView, size: NSSize, appearance: NSAppearance.Name, fileName: String) throws {
            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.appearance = NSAppearance(named: appearance)
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.contentView = nsView
            nsView.frame = NSRect(origin: .zero, size: size)
            nsView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.18))
            nsView.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(nsView.bitmapImageRepForCachingDisplay(in: nsView.bounds))
            nsView.cacheDisplay(in: nsView.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: outURL.appendingPathComponent(fileName))
        }

        // 1 & 2. Menu Bar ControlCenterView (Light & Dark) with real user Projects + Quota strip
        let ccLight = NSHostingView(rootView: ControlCenterView(model: model, usesTranslucentBackdrop: false))
        try saveView(ccLight, size: NSSize(width: 410, height: 600), appearance: .aqua, fileName: "control-center-grouped-quota-light.png")

        let ccDark = NSHostingView(rootView: ControlCenterView(model: model, usesTranslucentBackdrop: false))
        try saveView(ccDark, size: NSSize(width: 410, height: 600), appearance: .darkAqua, fileName: "control-center-grouped-quota-dark.png")

        // 3. Anchored Quota Popover Detail
        let popoverHost = NSHostingView(rootView: MacQuotaPopoverView(state: model.quotaState, onRefresh: {}))
        try saveView(popoverHost, size: NSSize(width: 320, height: 290), appearance: .aqua, fileName: "quota-popover-detail.png")

        // 4 & 5. SessionNavigator with Projects sidebar + Quota strip + Chat/Terminal bottom-right switch
        let navigator = SessionNavigatorController(model: model)
        defer { navigator.close() }
        let sampleCodex = model.agents.first(where: { $0.agent == "codex" })
            ?? AgentRecord(
                sessionId: "herdr:w36:pD",
                source: "herdr",
                name: "ui-redesign",
                workspace: "TermBridge",
                paneId: "w36:pD",
                agent: "codex",
                status: "done",
                preview: "已完成 UI 重构与线上验收",
                lastSeenAt: Date().timeIntervalSince1970 * 1000,
                statusChangedAt: Date().timeIntervalSince1970 * 1000,
                present: true,
                cwd: "/Users/yunfeng/code/indie-portfolio"
            )
        let dummyChat = ConnectionSettings(relayURL: "ws://127.0.0.1:1", hostID: "qa-local", secret: "", tlsFingerprint: "")
        let session = TerminalSessionController(
            agent: sampleCodex,
            launch: nil,
            chatConnection: dummyChat,
            preference: .chat
        )
        let key = SessionNavigatorController.key(session)
        navigator.expect(key: key, profileID: nil, agent: sampleCodex)
        navigator.insert(session)

        // 4 & 5. SessionNavigatorSidebar at narrow 260pt width + SessionNavigator full window
        let sidebarHost = NSHostingView(rootView: SessionNavigatorSidebar(state: navigator.state))
        try saveView(sidebarHost, size: NSSize(width: 260, height: 620), appearance: .aqua, fileName: "navigator-sidebar-260-light.png")

        if let navWin = navigator.window, let contentView = navWin.contentView {
            navWin.appearance = NSAppearance(named: .aqua)
            navWin.orderBack(nil)
            contentView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))
            contentView.layoutSubtreeIfNeeded()
            let repChat = try XCTUnwrap(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
            contentView.cacheDisplay(in: contentView.bounds, to: repChat)
            try XCTUnwrap(repChat.representation(using: .png, properties: [:]))
                .write(to: outURL.appendingPathComponent("navigator-grouped-chat-switch.png"))

            // Switch to Terminal mode and capture symmetrical bottom-right 对话 button
            session.selectChat(false)
            contentView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            contentView.layoutSubtreeIfNeeded()
            let repTerm = try XCTUnwrap(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
            contentView.cacheDisplay(in: contentView.bounds, to: repTerm)
            try XCTUnwrap(repTerm.representation(using: .png, properties: [:]))
                .write(to: outURL.appendingPathComponent("navigator-grouped-terminal-switch.png"))
        }
    }
}
