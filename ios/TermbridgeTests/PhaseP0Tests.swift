import CryptoKit
import Foundation
import XCTest
@testable import Termbridge

final class PhaseP0Tests: XCTestCase {
  func testThemePreferenceDefaultsAndRoundTrips() {
    let suiteName = "com.termbridge.tests.theme.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    XCTAssertEqual(ThemePreference.load(from: defaults), .system)
    XCTAssertEqual(ThemePreference.from(rawValue: nil), .system)
    XCTAssertEqual(ThemePreference.from(rawValue: "invalid"), .system)
    XCTAssertNil(ThemePreference.system.colorScheme)

    ThemePreference.dark.save(to: defaults)
    XCTAssertEqual(ThemePreference.load(from: defaults), .dark)
    XCTAssertEqual(ThemePreference.dark.colorScheme, .dark)

    ThemePreference.light.save(to: defaults)
    XCTAssertEqual(ThemePreference.load(from: defaults), .light)
    XCTAssertEqual(ThemePreference.light.colorScheme, .light)
  }

  func testSessionInfoOSC7501PresentationAndPrioritySorting() {
    let blocked = SessionInfo(
      sessionID: "herdr:w1:p2",
      command: "claude",
      cols: 120,
      rows: 40,
      createdAtMilliseconds: 100,
      viewers: 0,
      source: "herdr",
      name: "Claude",
      workspace: "termbridge",
      paneID: "p2",
      agent: "claude",
      status: "waiting_approval",
      statusKind: "permission",
      progress: 42,
      statusTitle: "Allow bash: npm test?",
      statusApp: "claude",
      cwd: "/Users/alice/code/termbridge-oss",
      preview: "Running tests"
    )
    let working = SessionInfo(
      sessionID: "herdr:w1:p1",
      command: "codex",
      cols: 120,
      rows: 40,
      createdAtMilliseconds: 200,
      viewers: 1,
      source: "herdr",
      name: "Codex",
      workspace: "termbridge",
      paneID: "p1",
      agent: "codex",
      status: "working",
      progress: 120,
      cwd: "/Users/alice/code/termbridge-oss"
    )
    let done = SessionInfo(
      sessionID: "pty-1",
      command: "zsh",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: 300,
      viewers: 0,
      source: "pty",
      name: "Shell",
      status: "done",
      cwd: "/Users/alice"
    )

    XCTAssertEqual(blocked.primaryTitle, "Allow bash: npm test?")
    XCTAssertEqual(blocked.blockedKindLabel, "审批")
    XCTAssertEqual(blocked.clampedProgress, 42)
    XCTAssertEqual(blocked.compactPath, "~/code/termbridge-oss")
    XCTAssertEqual(blocked.secondarySummary, "Claude · Running tests")

    XCTAssertNil(working.clampedProgress)
    XCTAssertEqual(working.statusTag, "工作中")
    XCTAssertEqual(done.compactPath, "~")
    XCTAssertEqual(done.statusTag, "已完成")

    let ordered = SessionInfo.prioritized([done, working, blocked])
    XCTAssertEqual(ordered.map(\.sessionID), [blocked.sessionID, working.sessionID, done.sessionID])

    let viewedIdle = SessionInfo(
      sessionID: "herdr:w3D:p1",
      command: "codex",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: 100,
      viewers: 1,
      source: "herdr",
      name: "风骨",
      workspace: "风骨",
      status: "unknown"
    )
    XCTAssertEqual(viewedIdle.statusTag, "空闲")
    XCTAssertFalse(viewedIdle.isActiveOrAttention)
    let stableOrder = SessionInfo.prioritized([viewedIdle, done, working])
    XCTAssertEqual(stableOrder.map(\.sessionID), [working.sessionID, done.sessionID, viewedIdle.sessionID])

    let plusSettings = ConnectionSettings(
      relayURL: "wss://example.com",
      hostID: "mac-1",
      secret: "s",
      tlsFingerprint: "",
      hostName: "yunfeng的Mac+mini"
    )
    XCTAssertEqual(plusSettings.displayName, "yunfeng的Mac mini")
  }

  func testLiveActivitySnapshotPrioritizesAttentionCompletionAndWorkingAndStripsNoisyTips() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let working = SessionInfo(
      sessionID: "herdr:w1:p1",
      command: "codex",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: (now.timeIntervalSince1970 - 60) * 1000,
      viewers: 0,
      source: "herdr",
      name: "TermBridge",
      workspace: "TermBridge",
      status: "working",
      progress: 65,
      preview: "正在运行 swift test"
    )
    let justDone = SessionInfo(
      sessionID: "herdr:w2:p1",
      command: "codex",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: (now.timeIntervalSince1970 - 300) * 1000,
      viewers: 0,
      source: "herdr",
      name: "清理磁盘",
      workspace: "清理磁盘",
      status: "done",
      completedAtMilliseconds: now.timeIntervalSince1970 * 1000,
      preview: "已释放 20.1 GB"
    )
    let idleNoisy = SessionInfo(
      sessionID: "herdr:w3:p1",
      command: "agy",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: (now.timeIntervalSince1970 - 600) * 1000,
      viewers: 0,
      source: "herdr",
      name: "风骨",
      workspace: "风骨",
      status: "idle",
      cwd: "/Users/alice/code/fenggu",
      preview: "| Press Shift+Tab to switch agent modes"
    )

    let completionSnap = AgentLiveActivitySnapshot.build(
      hostName: "Mac mini",
      sessions: [working, justDone, idleNoisy],
      newlyCompleted: [justDone],
      now: now
    )
    XCTAssertEqual(completionSnap?.phase, .completed)
    XCTAssertEqual(completionSnap?.headlineTitle, "清理磁盘")
    XCTAssertEqual(completionSnap?.headlineStatus, "刚刚完成")
    XCTAssertEqual(completionSnap?.headlineTip, "已释放 20.1 GB")
    XCTAssertEqual(completionSnap?.workingCount, 1)
    XCTAssertEqual(completionSnap?.completedCount, 1)
    XCTAssertEqual(
      completionSnap?.deepLinkURL(hostID: "mac-1").scheme,
      "termbridge"
    )

    let workingInChangesOnly = AgentLiveActivitySnapshot.build(
      hostName: "Mac mini",
      sessions: [working, idleNoisy],
      mode: .changesOnly,
      now: now
    )
    XCTAssertNil(workingInChangesOnly, "Default changesOnly mode stays off the island while tasks quietly run")

    let workingSnap = AgentLiveActivitySnapshot.build(
      hostName: "Mac mini",
      sessions: [working, justDone, idleNoisy],
      mode: .liveProgress,
      now: now
    )
    XCTAssertEqual(workingSnap?.phase, .working)
    XCTAssertEqual(workingSnap?.headlineTitle, "TermBridge")
    XCTAssertEqual(workingSnap?.headlineProgress, 65)

    let idleSnap = AgentLiveActivitySnapshot.build(
      hostName: "Mac mini",
      sessions: [idleNoisy],
      now: now
    )
    XCTAssertNil(idleSnap, "Idle sessions should stay off the Dynamic Island to save power")

    let staleDone = SessionInfo(
      sessionID: "herdr:w4:p1",
      command: "codex",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: (now.timeIntervalSince1970 - 1_000) * 1000,
      viewers: 0,
      source: "herdr",
      name: "旧任务",
      workspace: "旧任务",
      status: "done",
      completedAtMilliseconds: (now.timeIntervalSince1970 - 600) * 1000
    )
    XCTAssertNil(
      AgentLiveActivitySnapshot.build(hostName: "Mac mini", sessions: [staleDone, idleNoisy], now: now),
      "Stale completed sessions (>3m) should auto-dismiss and stay off the island"
    )

    let noisyJustDone = SessionInfo(
      sessionID: "herdr:w5:p1",
      command: "agy",
      cols: 80,
      rows: 24,
      createdAtMilliseconds: (now.timeIntervalSince1970 - 600) * 1000,
      viewers: 0,
      source: "herdr",
      name: "风骨",
      workspace: "风骨",
      status: "done",
      cwd: "/Users/alice/code/fenggu",
      completedAtMilliseconds: now.timeIntervalSince1970 * 1000,
      preview: "| Press Shift+Tab to switch agent modes"
    )
    let cleanTipSnap = AgentLiveActivitySnapshot.build(
      hostName: "Mac mini",
      sessions: [noisyJustDone],
      now: now
    )
    XCTAssertEqual(cleanTipSnap?.phase, .completed)
    XCTAssertEqual(cleanTipSnap?.headlineTip, "~/code/fenggu")
    XCTAssertTrue(cleanTipSnap?.isEquivalentContent(to: cleanTipSnap!) == true)
  }

  func testBrainTimelineChronologicalInterleavingAndToolCoalescing() {
    var state = BrainTimelineState()
    let userMsg = BrainMessageInfo(id: "req-1", role: "user", text: "Check agents", createdAtMilliseconds: 1_000)
    let tool1 = BrainToolResultInfo(
      id: "tr-1",
      requestID: "req-1",
      callID: "c1",
      toolName: "list_agents",
      createdAtMilliseconds: 1_100,
      view: VoiceToolViewInfo(
        kind: "agent_list",
        title: "Agents",
        items: [
          VoiceToolViewItemInfo(id: "i1", title: "Codex", status: "working", sessionID: "herdr:1", source: "herdr"),
        ]
      )
    )
    let tool2 = BrainToolResultInfo(
      id: "tr-2",
      requestID: "req-1",
      callID: "c2",
      toolName: "list_agents",
      createdAtMilliseconds: 1_150,
      view: VoiceToolViewInfo(
        kind: "agent_list",
        title: "Status",
        items: [
          VoiceToolViewItemInfo(id: "i2", title: "Codex", status: "working", sessionID: "herdr:1", source: "herdr"),
          VoiceToolViewItemInfo(id: "i3", title: "Claude", status: "done", sessionID: "herdr:2", source: "herdr"),
        ]
      )
    )
    let task = BrainTaskInfo(
      map: [
        "taskId": .string("task-1"),
        "requestId": .string("req-1"),
        "text": .string("Run unit tests"),
        "agent": .string("codex"),
        "status": .string("dispatched"),
        "createdAt": .double(1_200),
        "updatedAt": .double(1_200),
        "sessionId": .string("herdr:1"),
      ]
    )!
    let brainMsg = BrainMessageInfo(id: "req-1-brain", role: "brain", text: "Dispatched.", createdAtMilliseconds: 1_300)

    state.applySnapshot(
      messages: [userMsg, brainMsg],
      tasks: [task],
      toolResults: [tool1, tool2],
      deliverables: [],
      executionEvents: [],
      history: []
    )

    let items = state.buildTimelineItems()
    XCTAssertEqual(items.count, 4)
    XCTAssertEqual(items[0].stableID, "message:req-1")
    XCTAssertEqual(items[1].stableID, "tool:tr-1..tr-2")
    XCTAssertEqual(items[2].stableID, "task:task-1")
    XCTAssertEqual(items[3].stableID, "message:req-1-brain")

    if case .toolResult(let merged) = items[1] {
      XCTAssertEqual(merged.view.title, "Agents · Status")
      XCTAssertEqual(merged.view.items.count, 2)
      XCTAssertEqual(merged.view.items.map(\.title), ["Codex ×2", "Claude"])
    } else {
      XCTFail("Expected merged tool result item")
    }
  }

  func testBrainTimelineStreamingDeltaLifecycleAndReconnectBackoff() {
    var state = BrainTimelineState()
    XCTAssertTrue(state.applyTextDelta(requestID: "r1", text: "Hello", isFinal: false, nowMilliseconds: 100))
    XCTAssertTrue(state.hasActiveStreamingDraft)
    XCTAssertEqual(state.mergedMessages().first?.voiceStatus, "streaming")

    XCTAssertTrue(state.applyTextDelta(requestID: "r1", text: "Hello world", isFinal: true, nowMilliseconds: 150))
    XCTAssertFalse(state.hasActiveStreamingDraft)
    XCTAssertEqual(state.mergedMessages().first?.text, "Hello world")

    // Snapshot with persisted message retires draft cleanly.
    let persisted = BrainMessageInfo(id: "r1-brain", role: "brain", text: "Hello world", createdAtMilliseconds: 200)
    state.applySnapshot(messages: [persisted], tasks: [], toolResults: [], deliverables: [], executionEvents: [], history: [])
    XCTAssertEqual(state.mergedMessages().count, 1)
    XCTAssertTrue(state.snapshotCompletes(requestID: "r1"))

    // Exponential backoff caps at 60s.
    XCTAssertEqual(BrainTimelineState.reconnectDelaySeconds(attempt: 0), 3.0)
    XCTAssertEqual(BrainTimelineState.reconnectDelaySeconds(attempt: 1), 6.0)
    XCTAssertEqual(BrainTimelineState.reconnectDelaySeconds(attempt: 2), 12.0)
    XCTAssertEqual(BrainTimelineState.reconnectDelaySeconds(attempt: 6), 60.0)
  }

  func testMarkdownBlockParserSplitsHeadingsListsQuotesAndCodeBlocks() {
    let md = """
    # Build Report

    Summary line with `inline`.

    - First item
    2. Second item

    > Note line

    ```swift
    let x = 1
    ```
    """
    let blocks = MarkdownBlockParser.parse(md)
    XCTAssertEqual(blocks.count, 6)
    if case .heading(let level, let text, _) = blocks[0] {
      XCTAssertEqual(level, 1)
      XCTAssertEqual(text, "Build Report")
    } else { XCTFail("Expected heading") }
    if case .paragraph(let text, _) = blocks[1] {
      XCTAssertEqual(text, "Summary line with `inline`.")
    } else { XCTFail("Expected paragraph") }
    if case .listItem(let marker, let text, _) = blocks[2] {
      XCTAssertEqual(marker, "•")
      XCTAssertEqual(text, "First item")
    } else { XCTFail("Expected bullet item") }
    if case .listItem(let marker, let text, _) = blocks[3] {
      XCTAssertEqual(marker, "2.")
      XCTAssertEqual(text, "Second item")
    } else { XCTFail("Expected numbered item") }
    if case .quote(let text, _) = blocks[4] {
      XCTAssertEqual(text, "Note line")
    } else { XCTFail("Expected quote") }
    if case .codeBlock(let language, let code, _) = blocks[5] {
      XCTAssertEqual(language, "swift")
      XCTAssertEqual(code, "let x = 1")
    } else { XCTFail("Expected code block") }
  }

  func testMarkdownBlockParserParsesGFMTablesAndHorizontalRules() {
    let md = """
    最近半小时 (约 16:44 之后) 完成的 6 个：

    |时间|会话|结果摘要 |
    |---|---|---|
    | 09:14 | 相机UI液态玻璃交互 (agy) | 收尾，产出 1 个 artifact 待 review |
    | 09:08 | Colab资源申请方案 C (agy) | Strata 评测跑完；可删 `~/experiments/strata-eval` |

    ---

    再往前超出半小时。
    """
    let blocks = MarkdownBlockParser.parse(md)
    XCTAssertEqual(blocks.count, 4)
    if case .paragraph(let intro, _) = blocks[0] {
      XCTAssertEqual(intro, "最近半小时 (约 16:44 之后) 完成的 6 个：")
    } else { XCTFail("Expected intro paragraph") }

    if case .table(let headers, let alignments, let rows, _) = blocks[1] {
      XCTAssertEqual(headers, ["时间", "会话", "结果摘要"])
      XCTAssertEqual(alignments, [.leading, .leading, .leading])
      XCTAssertEqual(rows.count, 2)
      XCTAssertEqual(rows[0], ["09:14", "相机UI液态玻璃交互 (agy)", "收尾，产出 1 个 artifact 待 review"])
      XCTAssertEqual(rows[1][2], "Strata 评测跑完；可删 `~/experiments/strata-eval`")
    } else { XCTFail("Expected GFM table block") }

    if case .thematicBreak = blocks[2] {
      // ok
    } else { XCTFail("Expected thematic break") }

    if case .paragraph(let outro, _) = blocks[3] {
      XCTAssertEqual(outro, "再往前超出半小时。")
    } else { XCTFail("Expected outro paragraph") }
  }

  func testMarkdownTableHandlesAlignmentsEscapedPipesCodeSpansLineBreaksAndIrregularRows() {
    let md = """
    Intro without blank line
    Name | Count | Notes
    :--- | :---: | ---:
    Alpha \\| One | `a | b` | line1<br/>line2
    ShortRow |
    Extra | 2 | Tail | Overflow
    After table paragraph
    """
    let blocks = MarkdownBlockParser.parse(md)
    XCTAssertEqual(blocks.count, 3)
    if case .paragraph(let intro, _) = blocks[0] {
      XCTAssertEqual(intro, "Intro without blank line")
    } else { XCTFail("Expected intro paragraph") }

    guard case .table(let headers, let alignments, let rows, _) = blocks[1] else {
      return XCTFail("Expected table")
    }
    XCTAssertEqual(headers, ["Name", "Count", "Notes"])
    XCTAssertEqual(alignments, [.leading, .center, .trailing])
    XCTAssertEqual(rows.count, 3)
    XCTAssertEqual(rows[0], ["Alpha | One", "`a | b`", "line1\nline2"])
    XCTAssertEqual(rows[1], ["ShortRow", "", ""])
    XCTAssertEqual(rows[2], ["Extra", "2", "Tail | Overflow"])
    if case .paragraph(let outro, _) = blocks[2] {
      XCTAssertEqual(outro, "After table paragraph")
    } else { XCTFail("Expected trailing paragraph") }

    let roundTrip = MarkdownBlockParser.formatTableMarkdown(
      headers: headers,
      alignments: alignments,
      rows: rows
    )
    XCTAssertTrue(roundTrip.contains("| :--- | :---: | ---: |") || roundTrip.contains("| --- | :---: | ---: |"))
    XCTAssertTrue(roundTrip.contains("Alpha \\| One"))
    XCTAssertTrue(roundTrip.contains("line1<br>line2"))
  }

  func testSelectedAssetStoreEncryptedChunkRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("termbridge-assets-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = IOSSelectedAssetStore(rootURL: tempDir)
    let rawImage = Data((0..<12_345).map { UInt8($0 & 0xff) })
    let attachment = try store.importBatch(
      inputs: [.init(name: "photo.jpg", mime: "image/jpeg", data: rawImage)],
      deviceID: "ios-device-1234567890"
    )
    XCTAssertEqual(attachment.assets.count, 1)
    let asset = attachment.assets[0]
    XCTAssertEqual(asset.size, rawImage.count)

    // Simulate Host sender ECDH P-256 keypair + 32-byte salt
    let hostPrivate = P256.KeyAgreement.PrivateKey()
    let salt = Data((0..<32).map { UInt8($0 + 1) })
    let hostPubBase64 = hostPrivate.publicKey.derRepresentation.base64EncodedString()
    let saltBase64 = salt.base64EncodedString()

    var reconstructed = Data()
    var offset = 0
    while offset < asset.size {
      let response = try store.readChunk(args: [
        "actionId": .string(attachment.actionID),
        "assetId": .string(asset.assetID),
        "offset": .int(Int64(offset)),
        "length": .int(4096),
        "clientPublicKey": .string(hostPubBase64),
        "salt": .string(saltBase64),
      ])
      XCTAssertEqual(response["encrypted"]?.boolValue, true)
      let phonePubBase64 = try XCTUnwrap(response["phonePublicKey"]?.stringValue)
      let ivBase64 = try XCTUnwrap(response["iv"]?.stringValue)
      let ciphertextBase64 = try XCTUnwrap(response["ciphertext"]?.stringValue)
      let plainBytes = try XCTUnwrap(response["plainBytes"]?.intValue)
      let nextOffset = try XCTUnwrap(response["nextOffset"]?.intValue)

      let phonePub = try P256.KeyAgreement.PublicKey(derRepresentation: XCTUnwrap(Data(base64Encoded: phonePubBase64)))
      let shared = try hostPrivate.sharedSecretFromKeyAgreement(with: phonePub)
      let key = shared.hkdfDerivedSymmetricKey(
        using: SHA256.self,
        salt: salt,
        sharedInfo: ArtifactCrypto.info,
        outputByteCount: 32
      )
      let plaintext = try ArtifactCrypto.decrypt(
        key: key,
        artifactID: asset.assetID,
        offset: offset,
        plainBytes: plainBytes,
        ivBase64: ivBase64,
        ciphertextBase64: ciphertextBase64
      )
      reconstructed.append(plaintext)
      offset = nextOffset
    }

    XCTAssertEqual(reconstructed, rawImage)
    let sha = SHA256.hash(data: reconstructed).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(sha, asset.sha256)

    // Delete works and subsequent read fails cleanly
    let deleteResult = try store.delete(args: ["actionId": .string(attachment.actionID)])
    XCTAssertEqual(deleteResult["deleted"]?.boolValue, true)
    XCTAssertThrowsError(
      try store.readChunk(args: [
        "actionId": .string(attachment.actionID),
        "assetId": .string(asset.assetID),
        "offset": .int(0),
        "length": .int(64),
        "clientPublicKey": .string(hostPubBase64),
        "salt": .string(saltBase64),
      ])
    )
  }
}
