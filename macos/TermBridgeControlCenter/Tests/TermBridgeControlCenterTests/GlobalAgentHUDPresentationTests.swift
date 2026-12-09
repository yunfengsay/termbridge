import AppKit
import XCTest
@testable import TermBridgeControlCenter

final class GlobalAgentHUDPresentationTests: XCTestCase {
    @MainActor
    private func makeFixture(messages: [GlobalAgentMessage] = []) throws -> (ControlCenterModel, GlobalAgentRuntime, GlobalAgentPanelController) {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hud-pres-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let contextURL = dir.appendingPathComponent("context.json")
        try Data(#"{"generatedAt":1700000000000,"records":[]}"#.utf8).write(to: contextURL)
        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false, loadLocalAgents: { [] })
        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: messages)
        let controller = GlobalAgentPanelController(model: model, runtime: runtime)
        return (model, runtime, controller)
    }

    func testShadowMarginsExceedThreePointFiveSigmaGaussianTailOnAllFourSides() {
        // CoreAnimation / Metal Gaussian blur reaches ~3.0σ visually and ~3.5σ conservatively.
        let maxAmbientRadius = max(GlobalAgentHUDMetrics.ambientShadowRadiusLight, GlobalAgentHUDMetrics.ambientShadowRadiusDark)
        let maxAmbientOffsetY = max(GlobalAgentHUDMetrics.ambientShadowOffsetYLight, GlobalAgentHUDMetrics.ambientShadowOffsetYDark)

        let horizontal35Sigma = maxAmbientRadius * 3.5
        let bottom35Sigma = maxAmbientRadius * 3.5 + maxAmbientOffsetY
        let top3Sigma = maxAmbientRadius * 3.0 - min(GlobalAgentHUDMetrics.ambientShadowOffsetYLight, GlobalAgentHUDMetrics.ambientShadowOffsetYDark)

        XCTAssertGreaterThan(GlobalAgentHUDMetrics.horizontalShadowMargin, horizontal35Sigma, "Left/right shadow margins must exceed 3.5σ ambient blur tail")
        XCTAssertGreaterThan(GlobalAgentHUDMetrics.bottomShadowMargin, bottom35Sigma, "Bottom shadow margin must exceed 3.5σ ambient blur tail + downward offset")
        XCTAssertGreaterThan(GlobalAgentHUDMetrics.topShadowMargin, top3Sigma, "Top shadow margin must exceed 3.0σ upward ambient blur tail")
    }

    func testMotionPolicyRespectsReduceMotionAccessibility() {
        let standard = HUDMotionPolicy(reduceMotion: false)
        XCTAssertGreaterThan(standard.appearDuration, standard.dismissDuration, "Exit should be quicker and softer than entrance")
        XCTAssertLessThan(standard.appearOffsetY, 0)
        XCTAssertLessThan(standard.appearScale, 1.0)
        XCTAssertGreaterThan(standard.drawerOffsetY, 0)
        XCTAssertLessThan(standard.drawerScale, 1.0)

        let reduced = HUDMotionPolicy(reduceMotion: true)
        XCTAssertEqual(reduced.appearOffsetY, 0)
        XCTAssertEqual(reduced.dismissOffsetY, 0)
        XCTAssertEqual(reduced.drawerOffsetY, 0)
        XCTAssertEqual(reduced.appearScale, 1.0)
        XCTAssertEqual(reduced.dismissScale, 1.0)
        XCTAssertEqual(reduced.drawerScale, 1.0)
        XCTAssertGreaterThan(reduced.appearDuration, 0)
        XCTAssertGreaterThan(reduced.dismissDuration, 0)
    }

    @MainActor
    func testTransparentShadowMarginsPassClicksThroughWhileCardsAndResizeHandlesHit() throws {
        let messages = [
            GlobalAgentMessage(role: .user, text: "检查透明阴影区域点击穿透"),
            GlobalAgentMessage(role: .assistant, text: "已确认四边透明阴影不拦截点击。"),
        ]
        let (_, _, controller) = try makeFixture(messages: messages)
        controller.show(animated: false)
        controller.debugFlushLayout()
        defer { controller.hide(animated: false) }

        let container = try XCTUnwrap(controller.debugContentView as? HUDPassthroughContainerView)
        XCTAssertEqual(container.layer?.masksToBounds, false, "Container layer must not clip card shadows")
        XCTAssertEqual(container.hostingView?.layer?.masksToBounds, false, "Hosting layer must not clip card shadows")

        let rects = controller.debugVisibleCardRects
        XCTAssertEqual(rects.count, 2, "Expanded HUD should report input + drawer card rects")
        let inputRect = rects[0]
        let drawerRect = rects[1]

        // Points strictly inside visible cards MUST hit the hosting view.
        let inputCenter = NSPoint(x: inputRect.midX, y: inputRect.midY)
        let drawerCenter = NSPoint(x: drawerRect.midX, y: drawerRect.midY)
        XCTAssertNotNil(container.hitTest(inputCenter), "Click inside input card must hit HUD")
        XCTAssertNotNil(container.hitTest(drawerCenter), "Click inside drawer card must hit HUD")
        XCTAssertTrue(container.isPointInInteractiveSurface(inputCenter))
        XCTAssertTrue(container.isPointInInteractiveSurface(drawerCenter))

        // Resize border handle right outside card edge (within 9pt) MUST hit resize overlay.
        let leftResizeHandle = NSPoint(x: inputRect.minX - 4, y: inputRect.midY)
        XCTAssertTrue(container.hitTest(leftResizeHandle) === container.resizeOverlay, "9pt edge resize handle must remain interactive")
        XCTAssertTrue(container.isPointInInteractiveSurface(leftResizeHandle))

        // All 4 transparent shadow margins (beyond 9pt resize handle) MUST pass through (return nil).
        let bottomShadowPoint = NSPoint(x: inputRect.midX, y: 12)
        let leftShadowPoint = NSPoint(x: 10, y: inputRect.midY)
        let rightShadowPoint = NSPoint(x: container.bounds.maxX - 10, y: inputRect.midY)
        let topShadowPoint = NSPoint(x: drawerRect.midX, y: container.bounds.maxY - 6)
        let interCardGapPoint = NSPoint(x: inputRect.midX, y: inputRect.maxY + (drawerRect.minY - inputRect.maxY) * 0.5)

        XCTAssertNil(container.hitTest(bottomShadowPoint), "Bottom shadow margin must pass clicks through")
        XCTAssertNil(container.hitTest(leftShadowPoint), "Left shadow margin must pass clicks through")
        XCTAssertNil(container.hitTest(rightShadowPoint), "Right shadow margin must pass clicks through")
        XCTAssertNil(container.hitTest(topShadowPoint), "Top shadow margin must pass clicks through")
        XCTAssertNil(container.hitTest(interCardGapPoint), "Transparent gap between cards must pass clicks through")

        XCTAssertFalse(container.isPointInInteractiveSurface(bottomShadowPoint))
        XCTAssertFalse(container.isPointInInteractiveSurface(leftShadowPoint))
        XCTAssertFalse(container.isPointInInteractiveSurface(rightShadowPoint))
        XCTAssertFalse(container.isPointInInteractiveSurface(topShadowPoint))
    }

    @MainActor
    func testInterruptibleShowAndHideCancelsInFlightDismiss() throws {
        let (_, _, controller) = try makeFixture()
        controller.motionPolicyOverride = HUDMotionPolicy(reduceMotion: false)

        controller.show(animated: true)
        XCTAssertTrue(controller.isVisible)
        let panel = try XCTUnwrap(controller.debugPanel)
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Start animated dismiss: logical visibility drops immediately and clicks pass through.
        controller.hide(animated: true)
        XCTAssertFalse(controller.isVisible, "isVisible must drop immediately on hide() so toggle() can re-open mid-fade")
        XCTAssertTrue(panel.ignoresMouseEvents, "Dismissing panel must not intercept clicks during fade-out")

        // Interrupt dismiss mid-flight (40ms < 150ms dismissDuration) with show().
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        controller.show(animated: true)
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Wait past the original dismiss completion window: panel MUST still be visible & opaque!
        RunLoop.current.run(until: Date().addingTimeInterval(0.32))
        XCTAssertTrue(controller.isVisible, "Stale hide completion must not order out a re-shown panel")
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.alphaValue, 1.0, accuracy: 0.02)

        // Now complete an uninterrupted animated dismiss.
        controller.hide(animated: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.28))
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(panel.isVisible, "Panel should orderOut once dismiss animation finishes")
        XCTAssertEqual(panel.alphaValue, 1.0, accuracy: 0.01, "Alpha must reset after orderOut")
        XCTAssertFalse(panel.ignoresMouseEvents, "Mouse events must be restored after orderOut")
    }

    @MainActor
    func testExpandAndCollapseSynchronizesPanelFrameWithoutPrematureShadowClipping() throws {
        let messages = [
            GlobalAgentMessage(role: .user, text: "测试展开收起动画同步"),
            GlobalAgentMessage(role: .assistant, text: "收起时窗口保持高度直到淡出完成，底部锚点不抖动。"),
        ]
        let (_, _, controller) = try makeFixture(messages: messages)
        controller.motionPolicyOverride = HUDMotionPolicy(reduceMotion: false)

        controller.show(animated: false)
        controller.debugFlushLayout()
        defer { controller.hide(animated: false) }

        let panel = try XCTUnwrap(controller.debugPanel)
        let expandedFrame = panel.frame
        XCTAssertTrue(controller.debugIsDrawerMounted)
        XCTAssertTrue(controller.debugIsDrawerVisuallyExpanded)

        // Trigger collapse: drawer fades out first while panel KEEPS expanded height (zero shadow clip!).
        controller.debugSetExpanded(false)
        controller.debugFlushLayout()
        XCTAssertFalse(controller.debugIsDrawerVisuallyExpanded, "Drawer visual state should immediately begin fade-out")
        XCTAssertTrue(controller.debugIsDrawerMounted, "Drawer slot must stay mounted during fade-out")
        XCTAssertEqual(panel.frame.height, expandedFrame.height, accuracy: 1.0, "NSPanel must NOT shrink prematurely while drawer fades out")
        XCTAssertEqual(controller.debugVisibleCardRects.count, 1, "Fading drawer should immediately stop intercepting clicks")

        // After collapseDuration + settle, drawer unmounts and panel shrinks while keeping bottom-Y anchored!
        RunLoop.current.run(until: Date().addingTimeInterval(0.26))
        controller.debugFlushLayout()
        let compactFrame = panel.frame
        XCTAssertFalse(controller.debugIsDrawerMounted)
        XCTAssertLessThan(compactFrame.height, expandedFrame.height - 150)
        XCTAssertEqual(compactFrame.minY, expandedFrame.minY, accuracy: 1.0, "Input card bottom anchor must stay rock-steady")

        // Re-expand: panel immediately grows BEFORE drawer animates in (zero shadow clip!), bottom-Y stays steady.
        controller.debugSetExpanded(true)
        controller.debugFlushLayout()
        XCTAssertTrue(controller.debugIsDrawerMounted)
        XCTAssertEqual(panel.frame.height, expandedFrame.height, accuracy: 1.0, "Panel must grow immediately before drawer enters")
        XCTAssertEqual(panel.frame.minY, compactFrame.minY, accuracy: 1.0, "Bottom-Y anchor must stay rock-steady on expand")

        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(controller.debugIsDrawerVisuallyExpanded, "Drawer visual expansion should engage right after mount")
    }

    @MainActor
    func testCaptureRealFloatingHUDShadowQA() throws {
        guard let destination = ProcessInfo.processInfo.environment["TB_HUD_SHADOW_QA_DIR"], !destination.isEmpty else {
            throw XCTSkip("Set TB_HUD_SHADOW_QA_DIR for live WindowServer floating HUD shadow QA")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let directory = URL(fileURLWithPath: destination)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let messages = [
            GlobalAgentMessage(role: .user, text: "帮我看下当前几个 Agent 的进度"),
            GlobalAgentMessage(
                role: .assistant,
                text: "当前有 2 个活跃会话正在推进：\n- **termbridge** (`w2S:p1`)：悬浮窗阴影与动画优化中\n- **canvas-three-gpu** (`w2N:pB`)：Metal 渲染单测已通过",
                modelLabel: "Neon",
                durationSeconds: 1.8
            ),
        ]

        func assertBorderAlphaZero(imageURL: URL) throws {
            guard let img = NSImage(contentsOf: imageURL),
                  let tiff = img.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff) else {
                XCTFail("Failed to load captured PNG at \(imageURL.path)")
                return
            }
            let w = rep.pixelsWide
            let h = rep.pixelsHigh
            var maxTop: Int = 0
            var maxBottom: Int = 0
            var maxLeft: Int = 0
            var maxRight: Int = 0
            for x in 0..<w {
                maxTop = max(maxTop, Int(round((rep.colorAt(x: x, y: 0)?.alphaComponent ?? 0) * 255)))
                maxBottom = max(maxBottom, Int(round((rep.colorAt(x: x, y: h - 1)?.alphaComponent ?? 0) * 255)))
            }
            for y in 0..<h {
                maxLeft = max(maxLeft, Int(round((rep.colorAt(x: 0, y: y)?.alphaComponent ?? 0) * 255)))
                maxRight = max(maxRight, Int(round((rep.colorAt(x: w - 1, y: y)?.alphaComponent ?? 0) * 255)))
            }
            print("HUD_EDGE_ALPHA \(imageURL.lastPathComponent) size=\(w)x\(h) top=\(maxTop) bottom=\(maxBottom) left=\(maxLeft) right=\(maxRight)")
            XCTAssertEqual(maxTop, 0, "\(imageURL.lastPathComponent): top edge alpha must be 0 (got \(maxTop))")
            XCTAssertEqual(maxBottom, 0, "\(imageURL.lastPathComponent): bottom edge alpha must be 0 (got \(maxBottom))")
            XCTAssertEqual(maxLeft, 0, "\(imageURL.lastPathComponent): left edge alpha must be 0 (got \(maxLeft))")
            XCTAssertEqual(maxRight, 0, "\(imageURL.lastPathComponent): right edge alpha must be 0 (got \(maxRight))")
        }

        func captureScenario(
            name: String,
            messages: [GlobalAgentMessage],
            appearance: NSAppearance.Name,
            backdropColor: NSColor
        ) throws {
            let (_, _, controller) = try makeFixture(messages: messages)
            controller.show(animated: false)
            controller.debugSetScale(0.85)
            controller.debugFlushLayout()
            let panel = try XCTUnwrap(controller.debugPanel)
            panel.appearance = NSAppearance(named: appearance)
            panel.contentView?.appearance = panel.appearance
            panel.setFrameOrigin(NSPoint(x: 240, y: 200))

            let backdropFrame = panel.frame.insetBy(dx: -80, dy: -80)
            let backdrop = NSWindow(
                contentRect: backdropFrame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            backdrop.level = .normal
            backdrop.backgroundColor = backdropColor
            backdrop.orderFrontRegardless()
            panel.orderFrontRegardless()
            controller.debugFlushLayout()
            RunLoop.current.run(until: Date().addingTimeInterval(0.45))

            // 1. Capture isolated panel alpha channel (`-l windowID`) to mathematically prove 0 edge clipping.
            let isolatedURL = directory.appendingPathComponent("\(name)-isolated.png")
            let p1 = Process()
            p1.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p1.arguments = ["-x", "-o", "-l", "\(panel.windowNumber)", isolatedURL.path]
            try p1.run()
            p1.waitUntilExit()
            XCTAssertEqual(p1.terminationStatus, 0)
            try assertBorderAlphaZero(imageURL: isolatedURL)

            // 2. Capture composited screen rect over the solid white/dark backdrop for visual QA!
            let screenH = (NSScreen.main ?? NSScreen.screens.first)?.frame.height ?? 1080
            let captureRect = backdropFrame.insetBy(dx: 20, dy: 20)
            let cgY = screenH - captureRect.maxY
            let regionArg = "\(Int(captureRect.minX)),\(Int(cgY)),\(Int(captureRect.width)),\(Int(captureRect.height))"
            let compositeURL = directory.appendingPathComponent("\(name)-composite.png")
            let p2 = Process()
            p2.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p2.arguments = ["-x", "-R", regionArg, compositeURL.path]
            try p2.run()
            p2.waitUntilExit()
            XCTAssertEqual(p2.terminationStatus, 0)

            controller.hide(animated: false)
            backdrop.orderOut(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        try captureScenario(name: "hud-compact-light-on-white", messages: [], appearance: .aqua, backdropColor: .white)
        try captureScenario(name: "hud-expanded-light-on-white", messages: messages, appearance: .aqua, backdropColor: .white)
        try captureScenario(name: "hud-expanded-dark-on-dark", messages: messages, appearance: .darkAqua, backdropColor: NSColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0))
        try captureScenario(name: "hud-compact-dark-on-white", messages: [], appearance: .darkAqua, backdropColor: .white)
    }
}
