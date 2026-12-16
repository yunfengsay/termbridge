import AppKit
import SwiftUI
import XCTest
@testable import TermBridgeControlCenter

final class SessionQuickSearchTests: XCTestCase {
    private func makeAgent(
        id: String,
        name: String,
        workspace: String? = nil,
        paneId: String? = nil,
        agent: String? = "agy",
        status: String = "idle",
        preview: String? = nil,
        statusChangedAt: TimeInterval = 1_000
    ) -> AgentRecord {
        AgentRecord(
            sessionId: id,
            source: "herdr",
            name: name,
            workspace: workspace,
            paneId: paneId,
            agent: agent,
            status: status,
            preview: preview,
            lastSeenAt: 2_000,
            statusChangedAt: statusChangedAt,
            present: true
        )
    }

    func testTitlePriorityBeatsRepeatedHerdrContentMatches() {
        let titleHit = makeAgent(
            id: "herdr:w1:p1",
            name: "Colab资源申请方案C",
            workspace: "TermBridge",
            paneId: "w1:p1",
            status: "done"
        )
        let contentHit = makeAgent(
            id: "herdr:w1:p2",
            name: "日常杂项",
            workspace: "Notes",
            paneId: "w1:p2",
            status: "working"
        )
        let repeated = Array(repeating: "Colab 方案C 评估对比 Colab 方案C", count: 12).joined(separator: "\n")
        let index = SessionQuickSearchIndex(
            agents: [contentHit, titleHit],
            herdrContents: [contentHit.sessionId: repeated]
        )

        let matches = index.search("Colab")
        XCTAssertEqual(matches.map(\.id), [titleHit.sessionId, contentHit.sessionId])
        XCTAssertEqual(matches[0].primaryField, .title)
        XCTAssertNil(matches[0].snippet, "Title-only match should not show a redundant subtitle snippet")
        XCTAssertEqual(matches[1].primaryField, .herdrContent)
        XCTAssertNotNil(matches[1].snippet, "Herdr content match must show matched excerpt")
        XCTAssertFalse(matches[1].snippetHighlights.isEmpty)
    }

    func testBM25RanksRelevantHerdrContentAndStripsANSIAndBoxChrome() {
        let noise = makeAgent(id: "herdr:w2:p1", name: "日志监控", workspace: "Ops", paneId: "w2:p1")
        let target = makeAgent(id: "herdr:w2:p2", name: "视觉验收", workspace: "Canvas", paneId: "w2:p2")
        let longNoise = Array(repeating: "INFO heartbeat ok status=200 latency=12ms", count: 80).joined(separator: "\n")
            + "\nGate 2B noted once in passing"
        let focusedContent = """
        \u{001B}[38;5;8m──────────────────────────\u{001B}[0m
        • 偶发碰撞、邻域同名复读及低序列置信度均被 Gate 2B/2C 干净拦截，零垃圾弹窗。
        • Gate 2B 阈值验证通过。
        """

        let index = SessionQuickSearchIndex(
            agents: [noise, target],
            herdrContents: [
                noise.sessionId: longNoise,
                target.sessionId: focusedContent,
            ]
        )

        let matches = index.search("Gate 2B 拦截")
        XCTAssertEqual(matches.first?.id, target.sessionId)
        XCTAssertEqual(matches.first?.primaryField, .herdrContent)
        let snippet = try! XCTUnwrap(matches.first?.snippet)
        XCTAssertTrue(snippet.contains("Gate 2B"))
        XCTAssertFalse(snippet.contains("\u{001B}"), "ANSI escapes must be stripped from snippets")
        XCTAssertFalse(snippet.contains("────"), "Box drawing borders must be stripped from snippets")
    }

    func testCJKBigramCamelCaseFuzzyAndPaneIDQueries() {
        let glass = makeAgent(id: "herdr:w38:p3", name: "Review macOS 玻璃体验", workspace: "产品设计", paneId: "w38:p3", agent: "codex")
        let tb = makeAgent(id: "herdr:w2S:p1", name: "TermBridge", workspace: "TermBridge", paneId: "w2S:p1", agent: "agy")
        let other = makeAgent(id: "herdr:w36:p4", name: "推文发布与防抖调优", workspace: "TermBridge", paneId: "w36:p4")

        let index = SessionQuickSearchIndex(
            agents: [glass, tb, other],
            herdrContents: [
                tb.sessionId: "Implemented OSC7577_TOKEN and SessionNavigatorController quick search",
            ]
        )

        // CJK bigram match
        XCTAssertEqual(index.search("玻璃体验").first?.id, glass.sessionId)
        // Fuzzy title abbreviation
        XCTAssertEqual(index.search("tb").first?.id, tb.sessionId)
        // Pane ID lookup
        XCTAssertEqual(index.search("w38:p3").first?.id, glass.sessionId)
        // CamelCase / identifier inside Herdr content
        XCTAssertEqual(index.search("osc7577").first?.id, tb.sessionId)
        XCTAssertEqual(index.search("navigator").first?.id, tb.sessionId)
    }

    @MainActor
    func testQuickSearchStateArrowNavigationWrapsAndResetsOnQueryChange() {
        let agents = [
            makeAgent(id: "herdr:w1:p1", name: "Alpha", workspace: "W"),
            makeAgent(id: "herdr:w1:p2", name: "Beta", workspace: "W"),
            makeAgent(id: "herdr:w1:p3", name: "Gamma", workspace: "W"),
        ]
        let state = SessionQuickSearchState()
        state.reload(agents: agents, herdrContents: [:], hostTitle: "本机", resetQuery: true)

        XCTAssertEqual(state.results.count, 3)
        XCTAssertEqual(state.selectedID, "herdr:w1:p1")

        state.moveSelection(by: 1)
        XCTAssertEqual(state.selectedID, "herdr:w1:p2")

        state.moveSelection(by: 1)
        XCTAssertEqual(state.selectedID, "herdr:w1:p3")

        // Wraps around cleanly to top
        state.moveSelection(by: 1)
        XCTAssertEqual(state.selectedID, "herdr:w1:p1")

        // Wraps around cleanly to bottom
        state.moveSelection(by: -1)
        XCTAssertEqual(state.selectedID, "herdr:w1:p3")

        // Typing filters and resets selection to top match
        state.query = "Beta"
        XCTAssertEqual(state.results.map(\.id), ["herdr:w1:p2"])
        XCTAssertEqual(state.selectedMatch?.id, "herdr:w1:p2")
    }

    @MainActor
    func testHoverGuardAndHoverSelectionNeverTriggerAutoScrollAndCorpusUpdatePreservesQuery() {
        let agents = [
            makeAgent(id: "herdr:w1:p1", name: "TermBridge 开源与多端发版", workspace: "TermBridge", paneId: "w1:p1"),
            makeAgent(id: "herdr:w1:p2", name: "X 账号运营与长文", workspace: "X 运营与长文", paneId: "w1:p2"),
            makeAgent(id: "herdr:w1:p3", name: "CineForge 相机 App", workspace: "TermBridge", paneId: "w1:p3"),
        ]
        let state = SessionQuickSearchState()
        state.armHoverGuard(mouseLocation: NSPoint(x: 500, y: 400))
        state.reload(agents: agents, herdrContents: [:], hostTitle: "yunfeng 的 Mac mini", resetQuery: true)

        let topAfterOpen = state.scrollToTopToken
        let selTokenAfterOpen = state.scrollToSelectionToken
        XCTAssertEqual(state.selectedID, "herdr:w1:p1")

        // Stationary pointer directly under the newly opened panel must NOT hijack selection.
        XCTAssertFalse(state.shouldAcceptHover(currentMouseLocation: NSPoint(x: 500, y: 400)))
        XCTAssertFalse(state.shouldAcceptHover(currentMouseLocation: NSPoint(x: 502, y: 401)))

        // Moving pointer unlocks hover, and hover selection must NEVER increment scrollToSelectionToken.
        XCTAssertTrue(state.shouldAcceptHover(currentMouseLocation: NSPoint(x: 506, y: 400)))
        state.selectByHover("herdr:w1:p3")
        XCTAssertEqual(state.selectedID, "herdr:w1:p3")
        XCTAssertEqual(state.scrollToSelectionToken, selTokenAfterOpen, "Hover must never scroll the list")
        XCTAssertEqual(state.scrollToTopToken, topAfterOpen)

        // Keyboard navigation DOES bump scrollToSelectionToken.
        state.moveSelection(by: -1)
        XCTAssertEqual(state.selectedID, "herdr:w1:p2")
        XCTAssertEqual(state.scrollToSelectionToken, selTokenAfterOpen + 1)

        // Typing "x.com" before remote corpus arrives starts empty, then live updateCorpus populates matches without wiping query.
        state.query = "x.com"
        XCTAssertTrue(state.results.isEmpty)
        let topBeforeCorpus = state.scrollToTopToken

        state.updateCorpus(
            agents: agents,
            herdrContents: [
                "herdr:w1:p2": "Published thread draft to https://x.com/FDoctor00/status/1234567890",
                "herdr:w1:p1": "Checked x.com growth ops guide",
            ],
            hostTitle: "yunfeng 的 Mac mini"
        )
        XCTAssertEqual(state.query, "x.com", "Async corpus update must preserve user query")
        XCTAssertEqual(state.scrollToTopToken, topBeforeCorpus)
        XCTAssertEqual(state.results.count, 2)
        XCTAssertEqual(state.results.first?.primaryField, .herdrContent)
        XCTAssertTrue(state.results.first?.snippet?.lowercased().contains("x.com") == true)
    }

    func testDottedDomainAndIPQueriesRankExactMatchesInHerdrContent() {
        let domainHit = makeAgent(id: "herdr:w2T:p2", name: "X 账号运营与长文", workspace: "X 运营与长文", paneId: "w2T:p2")
        let unrelated = makeAgent(id: "herdr:w36:p1", name: "常规构建", workspace: "Dev", paneId: "w36:p1")
        let index = SessionQuickSearchIndex(
            agents: [unrelated, domainHit],
            herdrContents: [
                domainHit.sessionId: "已核对 https://x.com/FDoctor00 推文数据与 192.168.0.144 代理节点",
                unrelated.sessionId: "Run xcodebuild commit x component complete",
            ]
        )
        let xHits = index.search("x.com")
        XCTAssertEqual(xHits.first?.id, domainHit.sessionId)
        XCTAssertTrue(xHits.first?.snippet?.contains("x.com") == true)

        let ipHits = index.search("192.168.0.144")
        XCTAssertEqual(ipHits.first?.id, domainHit.sessionId)
    }

    @MainActor
    func testRenderQuickSearchPaletteSnapshots() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["TB_QUICK_SEARCH_RENDER_DIR"],
              !outputDir.isEmpty else {
            throw XCTSkip("Set TB_QUICK_SEARCH_RENDER_DIR to capture quick-search snapshots")
        }
        let agents = [
            makeAgent(id: "herdr:w36:p3", name: "Colab资源申请方案C", workspace: "科研项目", paneId: "w36:p3", agent: "agy", status: "working"),
            makeAgent(id: "herdr:w2S:p1", name: "TermBridge", workspace: "TermBridge", paneId: "w2S:p1", agent: "agy", status: "working"),
            makeAgent(id: "herdr:w38:p3", name: "Review macOS 玻璃体验", workspace: "产品设计", paneId: "w38:p3", agent: "codex", status: "waiting"),
            makeAgent(id: "herdr:w36:p4", name: "推文发布与防抖调优", workspace: "TermBridge", paneId: "w36:p4", agent: "claude", status: "idle"),
        ]
        let contents: [String: String] = [
            "herdr:w36:p3": "已通过 32-card TPU 配额审批，正在执行 Colab Gate 2B 拦截验证",
            "herdr:w2S:p1": "Implementing Cmd+Shift+P BM25 quick search and OSC 7577 protocol support",
            "herdr:w38:p3": "Checking NSVisualEffectView Liquid Glass corner radius and shadow inset",
        ]

        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        func capture(_ filename: String, query: String, appearance: NSAppearance.Name) throws {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let state = SessionQuickSearchState()
            state.reload(agents: agents, herdrContents: contents, hostTitle: "yunfeng 的 Mac mini", resetQuery: true)
            if !query.isEmpty { state.query = query }

            // Real WindowServer backdrop + floating NSPanel capture so macOS 26 Liquid Glass
            // and GPU elevation shadows are composited accurately.
            let backdropRect = NSRect(x: 160, y: 180, width: 760, height: 500)
            let backdrop = NSWindow(
                contentRect: backdropRect,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            backdrop.level = .normal
            backdrop.backgroundColor = appearance == .darkAqua
                ? NSColor(srgbRed: 0.08, green: 0.09, blue: 0.115, alpha: 1)
                : NSColor(srgbRed: 0.93, green: 0.945, blue: 0.965, alpha: 1)
            backdrop.orderFrontRegardless()
            defer { backdrop.orderOut(nil) }

            let panelRect = NSRect(x: 184, y: 200, width: 712, height: 460)
            let panel = NSPanel(
                contentRect: panelRect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .floating
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.appearance = NSAppearance(named: appearance)

            let palette = SessionQuickSearchPaletteView(
                state: state,
                cardWidth: 600,
                shadowHorizontal: 56,
                shadowTop: 44,
                shadowBottom: 72,
                onSelect: { _ in },
                onDismiss: {}
            )
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)

            let hosting = NSHostingView(rootView: palette)
            hosting.appearance = panel.appearance
            hosting.wantsLayer = true
            hosting.layer?.masksToBounds = false
            hosting.frame = NSRect(origin: .zero, size: panelRect.size)
            panel.contentView = hosting
            panel.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))

            let screenHeight = NSScreen.screens.first?.frame.height ?? 1080
            let captureY = Int(round(screenHeight - backdropRect.maxY))
            let rectArg = "\(Int(backdropRect.minX)),\(captureY),\(Int(backdropRect.width)),\(Int(backdropRect.height))"
            let outPath = dirURL.appendingPathComponent(filename).path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-R", rectArg, outPath]
            try proc.run()
            proc.waitUntilExit()
            panel.orderOut(nil)
            XCTAssertEqual(proc.terminationStatus, 0, "screencapture failed for \(filename)")
        }

        try capture("quick-search-dark-empty.png", query: "", appearance: .darkAqua)
        try capture("quick-search-dark-herdr-query.png", query: "Gate 2B", appearance: .darkAqua)
        try capture("quick-search-light-herdr-query.png", query: "OSC 7577", appearance: .aqua)
    }
}
