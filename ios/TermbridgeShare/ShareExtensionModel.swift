import Combine
import Foundation
import UIKit

/// Drives the floating Share Extension sheet directly over the source app (X, Safari, Photos, etc.):
/// - Immediately shows cached Mac sessions + Global destination from the shared Keychain context.
/// - Connects live via `TermbridgeClient` in the background to refresh sessions and send directly
///   to Global or any Agent session (including uploading images/files via `session_upload`) without
///   leaving the source app.
@MainActor
final class ShareExtensionModel: ObservableObject {
  enum Phase: Equatable {
    case extracting
    case editing
    case sending(String)
    case completed(String)
    case failed(String)
  }

  @Published var payload: SharedIncomingPayload?
  @Published var fileBlobs: [String: Data] = [:]
  @Published var fileThumbnails: [String: Data] = [:]
  @Published var note = ""
  @Published var selectedTarget: ShareTargetDestination = .global
  @Published private(set) var sessions: [SessionInfo] = []
  @Published private(set) var hostDisplayName: String = "Termbridge"
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var hasPairedHost = false
  @Published private(set) var phase: Phase = .extracting

  var onDismiss: (() -> Void)?
  var onOpenMainApp: ((URL) -> Void)?

  private var settings: ConnectionSettings?
  private var client: TermbridgeClient?
  private var supportsSilentWorkflow = false
  private var hasBrainSnapshot = false

  // Active direct-send state machine
  private var activeSend: PendingSend?
  private var sendTimeout: DispatchWorkItem?

  private struct PendingSend {
    let target: ShareTargetDestination
    let messageDraft: String
    let links: [SharedLinkCard]
    let files: [(item: SharedFileItem, data: Data)]
    var globalRequestID: String?
    var sessionSID: Int?
    var uploadIndex = 0
    var currentUploadID: String?
    var currentChunkIndex = 0
    var currentTotalChunks = 1
    var uploadedRefs: [ComposerPayload.Attachment] = []
    var dispatched = false
  }

  init() {
    if let cached = SharedExtensionContextStore.load() {
      if let snapshot = cached.activeSettings {
        let resolved = snapshot.connectionSettings
        settings = resolved
        hasPairedHost = resolved.validationError == nil
        hostDisplayName = resolved.displayName
      }
      sessions = SessionInfo.prioritized(cached.sessions.map(\.sessionInfo))
      if let last = cached.lastDestination {
        selectedTarget = last
      }
    }
  }

  var isConnected: Bool { connectionState == .connected }

  var isSending: Bool {
    if case .sending = phase { return true }
    return false
  }

  var isCompleted: Bool {
    if case .completed = phase { return true }
    return false
  }

  var requiresStagingForGlobalImages: Bool {
    guard case .global = selectedTarget, let payload else { return false }
    return !payload.files.isEmpty
  }

  var primaryActionTitle: String {
    if requiresStagingForGlobalImages { return "存入 Global" }
    return "发送"
  }

  var canPerformPrimaryAction: Bool {
    guard let payload, !payload.isEmpty else { return false }
    switch phase {
    case .editing, .failed:
      if requiresStagingForGlobalImages { return true }
      return hasPairedHost
    default:
      return false
    }
  }

  var connectionStatusText: String {
    if !hasPairedHost { return "尚未配对 Mac" }
    switch connectionState {
    case .connected: return hostDisplayName
    case .connecting, .authenticating: return "连接 \(hostDisplayName)…"
    case .disconnected: return hostDisplayName
    case .failed: return "\(hostDisplayName)（离线）"
    }
  }

  func finishExtraction(
    payload: SharedIncomingPayload?,
    fileBlobs: [String: Data],
    fileThumbnails: [String: Data] = [:]
  ) {
    self.payload = payload
    self.fileBlobs = fileBlobs
    self.fileThumbnails = fileThumbnails
    guard let payload, !payload.isEmpty else {
      phase = .failed("未识别到可分享的链接、文本、图片或视频。")
      return
    }
    // If the share includes files/images and no specific session was remembered, default to top session.
    if !payload.files.isEmpty, case .global = selectedTarget, let first = sessions.first {
      selectedTarget = .session(
        id: first.sessionID,
        displayName: first.displayName,
        source: first.source
      )
    }
    phase = .editing
    connectLiveIfNeeded()
  }

  func connectLiveIfNeeded() {
    guard client == nil, let settings, settings.validationError == nil else { return }
    let next = TermbridgeClient(settings: settings, listener: self, quietDiagnostics: true)
    client = next
    next.connect()
  }

  func stop() {
    sendTimeout?.cancel()
    sendTimeout = nil
    client?.disconnect()
    client = nil
  }

  func selectGlobal() {
    selectedTarget = .global
    if case .failed = phase { phase = .editing }
  }

  func selectSession(_ session: SessionInfo) {
    selectedTarget = .session(
      id: session.sessionID,
      displayName: session.displayName,
      source: session.source
    )
    if case .failed = phase { phase = .editing }
  }

  func isSelected(_ session: SessionInfo) -> Bool {
    if case .session(let id, _, _) = selectedTarget {
      return id == session.sessionID
    }
    return false
  }

  func removeLink(_ id: UUID) {
    payload?.links.removeAll { $0.id == id }
  }

  func removeFile(_ id: UUID) {
    if let removed = payload?.files.first(where: { $0.id == id }) {
      fileBlobs.removeValue(forKey: removed.relativePath)
      fileThumbnails.removeValue(forKey: removed.relativePath)
    }
    payload?.files.removeAll { $0.id == id }
  }

  /// Primary action: sends directly over the active relay/LAN connection while floating over the source app.
  func performPrimaryAction() {
    guard let payload, !payload.isEmpty else { return }
    SharedExtensionContextStore.updateLastDestination(selectedTarget)

    if requiresStagingForGlobalImages {
      stageToComposer(tryOpeningApp: true)
      return
    }

    guard hasPairedHost else {
      stageToComposer(tryOpeningApp: true)
      return
    }

    let combinedDraft = Self.combine(note: note, sharedText: payload.text)
    let orderedFiles: [(item: SharedFileItem, data: Data)] = payload.files.compactMap { item in
      guard let data = fileBlobs[item.relativePath] else { return nil }
      return (item, data)
    }

    activeSend = PendingSend(
      target: selectedTarget,
      messageDraft: combinedDraft,
      links: payload.links,
      files: orderedFiles
    )
    phase = .sending("正在发送到 \(selectedTarget.displayLabel)…")
    armSendTimeout()

    if isConnected {
      dispatchActiveSend()
    } else {
      client?.disconnect()
      client = nil
      connectLiveIfNeeded()
    }
  }

  /// Secondary action: stores the share card + preselected destination into the shared inbox so
  /// it appears right inside the composer attachment strip when the user opens Termbridge.
  func stageToComposer(tryOpeningApp: Bool = false) {
    guard var payload, !payload.isEmpty else { return }
    SharedExtensionContextStore.updateLastDestination(selectedTarget)

    let combinedDraft = Self.combine(note: note, sharedText: payload.text)
    payload.text = combinedDraft
    payload.destination = selectedTarget

    var saved = false
    do {
      try SharedInboxStore.save(payload, fileBlobs: fileBlobs)
      saved = true
    } catch {
      saved = false
    }

    if tryOpeningApp,
      let url = ShareDeepLink.buildURL(id: saved ? payload.id : nil, fallbackPayload: payload)
    {
      onOpenMainApp?(url)
    }

    if saved {
      UINotificationFeedbackGenerator().notificationOccurred(.success)
      phase = .completed("已存入 \(selectedTarget.displayLabel) 输入框")
      scheduleDismiss(after: 0.7)
    } else {
      phase = .failed("暂存失败，请重试。")
    }
  }

  // MARK: - Direct Send State Machine

  private func dispatchActiveSend() {
    guard var send = activeSend, !send.dispatched, let client else { return }
    send.dispatched = true
    activeSend = send

    switch send.target {
    case .global:
      let text = SharedIncomingPayload.composeGlobalMessage(
        draft: send.messageDraft,
        links: send.links,
        hasImages: false
      )
      guard !text.isEmpty else {
        failSend("没有可发送的文本或链接。")
        return
      }
      let requestID = UUID().uuidString.lowercased()
      activeSend?.globalRequestID = requestID
      var fields: [String: MessagePackValue] = [
        "t": .string("brain_send"),
        "requestId": .string(requestID),
        "text": .string(text),
        "clientPlatform": .string("ios"),
      ]
      if supportsSilentWorkflow {
        fields["workflow"] = .string(BrainWorkflow.silent.rawValue)
        fields["modelTier"] = .string(BrainModelTier.advanced.rawValue)
      }
      if !client.sendControl(fields) {
        failSend("连接未就绪，请重试或选择“仅存入对话框”。")
      }

    case .session(let sessionID, _, _):
      phase = .sending("正在连接会话…")
      let sent = client.sendControl([
        "t": .string("attach"),
        "sessionId": .string(sessionID),
        "cols": .int(80),
        "rows": .int(24),
      ])
      if !sent {
        failSend("连接会话失败，请重试或选择“仅存入对话框”。")
      }
    }
  }

  private func sendNextSessionUploadOrMessage() {
    guard var send = activeSend,
      case .session(let sessionID, let displayName, _) = send.target,
      let sid = send.sessionSID,
      let client
    else { return }

    if send.uploadIndex < send.files.count {
      let current = send.files[send.uploadIndex]
      let chunkSize = ComposerAttachmentQueue.uploadChunkBytes
      let totalChunks = current.data.count > chunkSize
        ? (current.data.count + chunkSize - 1) / chunkSize
        : 1
      let requestID = send.currentUploadID ?? UUID().uuidString.lowercased()
      send.currentUploadID = requestID
      send.currentTotalChunks = totalChunks
      activeSend = send

      let chunkIndex = send.currentChunkIndex
      let start = chunkIndex * chunkSize
      let end = min(current.data.count, start + chunkSize)
      let chunkData = totalChunks == 1 ? current.data : current.data.subdata(in: start..<end)

      if totalChunks > 1 {
        let pct = min(99, max(1, Int((Double(chunkIndex) / Double(totalChunks)) * 100.0)))
        phase = .sending("正在上传附件 \(send.uploadIndex + 1)/\(send.files.count) (\(pct)%)…")
      } else {
        phase = .sending("正在上传附件 \(send.uploadIndex + 1)/\(send.files.count)…")
      }

      let wireMime = Self.sessionUploadMime(for: current.item.mimeType)
      var fields: [String: MessagePackValue] = [
        "t": .string("session_upload"),
        "id": .string(requestID),
        "sessionId": .string(sessionID),
        "mime": .string(wireMime),
        "fileName": .string(current.item.fileName),
        "data": .binary(chunkData),
      ]
      if totalChunks > 1 {
        fields["chunkIndex"] = .int(Int64(chunkIndex))
        fields["totalChunks"] = .int(Int64(totalChunks))
        fields["totalBytes"] = .int(Int64(current.data.count))
      }
      armSendTimeout()
      let sent = client.sendControl(fields)
      if !sent {
        failSend("附件上传失败，请重试或选择“仅存入对话框”。")
      }
      return
    }

    let message = ComposerPayload.build(
      draft: send.messageDraft,
      links: send.links,
      references: send.uploadedRefs
    )
    guard !message.isEmpty else {
      failSend("没有可发送的内容。")
      return
    }

    let ptyPayload = ComposerPayload.submitBytes(Data(message.utf8), bracketedPaste: false)
    guard client.sendPTYInput(sid: sid, data: ptyPayload) else {
      failSend("会话输入通道未就绪，请重试。")
      return
    }
    client.sendControl([
      "t": .string("session_message"),
      "sessionId": .string(sessionID),
      "text": .string(String(message.prefix(16_000))),
      "clientPlatform": .string("ios"),
    ])

    completeSend("已发送到 \(displayName)")
  }

  private static func sessionUploadMime(for raw: String) -> String {
    let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch lowered {
    case "image/jpg": return "image/jpeg"
    case "image/jpeg", "image/png", "image/webp", "video/mp4", "video/quicktime", "video/webm":
      return lowered
    case "video/x-m4v":
      return "video/mp4"
    default:
      return "application/octet-stream"
    }
  }

  private func armSendTimeout() {
    sendTimeout?.cancel()
    let hasVideos = activeSend?.files.contains { $0.item.isVideo } == true
    let timeoutSeconds: TimeInterval = hasVideos ? 75 : 25
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.activeSend != nil else { return }
      self.failSend("发送超时，可重试或点击“仅存入对话框”。")
    }
    sendTimeout = work
    DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
  }

  private func completeSend(_ message: String) {
    sendTimeout?.cancel()
    sendTimeout = nil
    activeSend = nil
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    phase = .completed(message)
    scheduleDismiss(after: 0.6)
  }

  private func failSend(_ message: String) {
    sendTimeout?.cancel()
    sendTimeout = nil
    activeSend = nil
    UINotificationFeedbackGenerator().notificationOccurred(.error)
    phase = .failed(message)
  }

  private func scheduleDismiss(after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      self?.stop()
      self?.onDismiss?()
    }
  }

  private static func combine(note: String, sharedText: String) -> String {
    let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanShared = sharedText.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleanNote.isEmpty { return cleanShared }
    if cleanShared.isEmpty { return cleanNote }
    return "\(cleanNote)\n\(cleanShared)"
  }
}

extension ShareExtensionModel: TermbridgeClientListener {
  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      connectionState = state
      switch state {
      case .failed(let message):
        if activeSend != nil {
          failSend("连接失败：\(message)")
        }
      case .disconnected:
        if activeSend != nil {
          failSend("连接已断开，请重试或选择“仅存入对话框”。")
        }
      default:
        break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      client.sendControl(["t": .string("session_list")])
      client.sendControl(["t": .string("brain_snapshot")])
      if activeSend != nil {
        dispatchActiveSend()
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch message.type {
      case "session_list_result":
        let next = SessionInfo.prioritized(message.sessions())
        sessions = next
        if let settings {
          SharedExtensionContextStore.sync(settings: settings, sessions: next)
        }
        // If previously remembered session no longer exists, keep Global safely selectable.
        if case .session(let id, _, _) = selectedTarget,
          !next.contains(where: { $0.sessionID == id }),
          activeSend == nil
        {
          selectedTarget = .global
        }

      case "brain_snapshot_result":
        supportsSilentWorkflow = message.supportsSilentWorkflow
        hasBrainSnapshot = true

      case "brain_accepted":
        if let req = activeSend?.globalRequestID, message.string("requestId") == req {
          completeSend("已发送到 Global")
        }

      case "attach_ok":
        guard var send = activeSend,
          case .session(let targetID, _, _) = send.target,
          message.string("sessionId") == targetID,
          let sid = message.int("sid")
        else { return }
        send.sessionSID = sid
        activeSend = send
        sendNextSessionUploadOrMessage()

      case "session_upload_result":
        guard var send = activeSend,
          case .session(let targetID, _, _) = send.target,
          message.string("sessionId") == targetID,
          let requestID = message.string("id"),
          requestID == send.currentUploadID
        else { return }
        if let ackIndex = message.int("ackChunkIndex"),
          message.string("error") == nil,
          message.string("path") == nil,
          ackIndex == send.currentChunkIndex,
          ackIndex + 1 < send.currentTotalChunks
        {
          send.currentChunkIndex = ackIndex + 1
          activeSend = send
          sendNextSessionUploadOrMessage()
          return
        }
        if let path = message.string("path"), !path.isEmpty {
          let current = send.files[send.uploadIndex]
          send.uploadedRefs.append(
            .init(path: path, isImage: current.item.isImage, isVideo: current.item.isVideo)
          )
          send.uploadIndex += 1
          send.currentUploadID = nil
          send.currentChunkIndex = 0
          send.currentTotalChunks = 1
          activeSend = send
          sendNextSessionUploadOrMessage()
        } else {
          let reason = message.string("error") ?? "附件上传被 Host 拒绝"
          failSend(reason)
        }

      case "error":
        if activeSend != nil {
          failSend(message.string("message") ?? "Host 拒绝了该请求")
        }

      default:
        break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
