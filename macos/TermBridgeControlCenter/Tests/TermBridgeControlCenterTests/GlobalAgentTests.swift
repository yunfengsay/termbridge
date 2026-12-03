import AppKit
import SwiftUI
import XCTest
@testable import TermBridgeControlCenter

final class GlobalAgentTests: XCTestCase {
    func testParseModelsOutputStripsSpinnerAndDeduplicates() {
        let raw = "\r⠋ Fetching available models...\r⠙ Fetching available models...\rgemini-4-neon-high             Gemini 4 Neon (High)\n" +
            "gemini-4-hydrogen-medium       Gemini 4 Hydrogen (Medium)\n" +
            "gemini-4-neon-high             Gemini 4 Neon (High)\n" +
            "claude-opus-5-5-high           Claude Opus 5.5 (High)\n"
        let models = GlobalAgentModelOption.parseModelsOutput(raw)
        XCTAssertEqual(models.map(\.slug), [
            "gemini-4-neon-high",
            "gemini-4-hydrogen-medium",
            "claude-opus-5-5-high",
        ])
        XCTAssertEqual(models[1].shortLabel, "Hydrogen")
    }

    func testHookParserDecodesOfficialAntigravityHooks() {
        let start = GlobalAgentHookParser.parseLine(
            #"{"hook":"SessionStart","payload":{"conversationId":"conv-1","transcriptPath":"/tmp/t.jsonl","modelName":"gemini-4-neon-high"}}"#
        )
        XCTAssertEqual(start, .sessionStart(conversationID: "conv-1", transcriptPath: "/tmp/t.jsonl", modelName: "gemini-4-neon-high"))

        let preTool = GlobalAgentHookParser.parseLine(
            #"{"hook":"PreToolUse","payload":{"stepIdx":7,"conversationId":"conv-1","transcriptPath":"/tmp/t.jsonl","toolCall":{"name":"run_command","args":{"CommandLine":"herdr pane list"}}}}"#
        )
        XCTAssertEqual(preTool, .preToolUse(stepIdx: 7, name: "run_command", summary: "herdr pane list", conversationID: "conv-1", transcriptPath: "/tmp/t.jsonl"))

        let postTool = GlobalAgentHookParser.parseLine(
            #"{"hook":"PostToolUse","payload":{"stepIdx":7,"conversationId":"conv-1","transcriptPath":"/tmp/t.jsonl","error":"","toolCall":{"name":"run_command","args":{}}}}"#
        )
        XCTAssertEqual(postTool, .postToolUse(stepIdx: 7, name: "run_command", error: nil, conversationID: "conv-1", transcriptPath: "/tmp/t.jsonl"))

        let stop = GlobalAgentHookParser.parseLine(
            #"{"hook":"Stop","payload":{"conversationId":"conv-1","transcriptPath":"/tmp/t.jsonl","terminationReason":"model_stop","error":"","fullyIdle":true,"continuationActive":false}}"#
        )
        XCTAssertEqual(stop, .stop(conversationID: "conv-1", transcriptPath: "/tmp/t.jsonl", terminationReason: "model_stop", error: nil, fullyIdle: true, continuationActive: false))

        let bgStop = GlobalAgentHookParser.parseLine(
            #"{"hook":"Stop","payload":{"conversationId":"conv-1","terminationReason":"NO_TOOL_CALL","fullyIdle":false,"continuationActive":false}}"#
        )
        XCTAssertEqual(bgStop, .stop(conversationID: "conv-1", transcriptPath: nil, terminationReason: "NO_TOOL_CALL", error: nil, fullyIdle: false, continuationActive: false))
        XCTAssertTrue(GlobalAgentHookParser.isForegroundTerminalStop(fullyIdle: false, continuationActive: false, terminationReason: "NO_TOOL_CALL"))
        XCTAssertFalse(GlobalAgentHookParser.isForegroundTerminalStop(fullyIdle: false, continuationActive: true, terminationReason: "NO_TOOL_CALL"))

        let preInv = GlobalAgentHookParser.parseLine(
            #"{"hook":"PreInvocation","payload":{"conversationId":"conv-1","invocationNum":0,"initialNumSteps":56}}"#
        )
        XCTAssertEqual(preInv, .preInvocation(conversationID: "conv-1", transcriptPath: nil, invocationNum: 0, initialNumSteps: 56))

        XCTAssertEqual(GlobalAgentHookParser.parseLine("not-json"), .ignored)
    }

    func testTranscriptDecoderExtractsOnlyNewTurnAssistantReplies() {
        let jsonl = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"first question"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"first answer","model":"gemini-4-neon"}
        {"step_index":2,"type":"USER_INPUT","status":"DONE","content":"second question"}
        {"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"run_command"}]}
        {"step_index":4,"type":"GENERIC","status":"DONE","content":"pane list output"}
        {"step_index":5,"type":"PLANNER_RESPONSE","status":"DONE","content":"第二轮回复正文"}
        """
        let entries = GlobalAgentTranscriptDecoder.parseLines(jsonl)
        XCTAssertEqual(entries.count, 6)
        XCTAssertEqual(GlobalAgentTranscriptDecoder.maxStepIndex(in: entries), 5)
        XCTAssertEqual(GlobalAgentTranscriptDecoder.assistantReplyText(from: entries, afterStepIndex: 1), "第二轮回复正文")
    }

    func testWorkspaceHooksInstallIsolatedHooksJsonAndExecutableScript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hooks-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }

        try GlobalAgentWorkspaceHooks.ensureInstalled(in: dir)
        let hooksJSON = dir.appendingPathComponent(".agents/hooks.json")
        let script = dir.appendingPathComponent(".agents/tb-hook.sh")
        XCTAssertTrue(FileManager.default.fileExists(atPath: hooksJSON.path))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))

        let scriptBody = try String(contentsOf: script, encoding: .utf8)
        XCTAssertFalse(scriptBody.contains("injectSteps"), "Context must be delivered in User Prompt, not hook systemMessage")

        let data = try Data(contentsOf: hooksJSON)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entry = try XCTUnwrap(parsed["termbridge-global-orchestrator"] as? [String: Any])
        // Flat handler schema per Antigravity Hooks spec.
        for key in ["SessionStart", "PreInvocation", "PostInvocation", "Stop"] {
            let handlers = try XCTUnwrap(entry[key] as? [[String: Any]], "Expected flat handler list for \(key)")
            XCTAssertEqual(handlers.first?["type"] as? String, "command", "\(key) must be a flat handler object")
            XCTAssertNil(handlers.first?["hooks"], "\(key) must NOT nest a grouped hooks wrapper")
        }
        // Grouped matcher schema for tool hooks.
        for key in ["PreToolUse", "PostToolUse"] {
            let groups = try XCTUnwrap(entry[key] as? [[String: Any]], "Expected grouped matcher list for \(key)")
            XCTAssertEqual(groups.first?["matcher"] as? String, "*")
            let nested = try XCTUnwrap(groups.first?["hooks"] as? [[String: Any]])
            XCTAssertEqual(nested.first?["type"] as? String, "command")
        }
    }

    func testComposeUserTurnPromptIncludesTBPeerAndRemoteHostContextOnFirstTurn() {
        let digest = "[TermBridge Live Agent Fleet | source=Mac mini | total=2 working=1 attention=0 done=1]"
        let turn1 = GlobalAgentContextBuilder.composeUserTurnPrompt(
            userPrompt: "我有多少 agent 在运行",
            compactFleetDigest: digest,
            sourceName: "studio-mac-mini.local",
            isRemoteHost: true,
            remoteHostID: "mac-demo-host-01",
            includeFullPlaybook: true,
            fleetDigestChanged: true
        )
        XCTAssertTrue(turn1.hasPrefix("我有多少 agent 在运行"))
        XCTAssertTrue(turn1.contains("tb peer list"))
        XCTAssertTrue(turn1.contains("tb peer exec --device"))
        XCTAssertTrue(turn1.contains("远端 Host「studio-mac-mini.local」"))
        XCTAssertTrue(turn1.contains(digest))

        let turn2Unchanged = GlobalAgentContextBuilder.composeUserTurnPrompt(
            userPrompt: "帮我看下第一个",
            compactFleetDigest: digest,
            sourceName: "studio-mac-mini.local",
            isRemoteHost: true,
            remoteHostID: "mac-demo-host-01",
            includeFullPlaybook: false,
            fleetDigestChanged: false
        )
        XCTAssertEqual(turn2Unchanged, "帮我看下第一个")

        let turn2Changed = GlobalAgentContextBuilder.composeUserTurnPrompt(
            userPrompt: "现在呢",
            compactFleetDigest: digest,
            sourceName: "studio-mac-mini.local",
            isRemoteHost: true,
            remoteHostID: "mac-demo-host-01",
            includeFullPlaybook: false,
            fleetDigestChanged: true
        )
        XCTAssertTrue(turn2Changed.contains(digest))
        XCTAssertFalse(turn2Changed.contains("[TermBridge 全局统筹指引]"))
    }

    func testExtractTurnTimelinePairsToolCallsWithCleanedGenericOutputs() {
        let jsonl = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"old"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"old answer"}
        {"step_index":2,"type":"USER_INPUT","status":"DONE","content":"查 peer"}
        {"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"我先查下在线设备：","tool_calls":[{"name":"run_command","args":{"CommandLine":"tb peer list"}}]}
        {"step_index":4,"type":"GENERIC","status":"DONE","content":"Created At: 2026-11-29T07:00:00Z\\nCompleted At: 2026-11-29T07:00:01Z\\nCommand exited with code 0.\\n\\nCommand output:\\n[{\\"deviceId\\":\\"mac-1\\"}]"}
        {"step_index":5,"type":"PLANNER_RESPONSE","status":"DONE","content":"当前有 1 台设备在线。"}
        """
        let entries = GlobalAgentTranscriptDecoder.parseLines(jsonl)
        let timeline = GlobalAgentTranscriptDecoder.extractTurnTimeline(from: entries, afterStepIndex: 1)
        XCTAssertEqual(timeline.replyText, "我先查下在线设备：\n\n当前有 1 台设备在线。")
        XCTAssertEqual(timeline.toolSteps.count, 1)
        XCTAssertEqual(timeline.toolSteps[0].summary, "tb peer list")
        XCTAssertEqual(timeline.toolSteps[0].state, "DONE")
        XCTAssertEqual(timeline.toolSteps[0].outputPreview, #"[{"deviceId":"mac-1"}]"#)
        XCTAssertFalse(timeline.toolSteps[0].isFailed)
    }

    func testPTYStreamExtractorStreamsLiveProseAndStripsTUIChrome() {
        let viewport = [
            "────────────────────────────────────",
            "> 我有多少 agent 在运行",
            "",
            "○ Thought for 2.1s (Checking fleet)",
            "● Ran 1 command (tb peer list) (ctrl+o to expand)",
            "",
            "  当前共有 16 个 Agent 在运行：",
            "  - 主程 (w2N:pC): working",
            "",
            "────────────────────────────────────",
            "> ",
            "────────────────────────────────────",
            "ctx ███··· 16.2% · 82 tok/s · gemini-weekly 65%",
        ]
        let snap = GlobalAgentPTYStreamExtractor.extract(viewportLines: viewport)
        XCTAssertEqual(snap.liveActivity, "Ran 1 command (tb peer list)")
        XCTAssertEqual(snap.liveProse, "当前共有 16 个 Agent 在运行：\n- 主程 (w2N:pC): working")
        XCTAssertEqual(
            GlobalAgentPTYStreamExtractor.mergeStreamingReply(committed: "", liveProse: snap.liveProse),
            "当前共有 16 个 Agent 在运行：\n- 主程 (w2N:pC): working"
        )
        XCTAssertEqual(
            GlobalAgentPTYStreamExtractor.mergeStreamingReply(
                committed: "当前共有 16 个 Agent 在运行：\n- 主程 (w2N:pC): working",
                liveProse: snap.liveProse
            ),
            "当前共有 16 个 Agent 在运行：\n- 主程 (w2N:pC): working"
        )

        // SwiftTerm null cells (code==0 / U+FFFD) before right-aligned agy status bar must NEVER leak as garbled prose.
        let rightAlignedNullFooter = [
            "────────────────────────────────────",
            "> canvas构建的怎么样了",
            "",
            "⠋ Thinking...",
            "────────────────────────────────────",
            "> ",
            "────────────────────────────────────",
            String(repeating: "\u{0000}", count: 38) + " auto · Gemini 4 Neon · xhigh",
            String(repeating: "\u{FFFD}", count: 38) + " auto · Gemini 4 Neon · xhigh",
        ]
        let cleanSnap = GlobalAgentPTYStreamExtractor.extract(viewportLines: rightAlignedNullFooter)
        XCTAssertNil(cleanSnap.liveProse, "Right-aligned status bar padded with null/replacement cells must be filtered as footer chrome")
    }

    func testEnrichFleetExtractsRealTaskAndFiltersChromeNoise() throws {
        let agents = [
            AgentRecord(
                sessionId: "herdr:w2N:pB",
                source: "herdr",
                name: "主程",
                workspace: "主程",
                paneId: "w2N:pB",
                agent: "agy",
                status: "working",
                preview: nil,
                lastSeenAt: 1_700_000_000_000,
                statusChangedAt: 1_700_000_000_000,
                present: true
            ),
            AgentRecord(
                sessionId: "herdr:w2A:p1",
                source: "herdr",
                name: "canvas-three-gpu",
                workspace: "canvas-three-gpu",
                paneId: "w2A:p1",
                agent: "codex",
                status: "done",
                preview: "Worked for 22m 52s • Nov 16 at 08:39",
                lastSeenAt: 1_700_000_000_000,
                statusChangedAt: 1_700_000_000_000,
                present: true
            ),
        ]
        let herdrSnap = Data("""
        {"result":{"snapshot":{"panes":[
          {"pane_id":"w2N:pB","cwd":"/Users/alice/code/canvas-three-gpu","terminal_title_stripped":"proxy && agy --dangerously-skip-permissions"},
          {"pane_id":"w2A:p1","cwd":"/Users/alice/code/canvas-three-gpu","terminal_title_stripped":"给画布增加标尺与网格对齐 | canvas-three-gpu","agent_session":{"value":"codex-sess-1"}}
        ]}}}
        """.utf8)
        let ctxJSON = Data("""
        {"records":[
          {"sessionId":"herdr:w2N:pB","preview":"Worked for 3m","context":"> 修复新粘贴画布浏览器闪动问题\\nBuild and test macOS Canvas.app (3/5)\\nctx ███··· 20.3% · 49 tok/s · gemini-weekly 68%"},
          {"sessionId":"herdr:w2A:p1","preview":"Worked for 22m 52s","context":"已完成标尺绘制与缩放刻度验证\\nWorked for 22m 52s"}
        ],"userMessages":[]}
        """.utf8)

        let enriched = GlobalAgentContextBuilder.enrichFleet(
            agents: agents,
            herdrSnapshotData: herdrSnap,
            contextJSONData: ctxJSON
        )
        XCTAssertEqual(enriched.count, 2)
        XCTAssertEqual(enriched[0].task, "修复新粘贴画布浏览器闪动问题")
        XCTAssertEqual(enriched[0].latest, "Build and test macOS Canvas.app (3/5)")
        XCTAssertEqual(enriched[1].task, "给画布增加标尺与网格对齐")
        XCTAssertEqual(enriched[1].latest, "已完成标尺绘制与缩放刻度验证")

        // Deterministic digest must not change across invocations when fleet is unchanged.
        let digest1 = GlobalAgentContextBuilder.buildCompactFleetDigest(entries: enriched, sourceName: "本机")
        let digest2 = GlobalAgentContextBuilder.buildCompactFleetDigest(entries: enriched, sourceName: "本机")
        XCTAssertEqual(digest1, digest2)
        XCTAssertTrue(digest1.contains("给画布增加标尺与网格对齐"))
        XCTAssertFalse(digest1.contains("Worked for 22m 52s"))
    }

    @MainActor
    func testInteractiveStreamDoesNotRetriggerTrustGateAfterReady() {
        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        runtime.inspectInteractiveStream("Do you trust the contents of this project?\r\n> Yes, I trust this folder\r\n")
        XCTAssertNotNil(runtime.interactiveGatePrompt)

        runtime.inspectInteractiveStream("Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\r\n")
        XCTAssertNil(runtime.interactiveGatePrompt)

        // Subsequent PTY output must NEVER re-trigger the trust gate even if old text was seen earlier.
        runtime.inspectInteractiveStream("Generating response for turn 2...\r\n")
        XCTAssertNil(runtime.interactiveGatePrompt)
    }

    func testPermissionModesMapToCorrectCLIFlagsAndHookDecisions() {
        XCTAssertEqual(GlobalAgentPermissionMode.yolo.cliArguments, ["--dangerously-skip-permissions"])
        XCTAssertEqual(GlobalAgentPermissionMode.yolo.preToolHookDecision, "allow")
        XCTAssertEqual(GlobalAgentPermissionMode.auto.cliArguments, ["--mode", "auto"])
        XCTAssertEqual(GlobalAgentPermissionMode.auto.preToolHookDecision, "")
        XCTAssertEqual(GlobalAgentPermissionMode.review.cliArguments, [])
        XCTAssertEqual(GlobalAgentPermissionMode.review.preToolHookDecision, "")
    }

    func testEnvironmentExcludesHostSecretsAndKeepsProxyAndTerm() {
        let env = GlobalAgentEnvironment.processEnvironment(
            base: [
                "HOME": "/tmp/fake-home",
                "PATH": "/usr/bin:/bin",
                "HTTPS_PROXY": "http://127.0.0.1:8888",
                "DASHSCOPE_API_KEY": "sk-secret-must-not-leak",
                "TB_SECRET": "top-secret-token",
                "TB_HERDR_SOCKET": "/tmp/custom-herdr.sock",
            ],
            homeDirectory: "/tmp/fake-home",
            includeSystemProxy: false
        )
        XCTAssertNil(env["DASHSCOPE_API_KEY"])
        XCTAssertNil(env["TB_SECRET"])
        XCTAssertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:8888")
        XCTAssertEqual(env["HERDR_SOCKET_PATH"], "/tmp/custom-herdr.sock")
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertTrue(env["PATH"]?.contains("/tmp/fake-home/.local/bin") == true)
    }

    @MainActor
    func testComposerPlaceholderHidesImmediatelyDuringIMEMarkedText() {
        let tv = GlobalAgentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        tv.placeholderText = "问问 TermBridge"
        XCTAssertTrue(tv.shouldDrawPlaceholder)

        tv.setMarkedText("zuiji", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(tv.hasMarkedText())
        XCTAssertFalse(tv.shouldDrawPlaceholder, "Placeholder must disappear immediately when IME marked text starts")

        tv.unmarkText()
        tv.string = ""
        XCTAssertTrue(tv.shouldDrawPlaceholder)

        tv.string = "最急"
        XCTAssertFalse(tv.shouldDrawPlaceholder)
    }

    func testHUDMetricsClampScaleBetweenHalfAndMax() {
        XCTAssertEqual(GlobalAgentHUDMetrics(scale: 0.2).scale, GlobalAgentHUDMetrics.minScale)
        XCTAssertEqual(GlobalAgentHUDMetrics(scale: 2.0).scale, GlobalAgentHUDMetrics.maxScale)
        let half = GlobalAgentHUDMetrics(scale: 0.5)
        let full = GlobalAgentHUDMetrics(scale: 1.0)
        XCTAssertEqual(half.cardWidth, round(full.cardWidth * 0.5))
        XCTAssertLessThan(half.inputFontSize, full.inputFontSize)
        XCTAssertLessThan(half.sendButtonSize, full.sendButtonSize)
        XCTAssertTrue(half.isCompactWidth)
    }

    @MainActor
    func testComposerPasteboardInterceptsScreenshotOnceAndStagesIntoWorkspace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-attach-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a valid 2x2 PNG in memory.
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))

        let pboard = NSPasteboard.withUniqueName()
        defer { pboard.releaseGlobally() }
        pboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setData(try XCTUnwrap(rep.tiffRepresentation), forType: .tiff)
        pboard.writeObjects([item])

        let tv = GlobalAgentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        tv.imagePasteboard = pboard
        var captured: [TerminalImageSource] = []
        tv.onAttachments = { captured = $0 }
        tv.paste(nil)

        XCTAssertEqual(captured.count, 1, "PNG+TIFF screenshot must be deduplicated into one attachment")
        let staged = try GlobalAgentRuntime.stageAttachments(captured, in: dir)
        XCTAssertEqual(staged.count, 1)
        XCTAssertTrue(staged[0].isImage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged[0].path))

        let prompt = GlobalAgentRuntime.composePromptWithAttachments(text: "", attachments: staged)
        XCTAssertTrue(prompt.contains(staged[0].path))
        XCTAssertTrue(prompt.contains("read_file"))
    }

    @MainActor
    func testFloatingPanelDismissesOnCommandWAndPerformClose() throws {
        let panel = FloatingOrchestratorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        var dismissCount = 0
        panel.onEscape = { dismissCount += 1 }

        let cmdW = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdW))
        XCTAssertEqual(dismissCount, 1)

        panel.performClose(nil)
        XCTAssertEqual(dismissCount, 2)
    }

    func testInstalledHookScriptRecordsRealSessionToolAndStopEvents() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hook-exec-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }

        try GlobalAgentWorkspaceHooks.ensureInstalled(in: dir)
        let script = dir.appendingPathComponent(".agents/tb-hook.sh")
        let eventsFile = dir.appendingPathComponent("events.jsonl")
        FileManager.default.createFile(atPath: eventsFile.path, contents: Data())

        func invokeHook(_ event: String, payload: String, preToolDecision: String = "allow") throws -> String {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [script.path, event]
            var env = ProcessInfo.processInfo.environment
            env["TB_GLOBAL_HOOK_EVENTS"] = eventsFile.path
            env["TB_GLOBAL_PRETOOL_DECISION"] = preToolDecision
            proc.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = Pipe()
            try proc.run()
            stdinPipe.fileHandleForWriting.write(Data(payload.utf8))
            try stdinPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "Hook \(event) should exit 0")
            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let startOut = try invokeHook(
            "SessionStart",
            payload: #"{"conversationId":"conv-live","transcriptPath":"/tmp/live.jsonl","modelName":"gemini-4-neon-high"}"#
        )
        XCTAssertEqual(startOut, "{}")

        let preToolOut = try invokeHook(
            "PreToolUse",
            payload: #"{"stepIdx":3,"conversationId":"conv-live","toolCall":{"name":"run_command","args":{"CommandLine":"tb peer list"}}}"#,
            preToolDecision: "allow"
        )
        XCTAssertEqual(preToolOut, #"{"decision":"allow"}"#)

        let postToolOut = try invokeHook(
            "PostToolUse",
            payload: #"{"stepIdx":3,"conversationId":"conv-live","error":"","toolCall":{"name":"run_command","args":{}}}"#
        )
        XCTAssertEqual(postToolOut, "{}")

        let stopOut = try invokeHook(
            "Stop",
            payload: #"{"conversationId":"conv-live","transcriptPath":"/tmp/live.jsonl","terminationReason":"NO_TOOL_CALL","fullyIdle":true}"#
        )
        XCTAssertEqual(stopOut, #"{"decision":"allow"}"#)

        // Empty stdin must also succeed cleanly without breaking JSONL.
        _ = try invokeHook("PostInvocation", payload: "")

        let raw = try String(contentsOf: eventsFile, encoding: .utf8)
        let lines = raw.components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 5, "All 5 hook invocations must append compact JSONL lines (never 0 bytes)")

        let parsed = lines.map(GlobalAgentHookParser.parseLine)
        XCTAssertEqual(parsed[0], .sessionStart(conversationID: "conv-live", transcriptPath: "/tmp/live.jsonl", modelName: "gemini-4-neon-high"))
        XCTAssertEqual(parsed[1], .preToolUse(stepIdx: 3, name: "run_command", summary: "tb peer list", conversationID: "conv-live", transcriptPath: nil))
        XCTAssertEqual(parsed[2], .postToolUse(stepIdx: 3, name: "run_command", error: nil, conversationID: "conv-live", transcriptPath: nil))
        XCTAssertEqual(parsed[3], .stop(conversationID: "conv-live", transcriptPath: "/tmp/live.jsonl", terminationReason: "NO_TOOL_CALL", error: nil, fullyIdle: true, continuationActive: false))
        XCTAssertEqual(parsed[4], .postInvocation(conversationID: nil, transcriptPath: nil, invocationNum: 0))

        // Massive lastUserInput payloads (e.g. 56-agent fleet digest) must be stripped so every
        // JSONL line stays well below POSIX PIPE_BUF (4 KiB) for atomic writes.
        let hugeInput = String(repeating: "A", count: 20_000)
        _ = try invokeHook(
            "Stop",
            payload: #"{"conversationId":"conv-live","terminationReason":"NO_TOOL_CALL","fullyIdle":true,"lastUserInput":""# + hugeInput + #""}"#
        )
        let afterHuge = try String(contentsOf: eventsFile, encoding: .utf8)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(afterHuge.count, 6)
        XCTAssertLessThan(afterHuge[5].utf8.count, 1024, "tb-hook.sh must strip huge lastUserInput to keep hook writes atomic")
    }

    func testByteOffsetHookReaderNeverDropsPartialLineMidWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hook-partial-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("hooks.jsonl")

        let line1 = #"{"hook":"PostInvocation","payload":{"conversationId":"c1","invocationNum":2}}"# + "\n"
        let partialStop = #"{"hook":"Stop","payload":{"conversationId":"c1","terminationReason":"NO_TOOL_CALL""#
        let restOfStop = #","fullyIdle":true}}"# + "\n"

        try Data((line1 + partialStop).utf8).write(to: url)
        let first = GlobalAgentHookParser.readCompleteLines(from: url, startingAt: 0)
        XCTAssertEqual(first.events, [.postInvocation(conversationID: "c1", transcriptPath: nil, invocationNum: 2)])
        XCTAssertEqual(first.nextByteOffset, UInt64(line1.utf8.count), "Must NOT advance past incomplete Stop line")

        // Finish flushing the Stop line and re-read from nextByteOffset: Stop must be delivered intact.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(restOfStop.utf8))
        try handle.close()

        let second = GlobalAgentHookParser.readCompleteLines(from: url, startingAt: first.nextByteOffset)
        XCTAssertEqual(second.events, [
            .stop(conversationID: "c1", transcriptPath: nil, terminationReason: "NO_TOOL_CALL", error: nil, fullyIdle: true, continuationActive: false)
        ])
    }

    func testFallbackCompletionDetectsTerminalTranscriptAndIdlePrompt() {
        let inProgressJSONL = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"查状态"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"我先查下","tool_calls":[{"name":"run_command","args":{"CommandLine":"tb ls"}}]}
        {"step_index":2,"type":"GENERIC","status":"DONE","content":"output"}
        """
        let inProgressEntries = GlobalAgentTranscriptDecoder.parseLines(inProgressJSONL)
        XCTAssertFalse(GlobalAgentTranscriptDecoder.isTurnCompletedInTranscript(entries: inProgressEntries, afterStepIndex: -1))

        let completedJSONL = inProgressJSONL + "\n" + #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","content":"| 项目 | 状态 |\n| --- | --- |\n| termbridge | 运行中 |"}"#
        let completedEntries = GlobalAgentTranscriptDecoder.parseLines(completedJSONL)
        XCTAssertTrue(GlobalAgentTranscriptDecoder.isTurnCompletedInTranscript(entries: completedEntries, afterStepIndex: -1))
        XCTAssertFalse(GlobalAgentTranscriptDecoder.isTurnCompletedInTranscript(entries: completedEntries, afterStepIndex: 3))

        let idleViewport = [
            "  当前共有 5 个 Agent 运行中。",
            "────────────────────────────────────",
            "> ",
            "────────────────────────────────────",
            "ctx ███··· 16.2% · 82 tok/s · gemini-weekly 65%",
        ]
        XCTAssertTrue(GlobalAgentPTYStreamExtractor.isIdleAtInputPrompt(viewportLines: idleViewport))

        let busySpinnerViewport = [
            "  ⠋ Running tb peer list...",
            "────────────────────────────────────",
            "> ",
            "────────────────────────────────────",
            "ctx ███··· 16.2% · esc to interrupt",
        ]
        XCTAssertFalse(GlobalAgentPTYStreamExtractor.isIdleAtInputPrompt(viewportLines: busySpinnerViewport))

        // Narrow 70-col wrapped footer + YOLO mode + placeholder prompt text must still be detected as idle.
        let wrappedYoloPlaceholderViewport = [
            "  需要我稍后拉 w2S:p1 的排查结果回来，直接说一声即可。",
            "──────────────────────────────────────────────────────────────────────",
            "> Ask anything...",
            "──────────────────────────────────────────────────────────────────────",
            "yolo · Gemini 4 Neon · xhigh",
            "ctx ░·············· 16.2% · 82 tok/s",
            "gemini-weekly 65.6% (4d20h)",
        ]
        XCTAssertTrue(GlobalAgentPTYStreamExtractor.isIdleAtInputPrompt(viewportLines: wrappedYoloPlaceholderViewport))

        // Verify all 3 defense-in-depth completion paths & safety guards.
        let now = Date()
        // Never finalize while an invocation or busy spinner is active.
        XCTAssertFalse(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: false, invocationInFlight: true,
            transcriptCompletedSince: now.addingTimeInterval(-5), pureTextPostInvocationAt: now.addingTimeInterval(-5),
            ptyIdleSince: now.addingTimeInterval(-5), isPTYIdleAtPrompt: true, hasPTYBusyIndicator: false
        ))
        XCTAssertFalse(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: false, invocationInFlight: false,
            transcriptCompletedSince: now.addingTimeInterval(-5), pureTextPostInvocationAt: now.addingTimeInterval(-5),
            ptyIdleSince: now.addingTimeInterval(-5), isPTYIdleAtPrompt: false, hasPTYBusyIndicator: true
        ))
        // Path 2a: transcript completed + PTY idle prompt (>= 1.2s).
        XCTAssertTrue(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: false, invocationInFlight: false,
            transcriptCompletedSince: now.addingTimeInterval(-1.3), pureTextPostInvocationAt: nil,
            ptyIdleSince: nil, isPTYIdleAtPrompt: true, hasPTYBusyIndicator: false
        ))
        // Path 2b: pure-text PostInvocation + terminal transcript (>= 2.0s) even if PTY chrome unrecognized.
        XCTAssertTrue(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: false, invocationInFlight: false,
            transcriptCompletedSince: now.addingTimeInterval(-2.1), pureTextPostInvocationAt: now.addingTimeInterval(-2.1),
            ptyIdleSince: nil, isPTYIdleAtPrompt: false, hasPTYBusyIndicator: false
        ))
        // Path 3: pure-PTY stable idle prompt (>= 2.5s) even if transcript discovery failed.
        XCTAssertTrue(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: false, invocationInFlight: false,
            transcriptCompletedSince: nil, pureTextPostInvocationAt: nil,
            ptyIdleSince: now.addingTimeInterval(-2.6), isPTYIdleAtPrompt: true, hasPTYBusyIndicator: false
        ))
        // Stale orphan running tool cannot deadlock a frozen idle PTY past 4.0s.
        XCTAssertFalse(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: true, invocationInFlight: false,
            transcriptCompletedSince: nil, pureTextPostInvocationAt: nil,
            ptyIdleSince: now.addingTimeInterval(-2.6), isPTYIdleAtPrompt: true, hasPTYBusyIndicator: false
        ))
        XCTAssertTrue(GlobalAgentTurnCompletionFallback.shouldFinalize(
            now: now, hasReplyText: true, hasRunningTools: true, invocationInFlight: false,
            transcriptCompletedSince: nil, pureTextPostInvocationAt: nil,
            ptyIdleSince: now.addingTimeInterval(-4.1), isPTYIdleAtPrompt: true, hasPTYBusyIndicator: false
        ))
    }

    @MainActor
    func testMarkdownParserSupportsGFMTablesHeadingsBlockquotesRulesAndTasks() {
        let md = """
        ## 运行中 Agent 总览

        > 共发现 **2** 个核心任务（来源：Mac mini）

        | Workspace | Pane ID | Agent | 任务摘要 |
        | :--- | :---: | :---: | ---: |
        | `canvas-three-gpu` | w2E:p19 | agy | 编辑 `arch-kernel.md` \\| 校验 |
        | termbridge | w2N:pB | **codex** | 完成发布 |

        ---

        - [x] 修复 `tb-hook.sh` 参数展开
        - [ ] 升级到 **0.3.43**
          - 嵌套子项说明
        1. 第一步验证
        """

        let blocks = GlobalAgentMarkdownCache.parse(md)
        XCTAssertGreaterThanOrEqual(blocks.count, 8)

        guard case .heading(_, let level, let headingText) = blocks[0] else {
            return XCTFail("Expected heading block at index 0, got \(blocks[0])")
        }
        XCTAssertEqual(level, 2)
        XCTAssertEqual(String(headingText.characters), "运行中 Agent 总览")

        guard case .blockquote(_, let quoteText) = blocks[1] else {
            return XCTFail("Expected blockquote at index 1, got \(blocks[1])")
        }
        XCTAssertTrue(String(quoteText.characters).contains("共发现 2 个核心任务"))

        guard case .table(_, let headers, let alignments, let rows) = blocks[2] else {
            return XCTFail("Expected GFM table block at index 2, got \(blocks[2])")
        }
        XCTAssertEqual(headers.map { String($0.characters) }, ["Workspace", "Pane ID", "Agent", "任务摘要"])
        XCTAssertEqual(alignments, [.leading, .center, .center, .trailing])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].map { String($0.characters) }, ["canvas-three-gpu", "w2E:p19", "agy", "编辑 arch-kernel.md | 校验"])
        XCTAssertEqual(rows[1].map { String($0.characters) }, ["termbridge", "w2N:pB", "codex", "完成发布"])

        guard case .rule = blocks[3] else {
            return XCTFail("Expected horizontal rule at index 3, got \(blocks[3])")
        }

        guard case .bullet(_, let i0, _, let c0, let t0) = blocks[4] else {
            return XCTFail("Expected checked task bullet at index 4")
        }
        XCTAssertEqual(i0, 0)
        XCTAssertEqual(c0, true)
        XCTAssertTrue(String(t0.characters).contains("tb-hook.sh"))

        guard case .bullet(_, _, _, let c1, _) = blocks[5] else {
            return XCTFail("Expected unchecked task bullet at index 5")
        }
        XCTAssertEqual(c1, false)

        guard case .bullet(_, let nestedIndent, _, _, _) = blocks[6] else {
            return XCTFail("Expected nested bullet at index 6")
        }
        XCTAssertEqual(nestedIndent, 1)

        guard case .bullet(_, _, let orderedMarker, _, _) = blocks[7] else {
            return XCTFail("Expected ordered list item at index 7")
        }
        XCTAssertEqual(orderedMarker, "1.")
    }

    @MainActor
    func testMarkdownHUDRendersTableAndCompletedStateCleanly() throws {
        guard let outDir = ProcessInfo.processInfo.environment["TB_CAPTURE_HUD_SNAPSHOT_DIR"], !outDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hud-snap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let contextURL = dir.appendingPathComponent("context.json")
        try JSONSerialization.data(withJSONObject: ["generatedAt": 1_700_000_000_000, "records": []]).write(to: contextURL)
        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)

        let markdownSample = """
        ### 运行中 Agent 总览

        | Workspace | Pane ID | Agent | 当前任务 |
        | :--- | :---: | :---: | :--- |
        | `canvas-three-gpu` | `w2E:p19` | agy | 编辑 `arch-kernel.md` 并对齐渲染管线与内存约束 |
        | `termbridge` | `w2N:pB` | agy | 修复悬浮框 Markdown 表格排版与 Hook 结束判定 |

        > 远端设备状态已通过 `tb peer list` 实测确认。

        - [x] Hook `Stop` 事件准确结束流式状态
        - [ ] 升级至 `0.3.43` 客户端
        """

        let messages = [
            GlobalAgentMessage(role: .user, text: "看看还有哪些 agent 在运行？"),
            GlobalAgentMessage(
                role: .assistant,
                text: markdownSample,
                modelLabel: "Neon",
                durationSeconds: 3.4,
                isStreaming: false
            ),
        ]
        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: messages)
        let uiState = GlobalAgentHUDUIState(scale: 1.05)
        let draftState = GlobalAgentDraftState()

        for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let metrics = uiState.metrics
            let size = NSSize(width: metrics.panelWidth, height: metrics.expandedPanelHeight + 40)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearanceName)
            window.backgroundColor = appearanceName == .darkAqua ? NSColor(white: 0.10, alpha: 1) : NSColor(white: 0.94, alpha: 1)
            let root = GlobalAgentHUDRootView(
                model: model,
                runtime: runtime,
                uiState: uiState,
                draftState: draftState
            )
            let hosting = NSHostingView(rootView: root)
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.appearance = window.appearance
            window.contentView = hosting
            window.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                XCTFail("Failed to allocate bitmap rep for \(name)")
                continue
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let target = URL(fileURLWithPath: outDir).appendingPathComponent("hud-markdown-\(name).png")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: target)
        }
    }

    @MainActor
    func testRuntimeQueueSteerAndManualStopPauseSemantics() {
        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        let ctx = GlobalAgentTurnContext(agents: [], sourceName: "本机")

        // 1. Empty submission rejected (returns false so caller never clears draft)
        XCTAssertFalse(runtime.submitOrEnqueue("   ", context: ctx))
        XCTAssertFalse(runtime.isStreaming)

        // 2. First turn starts streaming
        XCTAssertTrue(runtime.submitOrEnqueue("第一条任务", context: ctx))
        XCTAssertTrue(runtime.isStreaming)
        XCTAssertTrue(runtime.drawerSignal.isStreaming)
        XCTAssertEqual(runtime.messages.count, 2)
        XCTAssertTrue(runtime.queueState.items.isEmpty)

        // 3. Submitting while streaming enqueues (never swallowed!)
        XCTAssertTrue(runtime.submitOrEnqueue("第二条排队", context: ctx))
        XCTAssertTrue(runtime.submitOrEnqueue("第三条排队", context: ctx))
        XCTAssertEqual(runtime.queueState.items.count, 2)
        XCTAssertEqual(runtime.queueState.items.map(\.text), ["第二条排队", "第三条排队"])

        // 4. Completing active turn automatically drains FIFO item #1
        runtime.debugCompleteActiveTurn(replyText: "第一条回复")
        XCTAssertTrue(runtime.isStreaming, "Next queued item should auto-start")
        XCTAssertEqual(runtime.queueState.items.count, 1)
        XCTAssertEqual(runtime.messages.count, 4)
        XCTAssertEqual(runtime.messages[2].text, "第二条排队")

        // 5. Manual Stop pauses remaining queue instead of auto-sending item #2!
        runtime.stop()
        XCTAssertFalse(runtime.isStreaming)
        XCTAssertTrue(runtime.queueState.isPaused, "Manual stop must pause queue so remaining items don't fire unexpectedly")
        XCTAssertEqual(runtime.queueState.items.count, 1)

        // 6. Resuming queue starts the paused item
        runtime.resumeQueue(context: ctx)
        XCTAssertTrue(runtime.isStreaming)
        XCTAssertFalse(runtime.queueState.isPaused)
        XCTAssertEqual(runtime.queueState.items.count, 0)
        XCTAssertEqual(runtime.messages[4].text, "第三条排队")

        // 7. Immediate steer (Cmd+Enter) interrupts active turn and starts steered prompt right away
        XCTAssertTrue(runtime.steerNow("紧急插队指令", context: ctx))
        XCTAssertTrue(runtime.isStreaming)
        XCTAssertEqual(runtime.messages[5].text, "（已中断，切换至插队指令）")
        XCTAssertEqual(runtime.messages[6].text, "紧急插队指令")

        // 8. Queue edit pop removes item and returns original text/attachments
        XCTAssertTrue(runtime.submitOrEnqueue("待修改内容", context: ctx))
        let queuedID = runtime.queueState.items[0].id
        let popped = runtime.removeQueuedItem(id: queuedID)
        XCTAssertEqual(popped?.text, "待修改内容")
        XCTAssertTrue(runtime.queueState.items.isEmpty)
    }

    @MainActor
    func testComposerDispatchesEnterVsCmdEnterSteerVsCmdDotStop() throws {
        let tv = GlobalAgentTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
        var sendCount = 0
        var steerCount = 0
        var stopCount = 0
        tv.onSend = { sendCount += 1 }
        tv.onSteerSend = { steerCount += 1 }
        tv.onStop = { stopCount += 1 }

        let enterEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        tv.keyDown(with: enterEvent)
        XCTAssertEqual(sendCount, 1)
        XCTAssertEqual(steerCount, 0)

        let cmdEnterEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        tv.keyDown(with: cmdEnterEvent)
        XCTAssertEqual(sendCount, 1)
        XCTAssertEqual(steerCount, 1)

        let cmdDotEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: ".", charactersIgnoringModifiers: ".",
            isARepeat: false, keyCode: 47
        ))
        tv.keyDown(with: cmdDotEvent)
        XCTAssertEqual(stopCount, 1)

        // IME marked text must suppress Enter submit
        tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.keyDown(with: enterEvent)
        XCTAssertEqual(sendCount, 1, "IME marked text must prevent premature Enter send")
    }

    func testMergedToolGroupSummaryFormatsRunningSingleMultiAndFailedStates() {
        let runningSteps = [
            GlobalAgentToolStep(id: "1", stepIndex: 1, name: "run_command", state: "DONE", summary: "tb peer list", durationSeconds: 0.4),
            GlobalAgentToolStep(id: "2", stepIndex: 2, name: "run_command", state: "ACTIVE", summary: "herdr pane read w2E:p19"),
        ]
        let runSummary = GlobalAgentToolGroupSummary.build(steps: runningSteps, messageIsStreaming: true)
        XCTAssertTrue(runSummary.isRunning)
        XCTAssertEqual(runSummary.headline, "正在执行 · herdr pane read w2E:p19")
        XCTAssertEqual(runSummary.trailingLabel, "1/2")

        let singleDone = GlobalAgentToolGroupSummary.build(steps: [runningSteps[0]], messageIsStreaming: false)
        XCTAssertFalse(singleDone.isRunning)
        XCTAssertEqual(singleDone.headline, "已调用 1 个工具 · tb peer list")
        XCTAssertEqual(singleDone.trailingLabel, "0.4s")

        let multiDone = GlobalAgentToolGroupSummary.build(steps: [
            GlobalAgentToolStep(id: "1", stepIndex: 1, name: "run_command", state: "DONE", summary: "tb peer list", durationSeconds: 0.4),
            GlobalAgentToolStep(id: "2", stepIndex: 2, name: "read_file", state: "DONE", summary: "LIVE_FLEET.json", durationSeconds: 0.2),
            GlobalAgentToolStep(id: "3", stepIndex: 3, name: "run_command", state: "DONE", summary: "herdr pane list", durationSeconds: 0.8),
        ], messageIsStreaming: false)
        XCTAssertEqual(multiDone.headline, "已调用 3 个工具")
        XCTAssertEqual(multiDone.trailingLabel, "1.4s")

        let multiWithFail = GlobalAgentToolGroupSummary.build(steps: [
            GlobalAgentToolStep(id: "1", stepIndex: 1, name: "run_command", state: "DONE", summary: "tb peer list", durationSeconds: 0.4),
            GlobalAgentToolStep(id: "2", stepIndex: 2, name: "run_command", state: "DONE", summary: "herdr pane read bad", error: "not found", durationSeconds: 0.3),
        ], messageIsStreaming: false)
        XCTAssertEqual(multiWithFail.failedCount, 1)
        XCTAssertEqual(multiWithFail.headline, "已调用 2 个工具 · 1 项失败")
        XCTAssertEqual(multiWithFail.trailingLabel, "0.7s")
    }

    @MainActor
    func testCaptureUnifiedHUDFeaturesSnapshots() throws {
        guard let outDir = ProcessInfo.processInfo.environment["TB_CAPTURE_HUD_SNAPSHOT_DIR"], !outDir.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-hud-unified-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let contextURL = dir.appendingPathComponent("context.json")
        try JSONSerialization.data(withJSONObject: ["generatedAt": 1_700_000_000_000, "records": []]).write(to: contextURL)
        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)

        // Populate realistic cross-device events across 本机 and homemini
        let now = Date()
        let t0 = now.addingTimeInterval(-14 * 60)
        let localWorking = AgentRecord(
            sessionId: "herdr:w1:p2", source: "herdr", name: "termbridge", workspace: "termbridge",
            paneId: "w1:p2", agent: "agy", status: "working", preview: "Compiling macOS release...",
            lastSeenAt: t0.timeIntervalSince1970 * 1000, statusChangedAt: t0.timeIntervalSince1970 * 1000, present: true
        )
        let miniWorking = AgentRecord(
            sessionId: "herdr:w2E:p19", source: "herdr", name: "canvas-three-gpu", workspace: "canvas-three-gpu",
            paneId: "w2E:p19", agent: "agy", status: "working", preview: "编辑 arch-kernel.md",
            lastSeenAt: t0.timeIntervalSince1970 * 1000, statusChangedAt: t0.timeIntervalSince1970 * 1000, present: true
        )
        let miniDone = AgentRecord(
            sessionId: "herdr:w2E:p19", source: "herdr", name: "canvas-three-gpu", workspace: "canvas-three-gpu",
            paneId: "w2E:p19", agent: "agy", status: "done", preview: "已完成 arch-kernel.md 渲染管线对齐并提交",
            lastSeenAt: now.timeIntervalSince1970 * 1000, statusChangedAt: now.timeIntervalSince1970 * 1000, present: true
        )
        let localAttention = AgentRecord(
            sessionId: "herdr:w1:p5", source: "herdr", name: "ios-client", workspace: "ios-client",
            paneId: "w1:p5", agent: "codex", status: "working", preview: "Running tests",
            lastSeenAt: t0.timeIntervalSince1970 * 1000, statusChangedAt: t0.timeIntervalSince1970 * 1000, present: true
        )
        let localAttentionBlocked = AgentRecord(
            sessionId: "herdr:w1:p5", source: "herdr", name: "ios-client", workspace: "ios-client",
            paneId: "w1:p5", agent: "codex", status: "approval", preview: "Allow run_command: git push origin main?",
            lastSeenAt: now.addingTimeInterval(-180).timeIntervalSince1970 * 1000,
            statusChangedAt: now.addingTimeInterval(-180).timeIntervalSince1970 * 1000, present: true
        )

        model.fleetEvents.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "local-1", isLocal: true, records: [localWorking, localAttention], now: t0)
        model.fleetEvents.ingestSnapshot(hostKey: "homemini", hostName: "homemini", profile: nil, hostID: "mini-1", isLocal: false, records: [miniWorking], now: t0)
        model.fleetEvents.ingestSnapshot(hostKey: "local", hostName: "本机", profile: nil, hostID: "local-1", isLocal: true, records: [localWorking, localAttentionBlocked], now: now.addingTimeInterval(-180))
        model.fleetEvents.ingestSnapshot(hostKey: "homemini", hostName: "homemini", profile: nil, hostID: "mini-1", isLocal: false, records: [miniDone], now: now.addingTimeInterval(-10))
        model.fleetEvents.tick(now: now)

        let toolSteps = [
            GlobalAgentToolStep(id: "t1", stepIndex: 1, name: "run_command", state: "DONE", summary: "tb peer list", durationSeconds: 0.4),
            GlobalAgentToolStep(id: "t2", stepIndex: 2, name: "run_command", state: "DONE", summary: "tb peer exec --device mac-1 -- herdr pane list", durationSeconds: 1.1),
            GlobalAgentToolStep(id: "t3", stepIndex: 3, name: "read_file", state: "DONE", summary: "LIVE_FLEET.json", durationSeconds: 0.2),
            GlobalAgentToolStep(id: "t4", stepIndex: 4, name: "read_file", state: "DONE", summary: "RECENT_EVENTS.json", durationSeconds: 0.1),
            GlobalAgentToolStep(id: "t5", stepIndex: 5, name: "run_command", state: "DONE", summary: "herdr pane read w2E:p19 --lines 40", durationSeconds: 1.6),
        ]

        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [
            GlobalAgentMessage(role: .user, text: "看看各台电脑当前有哪些进度和事件？"),
            GlobalAgentMessage(
                role: .assistant,
                text: "| 设备 | 会话 | 状态 |\n| :--- | :--- | :---: |\n| homemini | `canvas-three-gpu` | 已完成 |\n| 本机 | `ios-client` | 确认超时 |",
                modelLabel: "Neon",
                durationSeconds: 3.4,
                isStreaming: false,
                toolSteps: toolSteps
            ),
        ])
        // Start a live streaming turn + enqueue a follow-up + type a new draft so we capture:
        // 1) Live event banner  2) Merged 1-row tool group  3) Queue strip  4) Dual Stop+Queue buttons
        let ctx = model.makeGlobalAgentTurnContext()
        _ = runtime.submitOrEnqueue("帮我检查 ios-client 为什么卡在确认", context: ctx)
        _ = runtime.submitOrEnqueue("顺便看看 Mac mini 内存和磁盘", context: ctx)

        let draftState = GlobalAgentDraftState()
        draftState.text = "再帮我验收 canvas-three-gpu 的改动"

        func capture(tab: GlobalAgentHUDTab, filePrefix: String) throws {
            let uiState = GlobalAgentHUDUIState(scale: 1.0)
            uiState.tab = tab
            let m = uiState.metrics
            let extraH = m.eventBannerHeight + m.queueStripExtraHeight(itemCount: 1) + 12
            let size = NSSize(width: m.panelWidth, height: m.expandedPanelHeight + extraH)

            for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: size),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.appearance = NSAppearance(named: appearanceName)
                window.backgroundColor = appearanceName == .darkAqua ? NSColor(white: 0.10, alpha: 1) : NSColor(white: 0.94, alpha: 1)
                let root = GlobalAgentHUDRootView(
                    model: model,
                    runtime: runtime,
                    uiState: uiState,
                    draftState: draftState
                )
                let hosting = NSHostingView(rootView: root)
                hosting.frame = NSRect(origin: .zero, size: size)
                hosting.appearance = window.appearance
                window.contentView = hosting
                window.layoutIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
                hosting.layoutSubtreeIfNeeded()
                window.displayIfNeeded()

                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let target = URL(fileURLWithPath: outDir).appendingPathComponent("\(filePrefix)-\(name).png")
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try png.write(to: target)
            }
        }

        try capture(tab: .chat, filePrefix: "hud-unified-chat")
        try capture(tab: .events, filePrefix: "hud-unified-events")
    }

    @MainActor
    func testScrollingLongMarkdownHistoryWithWideTablesNeverHangs() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-scroll-repro-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let contextURL = dir.appendingPathComponent("context.json")
        try JSONSerialization.data(withJSONObject: ["generatedAt": 1_700_000_000_000, "records": []]).write(to: contextURL)
        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)

        let fourColTable = (["| Workspace | Pane | Agent | 任务摘要 |", "| :--- | :---: | :---: | :--- |"] + (1...10).map {
            "| `workspace-\($0)` | `w2E:p\($0)` | agy | 正在处理第 \($0) 个渲染管线与同步任务，确认测试输出 |"
        }).joined(separator: "\n")

        let fiveColTable = (["| 设备 | Workspace | Pane | Agent | 当前任务与进度 |", "| :--- | :--- | :---: | :---: | :--- |"] + (1...14).map {
            "| homemini | `project-\($0)` | `w3N:p\($0)` | codex | 正在编译与验证第 \($0) 组跨机同步逻辑与边界用例 |"
        }).joined(separator: "\n")

        let messages: [GlobalAgentMessage] = [
            GlobalAgentMessage(role: .user, text: "看看有哪些在跑"),
            GlobalAgentMessage(role: .assistant, text: "收到，正在查。"),
            GlobalAgentMessage(role: .user, text: "有几个？"),
            GlobalAgentMessage(role: .assistant, text: "一共 14 个。"),
            GlobalAgentMessage(role: .user, text: "详细列出来"),
            GlobalAgentMessage(role: .assistant, text: "### 第一次汇总\n\n" + fourColTable, modelLabel: "Neon", durationSeconds: 2.1),
            GlobalAgentMessage(role: .user, text: "帮我检查一下所有设备的详细任务和卡住情况"),
            GlobalAgentMessage(role: .assistant, text: "已检查本机和 homemini，大部分正常，下面整理完整跨机表格。", modelLabel: "Neon", durationSeconds: 1.5),
            GlobalAgentMessage(role: .user, text: "列出完整跨机表格"),
            GlobalAgentMessage(role: .assistant, text: "## 跨设备完整状态\n\n" + fourColTable + "\n\n### 五列明细\n\n" + fiveColTable, modelLabel: "Neon", durationSeconds: 4.8),
            GlobalAgentMessage(role: .user, text: "谢谢，再确认下最后一条"),
            GlobalAgentMessage(role: .assistant, text: "已确认最后一条完成并无报错。", modelLabel: "Neon", durationSeconds: 0.9),
        ]

        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: messages)
        let controller = GlobalAgentPanelController(model: model, runtime: runtime)
        controller.show()
        controller.debugFlushLayout()
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        controller.debugFlushLayout()

        // Find all NSScrollViews inside the HUD panel and verify:
        // 1) Chat opens scrolled to the bottom by default
        // 2) Scrolling across long multi-table history never oscillates document height or hangs.
        func findScrollViews(in view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let sv = view as? NSScrollView { found.append(sv) }
            for sub in view.subviews { found.append(contentsOf: findScrollViews(in: sub)) }
            return found
        }

        let scrollViews = controller.debugContentView.map { findScrollViews(in: $0) } ?? []
        let chatScroll = scrollViews.first { sv in
            let docH = sv.documentView?.frame.height ?? 0
            return docH > sv.contentSize.height + 20 && sv.hasVerticalScroller
        } ?? scrollViews.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }

        let sv = try XCTUnwrap(chatScroll, "Expected vertical chat NSScrollView")
        let doc = try XCTUnwrap(sv.documentView, "Expected documentView inside chat NSScrollView")
        let initialDocH = doc.frame.height
        let initialMaxY = max(0, initialDocH - sv.contentSize.height)
        let initialY = sv.contentView.bounds.minY
        XCTAssertGreaterThan(initialMaxY, 200, "Test history should overflow drawer height")
        XCTAssertGreaterThanOrEqual(
            initialY,
            initialMaxY - 30,
            "Global HUD chat must default to the bottom on open (got y=\(initialY), maxY=\(initialMaxY))"
        )

        var worstStepMs: Double = 0
        var observedHeights = Set<Int>()
        for i in stride(from: 20, through: 0, by: -1) {
            let targetY = (initialMaxY * CGFloat(i)) / 20.0
            let t0 = DispatchTime.now().uptimeNanoseconds
            sv.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            sv.reflectScrolledClipView(sv.contentView)
            controller.debugFlushLayout()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            worstStepMs = max(worstStepMs, ms)
            observedHeights.insert(Int(doc.frame.height.rounded()))
        }
        for i in 0...20 {
            let targetY = (initialMaxY * CGFloat(i)) / 20.0
            let t0 = DispatchTime.now().uptimeNanoseconds
            sv.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            sv.reflectScrolledClipView(sv.contentView)
            controller.debugFlushLayout()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            worstStepMs = max(worstStepMs, ms)
            observedHeights.insert(Int(doc.frame.height.rounded()))
        }
        print("SCROLL_REPRO initialY=\(Int(initialY))/\(Int(initialMaxY)) worstStepMs=\(worstStepMs) uniqueHeights=\(observedHeights.sorted())")
        XCTAssertEqual(observedHeights.count, 1, "Document height must stay 100% stable during scrolling (no LazyVStack height oscillation)")
        XCTAssertLessThan(worstStepMs, 100, "Scrolling through wide Markdown tables must stay fluid and never hang")
        controller.hide()
    }

    @MainActor
    func testLiveBottomViewportCaptureSurvivesUserScrollback() {
        _ = NSApplication.shared
        let view = GlobalAgentTerminalView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        let terminal = view.getTerminal()
        // Push > 40 lines so the buffer scrolls well past the 18-row viewport, ending with idle agy prompt.
        let history = (1...40).map { "historical line \($0)" }.joined(separator: "\r\n")
        let idleTail = "\r\n  最终回复已完成。\r\n────────────────────────────────────────\r\n>\r\n────────────────────────────────────────\r\nctx ░·············· 3.3% · 7.9 tok/s · gemini-weekly 80% (5d18h)"
        terminal.feed(text: history + idleTail)
        // Simulate the user scrolling all the way up to row 0 in the Terminal tab.
        terminal.buffer.yDisp = 0

        let liveBottom = GlobalAgentRuntime.captureLiveBottomLines(from: terminal)
        XCTAssertTrue(
            GlobalAgentPTYStreamExtractor.isIdleAtInputPrompt(viewportLines: liveBottom),
            "Live bottom probe must still detect idle `>` prompt even when user scrolled terminal up to yDisp=0; got: \(liveBottom)"
        )
    }

    @MainActor
    func testLiveGlobalAgentRuntimeCompletesMultiToolTurnCleanly() async throws {
        guard ProcessInfo.processInfo.environment["TB_GLOBAL_AGENT_LIVE_E2E"] == "1" else {
            throw XCTSkip("Opt in with TB_GLOBAL_AGENT_LIVE_E2E=1 to exercise real interactive agy CLI")
        }
        _ = NSApplication.shared
        let runtime = GlobalAgentRuntime(
            enableSubprocess: true,
            historyURL: nil,
            workspaceURL: GlobalAgentWorkspaceHooks.defaultWorkspaceURL()
        )
        defer { runtime.shutdown() }
        runtime.selectModel("gemini-3.8-flash-medium")
        let ctx = GlobalAgentTurnContext(agents: [], sourceName: "Live E2E")
        let accepted = runtime.submitOrEnqueue(
            "请用 run_command 执行 echo GLOBAL_LIVE_OK，然后只回复一句话：已完成验证。",
            context: ctx
        )
        XCTAssertTrue(accepted)
        XCTAssertTrue(runtime.isStreaming)

        let deadline = Date().addingTimeInterval(45)
        while runtime.isStreaming && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(runtime.isStreaming, "Live multi-tool turn must exit streaming cleanly; status=\(runtime.activeStatusText ?? "nil")")
        XCTAssertNil(runtime.activeStatusText)
        let lastAssistant = try XCTUnwrap(runtime.messages.last(where: { $0.role == .assistant }))
        XCTAssertFalse(lastAssistant.isStreaming)
        XCTAssertNotNil(lastAssistant.durationSeconds)
        XCTAssertFalse(lastAssistant.toolSteps.contains(where: \.isRunning), "All tool steps must be marked DONE")
        XCTAssertFalse(lastAssistant.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @MainActor
    func testReactiveBackgroundTaskWakeupRelaysReplyCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-reactive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptURL = dir.appendingPathComponent("transcript.jsonl")
        let turn1Lines = [
            #"{"step_index":114,"type":"GENERIC","status":"RUNNING","content":"Tool is running as a background task"}"#,
            #"{"step_index":115,"type":"PLANNER_RESPONSE","status":"DONE","content":"已发给本机 termbridge (w2S:p1)，出结果后马上转述给你。"}"#,
        ].joined(separator: "\n") + "\n"
        try turn1Lines.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        var relayedReplies: [String] = []
        runtime.onBackgroundReplyCompleted = { relayedReplies.append($0.text) }
        runtime.debugSetTranscriptPath(transcriptURL.path)

        let ctx = GlobalAgentTurnContext(agents: [], sourceName: "本机")
        XCTAssertTrue(runtime.submitOrEnqueue("问下 termbridge 能不能融入菜单栏", context: ctx))
        runtime.debugApplyHookEvent(.preInvocation(conversationID: "c1", transcriptPath: transcriptURL.path, invocationNum: 0, initialNumSteps: 114))
        runtime.debugApplyHookEvent(.postInvocation(conversationID: "c1", transcriptPath: transcriptURL.path, invocationNum: 0))
        runtime.debugApplyHookEvent(.stop(conversationID: "c1", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: false, continuationActive: false))

        // Turn 1 finished cleanly, leaving background wait active without blocking the user.
        XCTAssertFalse(runtime.isStreaming)
        XCTAssertTrue(runtime.hasBackgroundTaskRunning)
        XCTAssertTrue(runtime.drawerSignal.hasBackgroundTaskRunning)
        XCTAssertFalse(runtime.hasUnreadReply)
        XCTAssertEqual(runtime.messages.count, 2)
        XCTAssertEqual(runtime.messages[1].text, "已发给本机 termbridge (w2S:p1)，出结果后马上转述给你。")

        // Later, background task completes and agy wakes up autonomously (steps 116..121).
        let turn2Lines = turn1Lines + [
            #"{"step_index":116,"type":"SYSTEM_MESSAGE","status":"DONE","content":"Task finished"}"#,
            #"{"step_index":118,"type":"GENERIC","status":"DONE","content":"herdr pane read w2S:p1"}"#,
            #"{"step_index":121,"type":"PLANNER_RESPONSE","status":"DONE","content":"termbridge 评估结论：完全可行，建议在菜单栏底部放紧凑输入框并支持内联对话。"}"#,
        ].joined(separator: "\n") + "\n"
        try turn2Lines.write(to: transcriptURL, atomically: true, encoding: .utf8)

        runtime.debugApplyHookEvent(.preInvocation(conversationID: "c1", transcriptPath: transcriptURL.path, invocationNum: 0, initialNumSteps: 116))
        XCTAssertTrue(runtime.isStreaming, "Unsolicited reactive PreInvocation must open a live assistant turn")
        XCTAssertEqual(runtime.messages.count, 3)

        runtime.debugApplyHookEvent(.preToolUse(stepIdx: 118, name: "run_command", summary: "herdr pane read w2S:p1", conversationID: "c1", transcriptPath: transcriptURL.path))
        runtime.debugApplyHookEvent(.postToolUse(stepIdx: 118, name: "run_command", error: nil, conversationID: "c1", transcriptPath: transcriptURL.path))
        runtime.debugApplyHookEvent(.postInvocation(conversationID: "c1", transcriptPath: transcriptURL.path, invocationNum: 1))
        runtime.debugApplyHookEvent(.stop(conversationID: "c1", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: true, continuationActive: false))

        XCTAssertFalse(runtime.isStreaming)
        XCTAssertFalse(runtime.hasBackgroundTaskRunning)
        XCTAssertTrue(runtime.hasUnreadReply)
        XCTAssertTrue(runtime.drawerSignal.hasUnreadReply)
        XCTAssertEqual(runtime.messages.count, 3)
        XCTAssertEqual(runtime.messages[2].role, .assistant)
        XCTAssertEqual(runtime.messages[2].text, "termbridge 评估结论：完全可行，建议在菜单栏底部放紧凑输入框并支持内联对话。")
        XCTAssertFalse(runtime.messages[2].text.contains("出结果后马上转述给你"), "Reactive turn must NOT replay Turn 1 text")
        XCTAssertEqual(runtime.messages[2].toolSteps.count, 1)
        XCTAssertEqual(relayedReplies, ["termbridge 评估结论：完全可行，建议在菜单栏底部放紧凑输入框并支持内联对话。"])

        runtime.markRepliesRead()
        XCTAssertFalse(runtime.hasUnreadReply)

        // Trailing duplicate Stop with no new transcript step must NOT create a ghost bubble.
        runtime.debugApplyHookEvent(.stop(conversationID: "c1", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: true, continuationActive: false))
        XCTAssertEqual(runtime.messages.count, 3)
        XCTAssertFalse(runtime.hasUnreadReply)
    }

    @MainActor
    func testReactiveWakeupRecoveredWhenPreInvocationMissed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-reactive-miss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptURL = dir.appendingPathComponent("transcript.jsonl")
        let turn1 = #"{"step_index":10,"type":"PLANNER_RESPONSE","status":"DONE","content":"第一轮完成，后台等待中。"}"# + "\n"
        try turn1.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        runtime.debugSetTranscriptPath(transcriptURL.path)
        let ctx = GlobalAgentTurnContext(agents: [], sourceName: "本机")
        XCTAssertTrue(runtime.submitOrEnqueue("派发任务", context: ctx))
        runtime.debugApplyHookEvent(.stop(conversationID: "c2", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: false, continuationActive: false))
        XCTAssertEqual(runtime.messages.count, 2)
        XCTAssertTrue(runtime.hasBackgroundTaskRunning)

        // PreInvocation missed; only transcript write + final Stop arrives.
        let turn2 = turn1 + #"{"step_index":12,"type":"PLANNER_RESPONSE","status":"DONE","content":"后台结果已收到并转述完成。"}"# + "\n"
        try turn2.write(to: transcriptURL, atomically: true, encoding: .utf8)
        runtime.debugApplyHookEvent(.stop(conversationID: "c2", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: true, continuationActive: false))

        XCTAssertEqual(runtime.messages.count, 3)
        XCTAssertEqual(runtime.messages[2].text, "后台结果已收到并转述完成。")
        XCTAssertFalse(runtime.hasBackgroundTaskRunning)
        XCTAssertTrue(runtime.hasUnreadReply)
    }

    @MainActor
    func testSharedGlobalAgentDraftAcrossControlCenterAndFloatingHUD() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-shared-draft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let contextURL = dir.appendingPathComponent("context.json")
        try Data(#"{"generatedAt":1700000000000,"records":[]}"#.utf8).write(to: contextURL)

        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)
        model.globalAgentDraft.text = "帮我看下本机所有 Agent"
        XCTAssertTrue(model.sendGlobalAgentDraft())
        XCTAssertEqual(model.globalAgentDraft.text, "")
        XCTAssertTrue(model.globalAgent.isStreaming)
        XCTAssertEqual(model.globalAgent.messages.count, 2)

        // Draft typed while streaming enqueues cleanly and can be popped back for editing.
        model.globalAgentDraft.text = "顺便检查远端 Mac"
        XCTAssertTrue(model.sendGlobalAgentDraft())
        XCTAssertEqual(model.globalAgent.queueState.items.count, 1)
        let queuedID = try XCTUnwrap(model.globalAgent.queueState.items.first?.id)
        model.editQueuedGlobalAgentItem(queuedID)
        XCTAssertEqual(model.globalAgentDraft.text, "顺便检查远端 Mac")
        XCTAssertTrue(model.globalAgent.queueState.items.isEmpty)

        // Steer clears draft and interrupts active turn cleanly.
        XCTAssertTrue(model.steerGlobalAgentDraft())
        XCTAssertEqual(model.globalAgentDraft.text, "")
        XCTAssertEqual(model.globalAgent.messages.last(where: { $0.role == .user })?.text, "顺便检查远端 Mac")
    }

    @MainActor
    func testMenuBarRightClickEventDetectionAndContextMenuItems() throws {
        _ = NSApplication.shared
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        let ctrlLeftClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        let plainLeftClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))

        XCTAssertTrue(MacMenuBarController.isContextMenuEvent(rightClick))
        XCTAssertTrue(MacMenuBarController.isContextMenuEvent(ctrlLeftClick))
        XCTAssertFalse(MacMenuBarController.isContextMenuEvent(plainLeftClick))
        XCTAssertFalse(MacMenuBarController.isContextMenuEvent(nil))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-menubar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let contextURL = dir.appendingPathComponent("context.json")
        try Data(#"{"generatedAt":1700000000000,"records":[]}"#.utf8).write(to: contextURL)
        let model = ControlCenterModel(contextURL: contextURL, profiles: [], startServices: false)

        let controller = MacMenuBarController(model: model)
        defer { controller.invalidate() }
        let menu = controller.buildContextMenu()
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertTrue(titles.contains("打开 TermBridge"))
        XCTAssertTrue(titles.contains("全局助手对话"))
        XCTAssertTrue(titles.contains("独立悬浮窗"))
        XCTAssertTrue(titles.contains("设置…"))
        XCTAssertTrue(titles.contains("检查更新…"))
        XCTAssertTrue(titles.contains("退出 TermBridge"))
        let quitItem = try XCTUnwrap(menu.items.first(where: { $0.title == "退出 TermBridge" }))
        XCTAssertEqual(quitItem.keyEquivalent, "q")

        // Verify arrowless panel anchoring centers beneath status icon and clamps inside visible screen edges.
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let centered = MacMenuBarController.frameForPanel(
            size: MacMenuBarController.panelSize,
            anchorRectInScreen: NSRect(x: 900, y: 875, width: 48, height: 25),
            visibleFrame: visible
        )
        XCTAssertEqual(centered.origin.x, 719)
        XCTAssertEqual(centered.maxY, 869)

        let rightClamped = MacMenuBarController.frameForPanel(
            size: MacMenuBarController.panelSize,
            anchorRectInScreen: NSRect(x: 1390, y: 875, width: 48, height: 25),
            visibleFrame: visible
        )
        XCTAssertEqual(rightClamped.maxX, 1432)
        XCTAssertEqual(rightClamped.maxY, 869)
    }

    func testPTYStreamExtractorCompletelyHidesInjectedTermBridgeContext() {
        // Case 1: Full injected context echoed after user's prompt before model finishes replying.
        let echoedViewport = [
            "> 几个在运行",
            "",
            "  [TermBridge Context]",
            "  当前客户端连接模式：本机 Host（本机）。可直接使用本机 herdr。",
            "",
            "  [TermBridge Live Agent Fleet | source=本机 | total=4 working=1]",
            "  1. [working] w32:p1 | ws=codex性能 | codex",
            "  [/TermBridge Live Agent Fleet]",
            "",
            "  [TermBridge 全局统筹指引]",
            "  你是 TermBridge macOS 全局统筹助手",
            "  [/TermBridge 全局统筹指引]",
            "  [/TermBridge Context]",
            "  当前共有 1 个 Agent 正在运行。",
            "────────────────────────────────────────",
            ">",
        ]
        let snap1 = GlobalAgentPTYStreamExtractor.extract(viewportLines: echoedViewport)
        XCTAssertEqual(snap1.liveProse, "当前共有 1 个 Agent 正在运行。")
        XCTAssertFalse(snap1.liveProse?.contains("TermBridge Context") ?? false)
        XCTAssertFalse(snap1.liveProse?.contains("Live Agent Fleet") ?? false)
        XCTAssertFalse(snap1.liveProse?.contains("全局统筹指引") ?? false)

        // Case 2: Prompt + opening tag still scrolling (no reply yet) -> liveProse must stay nil!
        let stillEchoingViewport = [
            "> 几个在运行",
            "  [TermBridge Context]",
            "  当前客户端连接模式：本机 Host（本机）",
            "  [TermBridge Live Agent Fleet | source=本机 | total=4 working=1]",
            "  1. [working] w32:p1 | ws=codex性能 | codex",
            "  [/TermBridge Live Agent Fleet]",
            "  [/TermBridge Context]",
            "────────────────────────────────────────",
            "⠋ Thinking… (esc to cancel)",
        ]
        let snap2 = GlobalAgentPTYStreamExtractor.extract(viewportLines: stillEchoingViewport)
        XCTAssertNil(snap2.liveProse, "Injected TermBridge context echo must never leak as liveProse")

        // Case 3: Top-truncated viewport where opening tag scrolled off above the viewport.
        let topTruncatedViewport = [
            "> 几个在运行",
            "  3. 精准干预会话（注意区分本机与远端）：",
            "  4. 回答原则：中文简明直答，明确标出 workspace",
            "  [/TermBridge 全局统筹指引]",
            "  [/TermBridge Context]",
            "  共 4 个 Agent 正在运行。",
            "────────────────────────────────────────",
            ">",
        ]
        let snap3 = GlobalAgentPTYStreamExtractor.extract(viewportLines: topTruncatedViewport)
        XCTAssertEqual(snap3.liveProse, "共 4 个 Agent 正在运行。")
    }

    @MainActor
    func testResumedConversationDoesNotReplayPriorTurnToolSteps() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-resume-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptURL = dir.appendingPathComponent("transcript.jsonl")
        let priorHistory = [
            #"{"step_index":6,"type":"PLANNER_RESPONSE","status":"DONE","content":"","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}"#,
            #"{"step_index":7,"type":"GENERIC","status":"DONE","content":"Command exited with code 1.\nERROR: old failure"}"#,
            #"{"step_index":121,"type":"PLANNER_RESPONSE","status":"DONE","content":"上一轮旧回复"}"#,
            #"{"step_index":123,"type":"USER_INPUT","status":"DONE","content":"几个在运行"}"#,
            #"{"step_index":124,"type":"PLANNER_RESPONSE","status":"DONE","content":"当前共有 4 个 Agent 在运行。"}"#,
        ].joined(separator: "\n") + "\n"
        try priorHistory.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let runtime = GlobalAgentRuntime(enableSubprocess: false, historyURL: nil, initialMessages: [])
        runtime.debugSetTranscriptPath(transcriptURL.path)
        let ctx = GlobalAgentTurnContext(agents: [], sourceName: "本机")
        XCTAssertTrue(runtime.submitOrEnqueue("几个在运行", context: ctx))

        // PreInvocation reports initialNumSteps = 123 (prior steps 0..122 must NEVER leak into this turn).
        runtime.debugApplyHookEvent(.preInvocation(conversationID: "c-resume", transcriptPath: transcriptURL.path, invocationNum: 0, initialNumSteps: 123))
        runtime.debugApplyHookEvent(.postInvocation(conversationID: "c-resume", transcriptPath: transcriptURL.path, invocationNum: 0))
        runtime.debugApplyHookEvent(.stop(conversationID: "c-resume", transcriptPath: transcriptURL.path, terminationReason: "no_tool_call", error: nil, fullyIdle: true, continuationActive: false))

        let reply = try XCTUnwrap(runtime.messages.last(where: { $0.role == .assistant }))
        XCTAssertEqual(reply.text, "当前共有 4 个 Agent 在运行。")
        XCTAssertTrue(reply.toolSteps.isEmpty, "0-tool turn in resumed conversation must NOT replay old turns' tool steps")
    }
}
