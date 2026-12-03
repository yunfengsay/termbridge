import AppKit
import SwiftUI
import XCTest
@testable import TermBridgeControlCenter

/// Native main-thread latency benchmark for the Global Agent floating HUD.
/// Measures real AppKit/SwiftUI layout, display, tab switching, popup, typing, and model switching.
final class GlobalAgentHUDPerformanceTests: XCTestCase {
    @MainActor
    func testHUDInteractionLatencies() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hud-perf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let contextURL = dir.appendingPathComponent("context.json")
        let records: [[String: Any]] = (0..<30).map { i in
            [
                "sessionId": "herdr:w\(i):p1",
                "source": "herdr",
                "name": "workspace-agent-\(i)",
                "workspace": "项目-\(i % 6)",
                "paneId": "w\(i):p1",
                "agent": i % 2 == 0 ? "agy" : "codex",
                "status": i == 0 ? "blocked" : (i % 3 == 0 ? "working" : "idle"),
                "preview": "正在构建与验证模块 \(i)，等待确认测试输出与依赖检查结果",
                "lastSeenAt": 1_700_000_000_000,
                "statusChangedAt": 1_700_000_000_000 - i * 1000,
                "present": true,
            ]
        }
        try JSONSerialization.data(withJSONObject: ["generatedAt": 1_700_000_000_000, "records": records]).write(to: contextURL)

        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)
        let messages: [GlobalAgentMessage] = (0..<12).flatMap { i in
            [
                GlobalAgentMessage(role: .user, text: "帮我检查第 \(i) 组 Agent 的当前状态并总结进度"),
                GlobalAgentMessage(
                    role: .assistant,
                    text: "第 **\(i)** 组检查完成：\n- `w\(i):p1`（agy，运行中）：正在编译并运行回归测试\n- `w\(i):p2`（codex，已完成）：所有改动已通过校验\n\n```sh\nherdr pane read w\(i):p1 --lines 40\n```\n如需继续派发，请直接回复目标 pane。",
                    modelLabel: "Neon",
                    durationSeconds: 1.8,
                    toolSteps: [
                        GlobalAgentToolStep(
                            id: "t-\(i)",
                            stepIndex: i,
                            name: "run_command",
                            state: "DONE",
                            summary: "herdr pane read w\(i):p1 --lines 40",
                            outputPreview: "OK",
                            error: nil,
                            durationSeconds: 0.15
                        )
                    ]
                ),
            ]
        }
        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: messages)
        let controller = GlobalAgentPanelController(model: model, runtime: runtime)

        // 1. Measure show / popup (first + warm)
        let coldShowMs = measureMainThreadMs {
            controller.show()
            controller.debugFlushLayout()
        }
        controller.hide()
        var warmShowSamples: [Double] = []
        for _ in 0..<5 {
            let ms = measureMainThreadMs {
                controller.show()
                controller.debugFlushLayout()
            }
            warmShowSamples.append(ms)
            controller.hide()
        }
        controller.show()
        controller.debugFlushLayout()

        // 2. Measure NSPopUpButton count (macOS 26 hang source!)
        let popupCount = controller.debugPopupButtonCount()

        // 3. Measure tab switching (chat <-> tasks) with wall + thread-CPU breakdown.
        // Pace switches by 40ms (matching real click cadence and avoiding artificial
        // CoreAnimation swapchain backpressure from 10 back-to-back 0ms commits).
        var tabSwitchSamples: [Double] = []
        var tabCpuSamples: [Double] = []
        for i in 0..<10 {
            let next: GlobalAgentHUDTab = (i % 2 == 0) ? .tasks : .chat
            let t0 = DispatchTime.now().uptimeNanoseconds
            let c0 = threadCpuNs()
            controller.debugSetTab(next)
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            controller.debugLayoutOnly()
            controller.debugDisplayOnly()
            let c1 = threadCpuNs()
            let t1 = DispatchTime.now().uptimeNanoseconds
            tabSwitchSamples.append(Double(t1 - t0) / 1_000_000.0)
            tabCpuSamples.append(Double(c1 - c0) / 1_000_000.0)
            try await Task.sleep(for: .milliseconds(40))
        }
        let warmTabWall = Array(tabSwitchSamples.dropFirst())
        let warmTabCpu = Array(tabCpuSamples.dropFirst())
        print("TAB_SAMPLES_WALL \(tabSwitchSamples.map(round1))")
        print("TAB_SAMPLES_CPU  \(tabCpuSamples.map(round1))")

        // 4. Measure collapse <-> expand toggle
        var expandToggleSamples: [Double] = []
        for i in 0..<8 {
            let ms = measureMainThreadMs {
                controller.debugSetExpanded(i % 2 == 1)
                controller.debugFlushLayout()
            }
            expandToggleSamples.append(ms)
        }
        controller.debugSetExpanded(true)
        controller.debugFlushLayout()

        // 5. Measure model switching
        let slugs = runtime.availableModels.map(\.slug)
        var modelSwitchSamples: [Double] = []
        for i in 0..<min(10, slugs.count) {
            let slug = slugs[i % slugs.count]
            let ms = measureMainThreadMs {
                runtime.selectModel(slug)
                controller.debugFlushLayout()
            }
            modelSwitchSamples.append(ms)
        }

        // 6. Measure typing keystrokes while 24 messages are mounted
        var typingSamples: [Double] = []
        var text = ""
        for ch in "请帮我统筹主程里所有卡住的Agent并继续" {
            text.append(ch)
            let ms = measureMainThreadMs {
                controller.debugSetDraft(text)
                controller.debugFlushLayout()
            }
            typingSamples.append(ms)
        }

        controller.hide()

        let report: [String: Any] = [
            "popupButtonCount": popupCount,
            "coldShowMs": round1(coldShowMs),
            "warmShowAvgMs": round1(avg(warmShowSamples)),
            "warmShowMaxMs": round1(warmShowSamples.max() ?? 0),
            "tabSwitchWarmWallAvgMs": round1(avg(warmTabWall)),
            "tabSwitchWarmCpuAvgMs": round1(avg(warmTabCpu)),
            "tabSwitchColdMs": round1(tabSwitchSamples.first ?? 0),
            "expandToggleAvgMs": round1(avg(expandToggleSamples)),
            "expandToggleMaxMs": round1(expandToggleSamples.max() ?? 0),
            "modelSwitchAvgMs": round1(avg(modelSwitchSamples)),
            "modelSwitchMaxMs": round1(modelSwitchSamples.max() ?? 0),
            "typingAvgMs": round1(avg(typingSamples)),
            "typingMaxMs": round1(typingSamples.max() ?? 0),
        ]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        print("HUD_PERF_REPORT \(String(decoding: json, as: UTF8.self))")

        if ProcessInfo.processInfo.environment["TB_HUD_PERF_ENFORCE"] == "1" {
            XCTAssertEqual(popupCount, 0, "HUD must not install macOS 26 NSPopUpButton adaptors")
            XCTAssertLessThan(avg(warmShowSamples), 20, "Warm HUD popup should be < 20ms")
            XCTAssertLessThan(avg(warmTabCpu), 12, "Warm tab switch main-thread CPU should be < 12ms")
            XCTAssertLessThan(avg(warmTabWall), 25, "Warm tab switch wall time should be < 25ms")
            XCTAssertLessThan(avg(expandToggleSamples), 25, "Expand/collapse should be < 25ms")
            XCTAssertLessThan(avg(modelSwitchSamples), 10, "Model switch should be < 10ms")
            XCTAssertLessThan(avg(typingSamples), 8, "Composer keystroke should be < 8ms")
        }
    }

    @MainActor
    func testMenuBarPanelModeSwitchLatency() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-menubar-perf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let contextURL = dir.appendingPathComponent("context.json")
        let records: [[String: Any]] = (0..<30).map { i in
            [
                "sessionId": "herdr:w\(i):p1",
                "source": "herdr",
                "name": "workspace-agent-\(i)",
                "workspace": "项目-\(i % 6)",
                "paneId": "w\(i):p1",
                "agent": i % 2 == 0 ? "agy" : "codex",
                "status": i == 0 ? "blocked" : (i % 3 == 0 ? "working" : "idle"),
                "preview": "正在构建与验证模块 \(i)，等待确认测试输出与依赖检查结果",
                "lastSeenAt": 1_700_000_000_000,
                "statusChangedAt": 1_700_000_000_000 - i * 1000,
                "present": true,
            ]
        }
        try JSONSerialization.data(withJSONObject: ["generatedAt": 1_700_000_000_000, "records": records]).write(to: contextURL)

        let profiles = [
            ConnectionSettings(relayURL: "ws://127.0.0.1:7400", hostID: "mini", secret: "", tlsFingerprint: "", hostName: "studio-mac-mini.local"),
            ConnectionSettings(relayURL: "wss://example.test", hostID: "mbp", secret: "", tlsFingerprint: "", hostName: "office-mac-mini.local"),
        ]
        let model = ControlCenterModel(contextURL: contextURL, profiles: profiles, startServices: false)
        let messages: [GlobalAgentMessage] = (0..<14).flatMap { i in
            [
                GlobalAgentMessage(role: .user, text: "诊断分析：服务端配置可读但群实例 agentProfiles 下发始终未就绪，第 \(i) 组会话谁排查过？"),
                GlobalAgentMessage(
                    role: .assistant,
                    text: "第 **\(i)** 组检查完成：\n- `w\(i):p1`（agy，运行中）：正在编译并运行回归测试，核对默认自动播放逻辑与工具栏状态联动。\n- `w\(i):p2`（codex，已完成）：所有改动已通过校验。\n\n```sh\nherdr pane read w\(i):p1 --lines 40\n```\n如需继续派发，请直接回复目标 pane。",
                    modelLabel: "Neon XHigh",
                    durationSeconds: 12.4,
                    toolSteps: [
                        GlobalAgentToolStep(
                            id: "t-\(i)-1",
                            stepIndex: i * 2,
                            name: "run_command",
                            state: "DONE",
                            summary: "Search local herdr panes and git status",
                            outputPreview: "OK",
                            error: nil,
                            durationSeconds: 0.42
                        ),
                        GlobalAgentToolStep(
                            id: "t-\(i)-2",
                            stepIndex: i * 2 + 1,
                            name: "read_file",
                            state: "DONE",
                            summary: "Read ControlCenterView.swift",
                            outputPreview: "OK",
                            error: nil,
                            durationSeconds: 0.08
                        ),
                    ]
                ),
            ]
        }
        model.globalAgent.debugSetMessages(messages)

        let panel = MacMenuBarController.makeConfiguredPanel(
            content: ControlCenterView(model: model, usesTranslucentBackdrop: true),
            size: MacMenuBarController.panelSize
        )
        panel.setFrameOrigin(NSPoint(x: 220, y: 220))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        func flushPanel() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            CATransaction.flush()
        }
        flushPanel()

        var wallSamples: [Double] = []
        var cpuSamples: [Double] = []
        for i in 0..<10 {
            let next: ControlCenterMode = (i % 2 == 0) ? .globalChat : .sessions
            let t0 = DispatchTime.now().uptimeNanoseconds
            let c0 = threadCpuNs()
            model.popoverMode = next
            flushPanel()
            let c1 = threadCpuNs()
            let t1 = DispatchTime.now().uptimeNanoseconds
            wallSamples.append(Double(t1 - t0) / 1_000_000.0)
            cpuSamples.append(Double(c1 - c0) / 1_000_000.0)
            try await Task.sleep(for: .milliseconds(40))
        }
        let warmWall = Array(wallSamples.dropFirst(2))
        let warmCpu = Array(cpuSamples.dropFirst(2))
        print("MENUBAR_SWITCH_WALL \(wallSamples.map(round1))")
        print("MENUBAR_SWITCH_CPU  \(cpuSamples.map(round1))")
        print("MENUBAR_SWITCH_SUMMARY coldToChat=\(round1(wallSamples[0]))ms warmWallAvg=\(round1(avg(warmWall)))ms warmWallMax=\(round1(warmWall.max() ?? 0))ms warmCpuAvg=\(round1(avg(warmCpu)))ms")
        XCTAssertLessThan(avg(warmCpu), 15, "Warm menu bar Sessions <-> Chat switch main-thread CPU must stay smooth (< 15ms)")
        XCTAssertLessThan(avg(warmWall), 20, "Warm menu bar Sessions <-> Chat switch wall time must stay smooth (< 20ms)")
    }

    @MainActor
    private func measureMainThreadMs(_ body: () -> Void) -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    }

    private func avg(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    private func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    private func threadCpuNs() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
    }
}
