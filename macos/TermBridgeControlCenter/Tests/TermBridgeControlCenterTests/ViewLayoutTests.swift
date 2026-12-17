import AppKit
import SwiftUI
import XCTest
@testable import TermBridgeControlCenter

final class ViewLayoutTests: XCTestCase {
    @MainActor
    func testRenderConnectionTabsAndSettings() throws {
        guard let destination = ProcessInfo.processInfo.environment["TB_MACOS_RENDER_DIR"] else {
            throw XCTSkip("Set TB_MACOS_RENDER_DIR for AppKit layout snapshots")
        }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let context = directory.appendingPathComponent("context.json")
        try Data(#"{"generatedAt":1700000000000,"records":[]}"#.utf8).write(to: context)
        let profiles = [
            ConnectionSettings(relayURL: "ws://127.0.0.1:7400", hostID: "mini", secret: "", tlsFingerprint: "", hostName: "Mac mini · 局域网"),
            ConnectionSettings(relayURL: "wss://example.test", hostID: "mini", secret: "", tlsFingerprint: "", hostName: "Mac mini · 云端")
        ]
        let model = ControlCenterModel(contextURL: context, profiles: profiles, startServices: false)
        try capture(ControlCenterView(model: model), size: NSSize(width: 390, height: 520), to: directory.appendingPathComponent("tabs.png"))
        try capture(NewSessionView(creator: MacSessionCreation(profile: profiles[0], sourceName: "Mac mini")), size: NSSize(width: 460, height: 320), to: directory.appendingPathComponent("new-session.png"))
        try capture(ConnectionSettingsView(model: model), size: NSSize(width: 920, height: 680), to: directory.appendingPathComponent("settings.png"))
        try capture(MacPeerSettingsView(service: model.peer, profiles: profiles), size: NSSize(width: 724, height: 540), to: directory.appendingPathComponent("peer.png"))
        let extraRoot = directory.appendingPathComponent("多个开放目录 with spaces")
        try FileManager.default.createDirectory(at: extraRoot, withIntermediateDirectories: true)
        var grant = MacPeerPermission(enabled: true, root: directory.path, files: .ro)
        grant.roots.append(extraRoot.path)
        model.peer.setPermission(grant, for: profiles[0])
        try capture(MacPeerSettingsView(service: model.peer, profiles: profiles), size: NSSize(width: 724, height: 760), to: directory.appendingPathComponent("peer-multiple-roots.png"))
        try capture(CLISettingsView(installer: MacCLIInstaller(home: directory), model: model), size: NSSize(width: 724, height: 640), to: directory.appendingPathComponent("cli.png"))
        try capture(Form { AppUpdateSettingsView(updater: MacAppUpdater()) }.formStyle(.grouped), size: NSSize(width: 710, height: 510), to: directory.appendingPathComponent("updates.png"))

        // Refactored Settings + Spatial Hardware Topology QA snapshots (Light & Dark)
        let sampleTopology = RelayTopology(
            relayId: "relay:main",
            selfNodeId: "client:local-mini",
            selectedHostId: "mini",
            generatedAt: 1_700_000_000_000,
            nodes: [
                RelayTopology.Node(id: "relay:main", role: .relay, name: "TermBridge Relay", hostId: nil, connections: 1),
                RelayTopology.Node(id: "client:local-mini", role: .client, name: "Darwin Studio Mac mini", hostId: nil, connections: 2),
                RelayTopology.Node(id: "client:mbp", role: .client, name: "Darwin DEV-LAPTOP-0500", hostId: nil, connections: 2),
                RelayTopology.Node(id: "client:android", role: .client, name: "Android SM-S9180", hostId: nil, connections: 1),
                RelayTopology.Node(id: "client:cli", role: .client, name: "Client", hostId: nil, connections: 1),
                RelayTopology.Node(id: "host:mini", role: .host, name: "studio-mac-mini.local", hostId: "mini", connections: 1),
            ],
            edges: [
                RelayTopology.Edge(from: "client:local-mini", to: "relay:main"),
                RelayTopology.Edge(from: "client:mbp", to: "relay:main"),
                RelayTopology.Edge(from: "client:android", to: "relay:main"),
                RelayTopology.Edge(from: "client:cli", to: "relay:main"),
                RelayTopology.Edge(from: "host:mini", to: "relay:main"),
            ],
            truncated: false
        )
        let topoModel = ControlCenterModel(contextURL: context, profiles: profiles, startServices: false)
        topoModel.applyPreviewTopology(sampleTopology, activeProfileID: profiles[0].id, status: "已连接 · studio-mac-mini", online: true)

        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 0), size: NSSize(width: 920, height: 760), appearance: .aqua, to: directory.appendingPathComponent("settings-connections-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 0), size: NSSize(width: 920, height: 760), appearance: .darkAqua, to: directory.appendingPathComponent("settings-connections-dark.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 7), size: NSSize(width: 920, height: 680), appearance: .aqua, to: directory.appendingPathComponent("settings-general-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 5), size: NSSize(width: 920, height: 740), appearance: .aqua, to: directory.appendingPathComponent("settings-lan-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 1), size: NSSize(width: 920, height: 680), appearance: .aqua, to: directory.appendingPathComponent("settings-cli-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 3), size: NSSize(width: 920, height: 740), appearance: .aqua, to: directory.appendingPathComponent("settings-peer-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 4), size: NSSize(width: 920, height: 620), appearance: .aqua, to: directory.appendingPathComponent("settings-browser-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 2), size: NSSize(width: 920, height: 620), appearance: .aqua, to: directory.appendingPathComponent("settings-updates-light.png"))
        try capture(ConnectionSettingsView(model: topoModel, initialCategory: 6), size: NSSize(width: 920, height: 620), appearance: .aqua, to: directory.appendingPathComponent("settings-diagnostics-light.png"))
        let linuxTopology = RelayTopology(
            relayId: "relay:linux-1",
            selfNodeId: "client:local-mini",
            selectedHostId: "mini",
            generatedAt: 1_700_000_000_000,
            nodes: [
                RelayTopology.Node(id: "relay:linux-1", role: .relay, name: "Linux · ecs-hk-01", hostId: nil, connections: 1),
                RelayTopology.Node(id: "client:local-mini", role: .client, name: "Darwin Studio Mac mini", hostId: nil, connections: 2),
                RelayTopology.Node(id: "client:mbp", role: .client, name: "Darwin DEV-LAPTOP-0500", hostId: nil, connections: 2),
                RelayTopology.Node(id: "client:android", role: .client, name: "Android SM-S9180", hostId: nil, connections: 1),
                RelayTopology.Node(id: "client:cli", role: .client, name: "Client", hostId: nil, connections: 1),
                RelayTopology.Node(id: "host:mini", role: .host, name: "studio-mac-mini.local", hostId: "mini", connections: 1),
            ],
            edges: [
                RelayTopology.Edge(from: "client:local-mini", to: "relay:linux-1"),
                RelayTopology.Edge(from: "client:mbp", to: "relay:linux-1"),
                RelayTopology.Edge(from: "client:android", to: "relay:linux-1"),
                RelayTopology.Edge(from: "client:cli", to: "relay:linux-1"),
                RelayTopology.Edge(from: "host:mini", to: "relay:linux-1"),
            ],
            truncated: false
        )
        try capture(RelayTopologyView(topology: sampleTopology, relayEndpoint: "wss://203.0.113.10:7400").padding(16).background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 680, height: 470), appearance: .aqua, to: directory.appendingPathComponent("topology-hero-light.png"))
        try capture(RelayTopologyView(topology: linuxTopology, relayEndpoint: "wss://203.0.113.10:7400").padding(16).background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 680, height: 470), appearance: .aqua, to: directory.appendingPathComponent("topology-linux-relay-light.png"))
        try capture(RelayTopologyView(topology: linuxTopology, relayEndpoint: "wss://203.0.113.10:7400").padding(16).background(Color(nsColor: .windowBackgroundColor)), size: NSSize(width: 680, height: 470), appearance: .darkAqua, to: directory.appendingPathComponent("topology-hero-dark.png"))

        let sampleAgents = [
            AgentRecord(sessionId: "herdr:w2N:pB", source: "herdr", name: "canvas-three-gpu", workspace: "主程", paneId: "w2N:pB", agent: "agy", status: "working", preview: "Build and test macOS Canvas.app", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true, progress: 68),
            AgentRecord(sessionId: "herdr:w2N:pC", source: "herdr", name: "修复粘贴图片空白", workspace: "主程", paneId: "w2N:pC", agent: "agy", status: "waiting_approval", preview: "Waiting for confirmation on ICC profile test", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true, statusKind: "permission", statusTitle: "Allow pnpm db:migrate?"),
            AgentRecord(sessionId: "herdr:w2S:p1", source: "herdr", name: "termbridge", workspace: "termbridge", paneId: "w2S:p1", agent: "codex", status: "done", preview: "All 315 Android unit tests passed", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
        ]
        let fleetModel = ControlCenterModel(contextURL: context, profiles: profiles, startServices: false, loadLocalAgents: { sampleAgents })
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        let compactRuntime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        let defaultState = GlobalAgentHUDUIState(scale: GlobalAgentHUDMetrics.defaultScale)
        let dm = defaultState.metrics
        try capture(GlobalAgentHUDRootView(model: fleetModel, runtime: compactRuntime, uiState: defaultState), size: NSSize(width: dm.panelWidth, height: dm.compactPanelHeight), to: directory.appendingPathComponent("global-hud-compact.png"))

        let halfState = GlobalAgentHUDUIState(scale: GlobalAgentHUDMetrics.minScale)
        let hm = halfState.metrics
        try capture(GlobalAgentHUDRootView(model: fleetModel, runtime: compactRuntime, uiState: halfState), size: NSSize(width: hm.panelWidth, height: hm.compactPanelHeight), to: directory.appendingPathComponent("global-hud-half.png"))

        let chatMessages = [
            GlobalAgentMessage(role: .user, text: "帮我看下主程里几个 Agent 现在分别在干嘛？"),
            GlobalAgentMessage(
                role: .assistant,
                text: "当前 **主程** 工作区有 2 个核心会话：\n- `w2N:pB`（agy，运行中）：正在编译测试 `Canvas.app`\n- `w2N:pC`（agy，阻塞）：等待确认 PNG ICC profile 测试用例\n\n另外 `termbridge` (`w2S:p1`) 已完成全部 315 项 Android 单测。",
                modelLabel: "Neon",
                durationSeconds: 2.3,
                toolSteps: [
                    GlobalAgentToolStep(id: "s1", stepIndex: 1, name: "run_command", state: "DONE", summary: "herdr pane read w2N:pC --lines 40", outputPreview: "Waiting for confirmation...", error: nil, durationSeconds: 0.2)
                ]
            ),
        ]
        let chatRuntime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: chatMessages)
        let chatState = GlobalAgentHUDUIState(scale: GlobalAgentHUDMetrics.defaultScale)
        try capture(GlobalAgentHUDRootView(model: fleetModel, runtime: chatRuntime, uiState: chatState), size: NSSize(width: dm.panelWidth, height: dm.expandedPanelHeight), to: directory.appendingPathComponent("global-hud-chat.png"))

        let halfChatState = GlobalAgentHUDUIState(scale: GlobalAgentHUDMetrics.minScale)
        try capture(GlobalAgentHUDRootView(model: fleetModel, runtime: chatRuntime, uiState: halfChatState), size: NSSize(width: hm.panelWidth, height: hm.expandedPanelHeight), to: directory.appendingPathComponent("global-hud-half-chat.png"))

        // Menu Bar Popover with floating native Liquid Glass composer (Sessions & Inline Global Chat, Light & Dark)
        let popoverSize = NSSize(width: 410, height: 580)
        try capture(ControlCenterView(model: fleetModel, initialMode: .sessions, usesTranslucentBackdrop: true), size: popoverSize, appearance: .aqua, to: directory.appendingPathComponent("popover-sessions-light.png"))
        try capture(ControlCenterView(model: fleetModel, initialMode: .sessions, usesTranslucentBackdrop: true), size: popoverSize, appearance: .darkAqua, to: directory.appendingPathComponent("popover-sessions-dark.png"))
        _ = fleetModel.submitGlobalAgentPrompt("帮我看下主程里几个 Agent 现在分别在干嘛？")
        fleetModel.globalAgent.debugCompleteActiveTurn(replyText: "当前 **主程** 工作区有 2 个会话：\n- `w2N:pB`（agy，运行中）：正在编译 `Canvas.app`\n- `w2N:pC`（agy，阻塞）：等待确认 ICC profile 测试\n\n`termbridge` (`w2S:p1`) 已完成全部测试。")
        try capture(ControlCenterView(model: fleetModel, initialMode: .globalChat, usesTranslucentBackdrop: true), size: popoverSize, appearance: .aqua, to: directory.appendingPathComponent("popover-chat-light.png"))
        try capture(ControlCenterView(model: fleetModel, initialMode: .globalChat, usesTranslucentBackdrop: true), size: popoverSize, appearance: .darkAqua, to: directory.appendingPathComponent("popover-chat-dark.png"))
    }

    @MainActor
    func testCaptureLiveWindowServerGlassSnapshots() throws {
        guard let destination = ProcessInfo.processInfo.environment["TB_LIVE_GLASS_QA_DIR"], !destination.isEmpty else {
            throw XCTSkip("Set TB_LIVE_GLASS_QA_DIR for live WindowServer Liquid Glass capture")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let directory = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let context = directory.appendingPathComponent("context.json")
        try Data(#"{"generatedAt":1700000000000,"records":[]}"#.utf8).write(to: context)
        let profiles = [
            ConnectionSettings(relayURL: "ws://127.0.0.1:7400", hostID: "mini", secret: "", tlsFingerprint: "", hostName: "studio-mac-mini.local"),
            ConnectionSettings(relayURL: "wss://example.test", hostID: "mbp", secret: "", tlsFingerprint: "", hostName: "office-mac-mini.local"),
        ]
        // 7 realistic agents so rows scroll directly behind the floating Liquid Glass composer!
        let sampleAgents = [
            AgentRecord(sessionId: "herdr:w2N:p1", source: "herdr", name: "架构师", workspace: "架构师", paneId: "w2N:p1", agent: "agy", status: "working", preview: "而且当我在这个区域按下 cmd+n 或者 cmd+t 应该新增一个对话", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p2", source: "herdr", name: "codex 性能", workspace: "codex 性能", paneId: "w2N:p2", agent: "codex", status: "working", preview: "Ask Codex to do anything — profiling Metal frame pacing", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p3", source: "herdr", name: "canvas-three-gpu", workspace: "canvas-three-gpu", paneId: "w2N:p3", agent: "agy", status: "done", preview: "临时目录 apps/macos-host/.build/updater-e2e 已清理，工作区干净", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p4", source: "herdr", name: "canvas-rust-research", workspace: "canvas-rust-research", paneId: "w2N:p4", agent: "agy", status: "done", preview: "After 汇总与 9 张截图：architecture-review-20261129", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p5", source: "herdr", name: "termbridge", workspace: "termbridge", paneId: "w2N:p5", agent: "agy", status: "working", preview: "接入 macOS 26 原生 Liquid Glass 玻璃质感与悬浮输入栏", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p6", source: "herdr", name: "ios-client", workspace: "ios-client", paneId: "w2N:p6", agent: "codex", status: "blocked", preview: "Waiting for confirmation on TestFlight signing profile", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
            AgentRecord(sessionId: "herdr:w2N:p7", source: "herdr", name: "relay-edge", workspace: "relay-edge", paneId: "w2N:p7", agent: "claude", status: "done", preview: "Cloudflare Worker Range 206 & OSS mirror deployed", lastSeenAt: 1_700_000_000_000, statusChangedAt: 1_700_000_000_000, present: true),
        ]
        let model = ControlCenterModel(contextURL: context, profiles: profiles, startServices: false, loadLocalAgents: { sampleAgents })
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        func captureOnScreen<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, cornerRadius: CGFloat = 18, to url: URL) throws {
            let panel = NSPanel(
                contentRect: NSRect(x: 180, y: 180, width: size.width, height: size.height),
                styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.level = .floating
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.appearance = NSAppearance(named: appearance)
            let hosting = NSHostingView(rootView: view.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.appearance = panel.appearance
            panel.contentView = hosting
            panel.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-o", "-l", "\(panel.windowNumber)", url.path]
            try proc.run()
            proc.waitUntilExit()
            panel.orderOut(nil)
            XCTAssertEqual(proc.terminationStatus, 0, "screencapture failed for \(url.lastPathComponent)")
        }

        let popoverSize = NSSize(width: 410, height: 560)
        // Render over a pitch-black IDE/terminal window so Light-Mode popover stays luminous & active-looking!
        let darkBackdrop = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 560, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        darkBackdrop.level = .normal
        darkBackdrop.backgroundColor = NSColor(red: 0.05, green: 0.08, blue: 0.12, alpha: 1.0)
        darkBackdrop.orderFrontRegardless()
        defer { darkBackdrop.orderOut(nil) }

        try captureOnScreen(ControlCenterView(model: model, initialMode: .sessions, usesTranslucentBackdrop: true), size: popoverSize, appearance: .aqua, to: directory.appendingPathComponent("live-popover-sessions-light.png"))
        try captureOnScreen(ControlCenterView(model: model, initialMode: .sessions, usesTranslucentBackdrop: true), size: popoverSize, appearance: .darkAqua, to: directory.appendingPathComponent("live-popover-sessions-dark.png"))

        func captureRealMenuBarPanel(appearance: NSAppearance.Name, to url: URL) throws {
            let panel = MacMenuBarController.makeConfiguredPanel(
                content: ControlCenterView(model: model, initialMode: .sessions, usesTranslucentBackdrop: true),
                size: popoverSize
            )
            panel.appearance = NSAppearance(named: appearance)
            panel.contentView?.appearance = panel.appearance
            panel.setFrameOrigin(NSPoint(x: 195, y: 180))
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-o", "-l", "\(panel.windowNumber)", url.path]
            try proc.run()
            proc.waitUntilExit()
            panel.orderOut(nil)
            XCTAssertEqual(proc.terminationStatus, 0, "screencapture failed for \(url.lastPathComponent)")
        }

        try captureRealMenuBarPanel(appearance: .aqua, to: directory.appendingPathComponent("live-real-menubar-panel-light.png"))
        try captureRealMenuBarPanel(appearance: .darkAqua, to: directory.appendingPathComponent("live-real-menubar-panel-dark.png"))

        func captureRealStandaloneWindow(appearance: NSAppearance.Name, to url: URL) throws {
            let window = NSWindow(
                contentRect: NSRect(x: 195, y: 180, width: popoverSize.width, height: popoverSize.height),
                styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            MacGlassWindowConfigurator.configure(window)
            window.appearance = NSAppearance(named: appearance)
            let hosting = NSHostingView(
                rootView: ControlCenterView(
                    model: model,
                    initialMode: .sessions,
                    usesTranslucentBackdrop: true,
                    isStandaloneWindow: true
                )
            )
            hosting.frame = NSRect(origin: .zero, size: popoverSize)
            hosting.appearance = window.appearance
            window.contentView = hosting
            window.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", url.path]
            try proc.run()
            proc.waitUntilExit()
            window.orderOut(nil)
            XCTAssertEqual(proc.terminationStatus, 0, "screencapture failed for \(url.lastPathComponent)")
        }

        try captureRealStandaloneWindow(appearance: .aqua, to: directory.appendingPathComponent("live-standalone-window-light.png"))
        try captureRealStandaloneWindow(appearance: .darkAqua, to: directory.appendingPathComponent("live-standalone-window-dark.png"))

        _ = model.submitGlobalAgentPrompt("帮我看下主程里几个 Agent 现在分别在干嘛？")
        model.globalAgent.debugCompleteActiveTurn(replyText: "当前 **主程** 工作区有 2 个核心会话：\n- `w2N:p1`（架构师，运行中）：正在完善快捷键新建标签逻辑\n- `w2N:p2`（codex 性能，运行中）：Metal 帧率剖析\n\n另外 `termbridge` (`w2N:p5`) 正在收敛菜单栏底部状态栏。")
        try captureOnScreen(ControlCenterView(model: model, initialMode: .globalChat, usesTranslucentBackdrop: true), size: popoverSize, appearance: .aqua, to: directory.appendingPathComponent("live-popover-chat-light.png"))
        try captureOnScreen(ControlCenterView(model: model, initialMode: .globalChat, usesTranslucentBackdrop: true), size: popoverSize, appearance: .darkAqua, to: directory.appendingPathComponent("live-popover-chat-dark.png"))

        let hudState = GlobalAgentHUDUIState(scale: 0.90)
        let m = hudState.metrics
        let hudSize = NSSize(width: m.panelWidth, height: m.expandedPanelHeight)
        try captureOnScreen(GlobalAgentHUDRootView(model: model, runtime: model.globalAgent, uiState: hudState, draftState: model.globalAgentDraft), size: hudSize, appearance: .aqua, cornerRadius: 0, to: directory.appendingPathComponent("live-hud-light.png"))
        try captureOnScreen(GlobalAgentHUDRootView(model: model, runtime: model.globalAgent, uiState: hudState, draftState: model.globalAgentDraft), size: hudSize, appearance: .darkAqua, cornerRadius: 0, to: directory.appendingPathComponent("live-hud-dark.png"))
    }

    func testTopologyDevicePresentationClassifiesHardwareAndCleansNames() {
        let mini = RelayTopology.Node(id: "c1", role: .client, name: "Darwin Studio Mac mini", hostId: nil, connections: 2)
        let mbp = RelayTopology.Node(id: "c2", role: .client, name: "Darwin DEV-LAPTOP-0500", hostId: nil, connections: 2)
        let phone = RelayTopology.Node(id: "c3", role: .client, name: "Android SM-S9180", hostId: nil, connections: 1)
        let cli = RelayTopology.Node(id: "c4", role: .client, name: "Client", hostId: nil, connections: 1)
        let host = RelayTopology.Node(id: "h1", role: .host, name: "studio-mac-mini.local", hostId: "mini", connections: 1)
        let relay = RelayTopology.Node(id: "r1", role: .relay, name: "TermBridge Relay", hostId: nil, connections: 1)

        XCTAssertEqual(TopologyDevicePresentation.kind(for: mini), .macMini)
        XCTAssertEqual(TopologyDevicePresentation.kind(for: mbp), .macBook)
        XCTAssertEqual(TopologyDevicePresentation.kind(for: phone), .androidPhone)
        XCTAssertEqual(TopologyDevicePresentation.kind(for: cli), .terminalClient)
        XCTAssertEqual(TopologyDevicePresentation.kind(for: host), .macMini)
        XCTAssertEqual(TopologyDevicePresentation.kind(for: relay), .relay)

        XCTAssertEqual(TopologyDevicePresentation.cleanDeviceTitle(mini.name, role: .client), "Studio Mac mini")
        XCTAssertEqual(TopologyDevicePresentation.cleanDeviceTitle(mbp.name, role: .client), "DEV-LAPTOP-0500")
        XCTAssertEqual(TopologyDevicePresentation.cleanDeviceTitle(phone.name, role: .client), "SM-S9180")
        XCTAssertEqual(TopologyDevicePresentation.cleanDeviceTitle(cli.name, role: .client), "未命名客户端")
        XCTAssertEqual(TopologyDevicePresentation.cleanDeviceTitle(host.name, role: .host), "studio-mac-mini")

        // Verify Linux, legacy IP, and Cloudflare relay identity & endpoint formatting
        let vpsEndpoint = TopologyRelayEndpoint.parse("wss://203.0.113.10:7400")
        XCTAssertEqual(vpsEndpoint?.addressLabel, "203.0.113.10:7400")
        let linuxRelay = RelayTopology.Node(id: "r2", role: .relay, name: "Linux · ecs-hk-01", hostId: nil, connections: 1)
        let linuxInfo = TopologyDevicePresentation.describe(node: linuxRelay, isLocal: false, isSelected: false, isHovering: false, relayEndpoint: vpsEndpoint)
        XCTAssertEqual(linuxInfo.kind, .linuxServerRelay)
        XCTAssertEqual(linuxInfo.title, "ecs-hk-01")
        XCTAssertEqual(linuxInfo.subtitle, "Linux · 203.0.113.10:7400")

        let legacyInfo = TopologyDevicePresentation.describe(node: relay, isLocal: false, isSelected: false, isHovering: false, relayEndpoint: vpsEndpoint)
        XCTAssertEqual(legacyInfo.kind, .relay)
        XCTAssertEqual(legacyInfo.title, "TermBridge Relay")
        XCTAssertEqual(legacyInfo.subtitle, "203.0.113.10:7400")

        let cfEndpoint = TopologyRelayEndpoint.parse("wss://tb-relay.example.workers.dev")
        let cfRelay = RelayTopology.Node(id: "r3", role: .relay, name: "Cloudflare Relay", hostId: nil, connections: 1)
        let cfInfo = TopologyDevicePresentation.describe(node: cfRelay, isLocal: false, isSelected: false, isHovering: false, relayEndpoint: cfEndpoint)
        XCTAssertEqual(cfInfo.kind, .cloudEdgeRelay)
        XCTAssertEqual(cfInfo.title, "Cloudflare Relay")
        XCTAssertEqual(cfInfo.subtitle, "tb-relay.example.workers.dev")
    }

    @MainActor
    private func capture<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name? = nil, to url: URL) throws {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        if let appearance {
            window.appearance = NSAppearance(named: appearance)
        }
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
