import Combine
import Foundation
import UIKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

final class TerminalViewModel: ObservableObject {
  @Published private(set) var status = "Waiting for terminal"
  @Published private(set) var showsStatus = true
  @Published private(set) var title: String
  @Published var controlLatched = false
  @Published var altLatched = false
  @Published var shiftLatched = false
  @Published var draft = ""
  @Published private(set) var sharedLinks: [SharedLinkCard] = []
  @Published private(set) var attachmentQueue = ComposerAttachmentQueue()
  @Published var attachmentError: String?
  @Published var previewRequest: ArtifactPreviewRequest?
  @Published var remoteBrowserURL: URL?
  private var attachmentTasks: [UUID: Task<Void, Never>] = [:]
  private var uploadTimeout: DispatchWorkItem?
  /// The composer's gate must be published state; `sid` alone would leave the
  /// send button stale until some other change happened to redraw the view.
  @Published private(set) var isAttached = false
  @Published private(set) var hasReceivedOutput = false
  /// The Host answers `review_probe` only when this Session's cwd is inside a Git
  /// repository, so the entry point never offers a review that cannot open.
  @Published private(set) var reviewAvailable = false
  @Published private(set) var pendingSubmitCount = 0

  private struct PendingTerminalSubmit {
    let id = UUID()
    let message: String
    let payload: Data
    var inFlight = false
  }
  private var pendingSubmits: [PendingTerminalSubmit] = []

  let terminal = TerminalController()
  var settings: ConnectionSettings { pinnedSettings }

  private let pinnedSettings: ConnectionSettings
  private var client: TermbridgeClient?
  private var sid: Int?
  private var sessionID: String?
  private let agent: String
  private let source: String
  private let initialCwd: String?
  private var cols = 80
  private var rows = 24
  private var started = false
  private var terminalReady = false
  private var fatal = false
  private var generation = 0
  private var reconnectWork: DispatchWorkItem?
  private var hideStatusWork: DispatchWorkItem?
  private var reviewProbeRequestID: String?
  private var reviewMode: String?

  init(route: TerminalRoute, settings: ConnectionSettings = SettingsStore.load()) {
    pinnedSettings = settings
    sessionID = route.sessionID
    agent = route.agent
    source = route.source
    initialCwd = route.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
    title = route.displayName
    terminal.onReady = { [weak self] cols, rows in
      self?.terminalDidBecomeReady(cols: cols, rows: rows)
    }
    terminal.onTextInput = { [weak self] text in self?.sendText(text) }
    terminal.onBinaryInput = { [weak self] data in self?.sendInput(data) }
    terminal.onResize = { [weak self] cols, rows in self?.terminalDidResize(cols: cols, rows: rows)
    }
    terminal.onTitle = { [weak self] title in
      guard !title.isEmpty else { return }
      self?.title = String(title.prefix(80))
    }
    terminal.onTranscriptResync = { [weak self] revision, lines in
      self?.requestTranscriptResync(revision, lines: lines)
    }
    terminal.onOpenFile = { [weak self] rawPath in
      guard let self, let sessionID = self.sessionID, let target = ArtifactTarget.parse(rawPath) else {
        return
      }
      self.previewRequest = ArtifactPreviewRequest(sessionID: sessionID, target: target)
    }
    terminal.onOpenRemoteURL = { [weak self] url in
      self?.remoteBrowserURL = url
    }
  }

  var subtitle: String { sessionID ?? "Connecting" }

  var canSubmitComposer: Bool {
    !fatal && attachmentQueue.allReady
      && !ComposerPayload.build(
        draft: draft, links: sharedLinks, references: attachmentQueue.references
      ).isEmpty
  }

  var reviewRoute: ReviewRoute? {
    guard let sessionID, reviewAvailable else { return nil }
    return ReviewRoute.open(
      sessionID: sessionID, displayName: title, mode: reviewMode, profileID: pinnedSettings.profileID)
  }

  func start() {
    guard !started else { return }
    started = true
    if terminalReady { connectNow() }
  }

  func stop() {
    started = false
    interruptUploads()
    generation += 1
    reconnectWork?.cancel()
    hideStatusWork?.cancel()
    client?.disconnect()
    client = nil
    sid = nil
    isAttached = false
  }

  func reconnect() {
    fatal = false
    connectNow()
  }

  /// Called when the app returns to foreground so half-open zombie sockets are
  /// detected and replaced within <=2s instead of silently swallowing the first send.
  func handleForegroundReturn() {
    guard started, !fatal else { return }
    if let client, isAttached {
      client.probeAlive(timeout: 2.0)
      if !client.isUsingDirectRoute && pinnedSettings.hasSmartRouteCandidates {
        SmartRouteProber.shared.probeIfNeeded(for: pinnedSettings, force: true)
      }
    } else if client == nil {
      reconnectWork?.cancel()
      reconnectWork = nil
      connectNow()
    }
  }

  func focusTerminal() { terminal.focus() }
  func copySelection() { terminal.copySelection() }
  func pasteClipboard() {
    if UIPasteboard.general.hasImages,
      let type = UIPasteboard.general.types.first(where: { UTType($0)?.conforms(to: .image) == true }),
      let data = UIPasteboard.general.data(forPasteboardType: type) {
      guard data.count <= 64 * 1024 * 1024 else {
        attachmentError = "剪贴板图片太大，请通过照片或文件添加"
        return
      }
      prepareAttachment(name: "粘贴的图片") { try await TerminalAttachmentReader.shared.imageData(data) }
    } else if let text = UIPasteboard.general.string, !text.isEmpty { terminal.paste(text) }
    clearModifiers()
  }

  private var activeModifiers: TerminalKeyModifiers {
    TerminalKeyModifiers(control: controlLatched, alt: altLatched, shift: shiftLatched)
  }

  func toggleControl() {
    controlLatched.toggle()
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }
  func toggleShift() {
    shiftLatched.toggle()
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }
  func toggleAlt() {
    altLatched.toggle()
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }

  func sendEscape() { sendRawKey(Data([0x1b])) }
  func sendEnter() { sendRawKey(activeModifiers.encodeEnter()) }
  func sendTab() { sendRawKey(activeModifiers.encodeTab()) }
  func sendHome() { sendRawKey(activeModifiers.encodeCSI(finalByte: "H")) }
  func sendEnd() { sendRawKey(activeModifiers.encodeCSI(finalByte: "F")) }
  func sendUp() { sendRawKey(activeModifiers.encodeCSI(finalByte: "A")) }
  func sendDown() { sendRawKey(activeModifiers.encodeCSI(finalByte: "B")) }
  func sendLeft() { sendRawKey(activeModifiers.encodeCSI(finalByte: "D")) }
  func sendRight() { sendRawKey(activeModifiers.encodeCSI(finalByte: "C")) }

  /// When any terminal modifier (CTRL / SHIFT / ALT) is latched on an empty
  /// composer, a single ASCII keypress fires directly to the PTY as a key chord
  /// (for example Ctrl+C, Alt+B, Shift+G) without waiting for Return.
  func consumeModifierKeystrokeIfNeeded(oldDraft: String, newDraft: String) {
    let modifiers = activeModifiers
    guard modifiers.anyActive, isAttached, oldDraft.isEmpty, attachmentQueue.items.isEmpty,
      newDraft.unicodeScalars.count == 1, let scalar = newDraft.unicodeScalars.first, scalar.isASCII
    else { return }
    sendInput(modifiers.encodeText(newDraft))
    clearModifiers()
    draft = ""
  }

  private func terminalDidBecomeReady(cols: Int, rows: Int) {
    terminalReady = true
    self.cols = cols
    self.rows = rows
    if started { connectNow() }
  }

  private func terminalDidResize(cols: Int, rows: Int) {
    self.cols = cols
    self.rows = rows
    if let sid { client?.sendResize(sid: sid, cols: cols, rows: rows) }
  }

  private func connectNow() {
    interruptUploads()
    reconnectWork?.cancel()
    reconnectWork = nil
    client?.disconnect()
    client = nil
    sid = nil
    isAttached = false
    hasReceivedOutput = false
    reviewAvailable = false
    reviewProbeRequestID = nil
    let settings = pinnedSettings
    if let error = settings.validationError {
      fatal = true
      showStatus(error, persistent: true)
      return
    }
    generation += 1
    let expectedGeneration = generation
    let begin = { [weak self] in
      guard let self, self.started, self.generation == expectedGeneration else { return }
      let next = TermbridgeClient(settings: settings, listener: self)
      self.client = next
      next.connect()
    }
    if sessionID != nil { terminal.reset(completion: begin) } else { begin() }
  }

  private func sendText(_ text: String) {
    sendInput(modified(text))
    clearModifiers()
  }

  /// Single ASCII character folds through SHIFT / CTRL / ALT; composed lines keep their bytes.
  private func modified(_ text: String) -> Data {
    activeModifiers.encodeText(text)
  }

  /// The composer queues the line as PTY bytes plus Return and confirms OS socket
  /// write completion before retiring it, so first sends during connect/reconnect or
  /// over half-open sockets are never silently swallowed.
  @MainActor
  func submitComposer() {
    IMEComposerResponder.commitActiveMarkedText()
    guard canSubmitComposer else { return }
    let message = ComposerPayload.build(
      draft: draft, links: sharedLinks, references: attachmentQueue.references)
    guard !message.isEmpty else { return }
    let payload = ComposerPayload.submitBytes(
      modified(message),
      bracketedPaste: terminal.bracketedPasteMode && !activeModifiers.anyActive)
    clearModifiers()
    draft = ""
    sharedLinks = []
    attachmentQueue.clear()

    if pendingSubmits.count >= 5 {
      pendingSubmits.removeFirst()
    }
    pendingSubmits.append(PendingTerminalSubmit(message: message, payload: payload))
    pendingSubmitCount = pendingSubmits.count

    if isAttached, sid != nil, client != nil {
      flushPendingSubmits()
    } else {
      showStatus("正在连接，就绪后自动发送…", persistent: true)
      if started, !fatal, client == nil {
        reconnectWork?.cancel()
        reconnectWork = nil
        connectNow()
      }
    }
  }

  private func flushPendingSubmits() {
    guard isAttached, let sid, let activeClient = client else { return }
    guard !pendingSubmits.isEmpty, !pendingSubmits[0].inFlight else { return }
    pendingSubmits[0].inFlight = true
    let item = pendingSubmits[0]
    let sent = activeClient.sendPTYInput(sid: sid, data: item.payload) { [weak self, weak activeClient] error in
      guard let self else { return }
      guard let index = self.pendingSubmits.firstIndex(where: { $0.id == item.id }) else { return }
      if let error {
        _ = error
        self.pendingSubmits[index].inFlight = false
        self.pendingSubmitCount = self.pendingSubmits.count
        self.showStatus("连接中断，重连后自动发送…", persistent: true)
        return
      }
      self.pendingSubmits.remove(at: index)
      self.pendingSubmitCount = self.pendingSubmits.count
      if self.client === activeClient, let sessionID = self.sessionID {
        activeClient?.sendControl([
          "t": .string("session_message"),
          "sessionId": .string(sessionID),
          "text": .string(String(item.message.prefix(16_000))),
          "clientPlatform": .string("ios"),
        ])
      }
      if self.pendingSubmits.isEmpty {
        if self.status.contains("自动发送") {
          self.showsStatus = false
        }
      } else {
        self.flushPendingSubmits()
      }
    }
    if !sent {
      if let index = pendingSubmits.firstIndex(where: { $0.id == item.id }) {
        pendingSubmits[index].inFlight = false
      }
      showStatus("连接未就绪，重连后自动发送…", persistent: true)
    }
  }

  private func resetInFlightSubmits() {
    for idx in pendingSubmits.indices {
      pendingSubmits[idx].inFlight = false
    }
    pendingSubmitCount = pendingSubmits.count
  }

  private func restorePendingSubmitsToDraft() {
    guard !pendingSubmits.isEmpty else { return }
    if draft.isEmpty {
      draft = pendingSubmits.map(\.message).joined(separator: "\n")
    }
    pendingSubmits.removeAll()
    pendingSubmitCount = 0
  }

  func removeSharedLink(_ id: UUID) {
    sharedLinks.removeAll { $0.id == id }
  }

  @MainActor
  func consumeStagedShares() {
    guard let sessionID else { return }
    let payloads = ShareHandoffStore.shared.takeForSession(sessionID)
    for payload in payloads {
      applySharedPayload(payload)
    }
  }

  func applySharedPayload(_ payload: SharedIncomingPayload) {
    for card in payload.links {
      if !sharedLinks.contains(where: { $0.url == card.url }) {
        sharedLinks.append(card)
      }
    }
    let cleanText = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanText.isEmpty {
      let existing = draft.trimmingCharacters(in: .whitespacesAndNewlines)
      draft = existing.isEmpty ? cleanText : "\(existing) \(cleanText)"
    }
    let fileURLs = payload.resolvedFileURLs
    if !fileURLs.isEmpty {
      addFiles(fileURLs)
    }
  }

  deinit {
    attachmentTasks.values.forEach { $0.cancel() }
    uploadTimeout?.cancel()
  }

  func addFiles(_ urls: [URL]) {
    for url in urls {
      let isVideo = AttachmentPreparation.isVideoURL(url)
      prepareAttachment(name: url.lastPathComponent, isVideo: isVideo) {
        try await TerminalAttachmentReader.shared.read(url)
      }
    }
  }

  func addPhotos(_ photos: [PhotosPickerItem]) {
    for photo in photos {
      let isVideo = photo.isVideoSelectionHint
      prepareAttachment(name: isVideo ? "视频" : "照片", isVideo: isVideo) {
        guard let transfer = try await photo.loadTransferable(type: TerminalMediaTransfer.self) else {
          throw isVideo ? AttachmentPreparation.Failure.video : AttachmentPreparation.Failure.image
        }
        return transfer.attachment
      }
    }
  }

  private func prepareAttachment(name: String, isVideo: Bool = false, work: @escaping () async throws -> PreparedAttachment) {
    guard let id = attachmentQueue.add(name: name, isVideo: isVideo) else {
      attachmentError = "每条消息最多添加 6 个附件"
      return
    }
    attachmentTasks[id] = Task { @MainActor [weak self] in
      let result: Result<PreparedAttachment, Error>
      do { result = .success(try await work()) }
      catch { result = .failure(error) }
      guard !Task.isCancelled, let self else { return }
      self.attachmentTasks.removeValue(forKey: id)
      self.attachmentQueue.prepared(id, result: result)
      self.flushAttachments()
    }
  }

  func removeAttachment(_ id: UUID) {
    attachmentTasks.removeValue(forKey: id)?.cancel()
    if let item = attachmentQueue.items.first(where: { $0.id == id }),
      case .uploading = item.state {
      uploadTimeout?.cancel()
      uploadTimeout = nil
    }
    attachmentQueue.remove(id)
    flushAttachments()
  }

  func retryAttachment(_ id: UUID) {
    attachmentQueue.retry(id)
    flushAttachments()
  }

  private func interruptUploads() {
    uploadTimeout?.cancel()
    uploadTimeout = nil
    attachmentQueue.interrupt()
  }

  private func flushAttachments() {
    guard started, isAttached, let sessionID,
      let chunk = attachmentQueue.nextChunk(session: sessionID) else { return }
    sendUploadChunk(chunk)
  }

  private func sendUploadChunk(_ chunk: ComposerAttachmentQueue.UploadChunk) {
    guard let client else {
      attachmentQueue.finish(request: chunk.request, session: chunk.session, path: nil, error: "连接未就绪，请重试")
      return
    }
    guard client.sendControl(chunk.controlFields) else {
      attachmentQueue.finish(request: chunk.request, session: chunk.session, path: nil, error: "连接未就绪，请重试")
      return
    }
    uploadTimeout?.cancel()
    let work = DispatchWorkItem { [weak self, weak client] in
      guard let self, self.client === client else { return }
      self.attachmentQueue.finish(request: chunk.request, session: chunk.session, path: nil,
        error: "上传超时，结果未确认；可重新上传")
      self.uploadTimeout = nil
      self.flushAttachments()
    }
    uploadTimeout = work
    let timeoutSeconds: TimeInterval = chunk.totalChunks > 1 ? 25 : 45
    DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
  }

  private func handleUploadResult(_ message: ControlMessage) {
    guard message.string("sessionId") == sessionID,
      let sessionID, let request = message.string("id") else { return }
    if let ackIndex = message.int("ackChunkIndex"), message.string("error") == nil, message.string("path") == nil {
      if let nextChunk = attachmentQueue.acknowledgeChunk(request: request, session: sessionID, chunkIndex: ackIndex) {
        sendUploadChunk(nextChunk)
      }
      return
    }
    guard attachmentQueue.finish(request: request, session: sessionID,
      path: message.string("path"), error: message.string("error")) else { return }
    uploadTimeout?.cancel()
    uploadTimeout = nil
    flushAttachments()
  }

  private func sendRawKey(_ data: Data) {
    sendInput(data)
    clearModifiers()
  }

  private func sendInput(_ data: Data) {
    guard let sid, let client else {
      showStatus("终端尚未就绪，正在重连…", persistent: false)
      handleForegroundReturn()
      return
    }
    let sent = client.sendPTYInput(sid: sid, data: data) { [weak self] error in
      if error != nil {
        self?.showStatus("连接中断，正在重连…", persistent: false)
      }
    }
    if !sent {
      showStatus("连接未就绪，正在重连…", persistent: false)
      handleForegroundReturn()
    }
  }

  private func requestReviewProbe() {
    guard let sessionID else { return }
    let requestID = UUID().uuidString.lowercased()
    reviewProbeRequestID = requestID
    reviewAvailable = false
    client?.sendControl([
      "t": .string("review_probe"),
      "requestId": .string(requestID),
      "sessionId": .string(sessionID),
    ])
  }

  private func handleReviewProbe(_ message: ControlMessage) {
    guard message.string("requestId") == reviewProbeRequestID,
      message.string("sessionId") == sessionID else { return }
    reviewProbeRequestID = nil
    reviewAvailable = message.bool("available") == true
    reviewMode = message.string("mode")
  }

  private func requestTranscriptResync(_ revision: Int?, lines: Int? = nil) {
    guard let sid else { return }
    var fields: [String: MessagePackValue] = [
      "t": .string("terminal_mobile_resync"),
      "sid": .int(Int64(sid)),
    ]
    if let revision { fields["revision"] = .int(Int64(revision)) }
    if let lines { fields["lines"] = .int(Int64(lines)) }
    client?.sendControl(fields)
  }

  private func clearModifiers() {
    controlLatched = false
    altLatched = false
    shiftLatched = false
  }

  private func onTransientDisconnect(_ message: String) {
    interruptUploads()
    resetInFlightSubmits()
    sid = nil
    isAttached = false
    if fatal {
      restorePendingSubmitsToDraft()
    }
    let banner = !pendingSubmits.isEmpty && !fatal ? "连接中断，重连后自动发送…" : message
    showStatus(banner, persistent: true)
    guard started, !fatal else { return }
    let delay: TimeInterval = pendingSubmits.isEmpty ? 2.0 : 0.45
    let work = DispatchWorkItem { [weak self] in self?.connectNow() }
    reconnectWork?.cancel()
    reconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func shouldRetry(_ message: String) -> Bool {
    let fatalWords = [
      "password", "fingerprint", "authentication", "host not found", "multiple hosts", "invalid",
    ]
    return !fatalWords.contains { message.localizedCaseInsensitiveContains($0) }
  }

  private func showStatus(_ message: String, persistent: Bool) {
    status = message
    showsStatus = true
    hideStatusWork?.cancel()
    guard !persistent else { return }
    let work = DispatchWorkItem { [weak self] in self?.showsStatus = false }
    hideStatusWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
  }

  private func rejectToolRequest(_ message: ControlMessage) {
    guard let id = message.string("id") else { return }
    client?.sendControl([
      "t": .string("tool_response"),
      "id": .string(id),
      "ok": .bool(false),
      "error": .string("The iOS viewer does not expose peer tools"),
    ])
  }
}

extension TerminalViewModel: TermbridgeClientListener {
  func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    guard self.client === client else { return }
    switch state {
    case .connecting: showStatus("正在连接…", persistent: true)
    case .authenticating: showStatus("正在认证…", persistent: true)
    case .connected: showStatus("等待主机响应…", persistent: true)
    case .disconnected: onTransientDisconnect("连接已断开")
    case .failed(let message):
      fatal = !shouldRetry(message)
      onTransientDisconnect(message)
    }
  }

  func clientIsReady(_ client: TermbridgeClient) {
    guard self.client === client else { return }
    if let sessionID {
      var fields: [String: MessagePackValue] = [
        "t": .string("attach"),
        "sessionId": .string(sessionID),
        "cols": .int(Int64(cols)),
        "rows": .int(Int64(rows)),
      ]
      if source == "herdr" || source == "rex" {
        fields["presentation"] = .string("mobile")
        fields["mobilePatches"] = .bool(true)
      }
      client.sendControl(fields)
    } else {
      var fields: [String: MessagePackValue] = [
        "t": .string("session_create"),
        "agent": .string(agent),
        "cols": .int(Int64(cols)),
        "rows": .int(Int64(rows)),
        "clientPlatform": .string("ios"),
        "clientName": .string(UIDevice.current.name),
      ]
      if let initialCwd, !initialCwd.isEmpty {
        fields["cwd"] = .string(initialCwd)
      }
      client.sendControl(fields)
    }
  }

  func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    guard self.client === client else { return }
    switch message.type {
    case "session_created", "attach_ok":
      guard let attachedID = message.string("sessionId"), let attachedSID = message.int("sid")
      else { return }
      sessionID = attachedID
      sid = attachedSID
      isAttached = true
      hideStatusWork?.cancel()
      showsStatus = false
      requestReviewProbe()
      flushAttachments()
      flushPendingSubmits()
    case "session_upload_result":
      handleUploadResult(message)
    case "session_exit":
      interruptUploads()
      restorePendingSubmitsToDraft()
      sid = nil
      isAttached = false
      fatal = true
      showStatus("Exited (\(message.int("exitCode") ?? 0))", persistent: true)
    case "review_probe_result":
      handleReviewProbe(message)
    case "terminal_mobile_snapshot":
      guard message.int("sid") == sid, let revision = message.int("revision"),
        let payload = message.data("payload") else { return }
      hasReceivedOutput = true
      terminal.applyMobileSnapshot(
        revision: revision,
        payload: payload,
        hasMore: message.bool("hasMore")
      )
    case "terminal_mobile_patch":
      guard message.int("sid") == sid, let baseRevision = message.int("baseRevision"),
        let revision = message.int("revision"), let payload = message.data("payload") else { return }
      hasReceivedOutput = true
      terminal.applyMobilePatch(baseRevision: baseRevision, revision: revision, payload: payload)
    case "error":
      let detail = message.string("message") ?? "Host rejected the request"
      if detail.localizedCaseInsensitiveContains("not attached") {
        onTransientDisconnect("会话未绑定，正在重新连接…")
        return
      }
      let missingSession = detail.localizedCaseInsensitiveContains("no session")
      fatal =
        missingSession
        || detail.localizedCaseInsensitiveContains("unknown agent")
      if fatal {
        restorePendingSubmitsToDraft()
      }
      if missingSession, sessionID?.hasPrefix("sess-") == true {
        showStatus("该后台任务已结束，完整结果请返回 Global 查看", persistent: true)
      } else {
        showStatus(detail, persistent: true)
      }
      if fatal { client.disconnect() }
    case "tool_request":
      rejectToolRequest(message)
    default:
      break
    }
  }

  func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {
    guard self.client === client, self.sid == sid else { return }
    if !data.isEmpty && !hasReceivedOutput {
      hasReceivedOutput = true
    }
    terminal.write(data)
  }
}
