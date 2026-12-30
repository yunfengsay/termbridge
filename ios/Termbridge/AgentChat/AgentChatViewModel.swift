import Combine
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class AgentChatViewModel: ObservableObject {
  @Published private(set) var status = "正在连接…"
  @Published private(set) var unavailable: String?
  @Published private(set) var capabilities = AgentChatCapabilities(map: nil)
  @Published private(set) var connected = false
  @Published var composer: AgentChatComposerState {
    didSet { Self.composers[cacheKey] = composer }
  }
  @Published private(set) var sharedLinks: [SharedLinkCard] = []
  @Published private(set) var attachmentQueue = ComposerAttachmentQueue()
  @Published var attachmentError: String?
  @Published private(set) var queuedDraftText: String?
  let web = AgentChatWebController()
  let conversationID: String
  var onUnavailable: ((String) -> Void)?
  private static var composers: [String: AgentChatComposerState] = [:]
  private let settings: ConnectionSettings
  private let cacheKey: String
  private var subscription: AgentChatSubscription
  private var client: TermbridgeClient?
  private var started = false
  private var listRequestID: String?
  /// Held for the life of the subscription. A transcript rewind replays the
  /// snapshot under the same request, so this cannot be cleared on first use.
  private var subscribeRequestID: String?
  private var awaitingSnapshot = false
  private var earlierRequestID: String?
  private var connectionTimeout: DispatchWorkItem?
  private var receiptTimeout: DispatchWorkItem?
  private var earlierTimeout: DispatchWorkItem?
  private var reconnectWork: DispatchWorkItem?
  private var uploadTimeout: DispatchWorkItem?
  private var attachmentTasks: [UUID: Task<Void, Never>] = [:]
  private var snapshot: ControlMessage?
  private var pendingSurface: [ControlMessage] = []
  @Published private var surfaceReady = false
  private var surfaceHasLoaded = false
  private var themeName = "dark"
  private var bottomInsetPx = 0

  init(sessionID: String, settings: ConnectionSettings) {
    conversationID = sessionID
    self.settings = settings
    cacheKey = settings.profileID.uuidString + ":" + settings.hostID + ":" + sessionID
    subscription = AgentChatSubscription(conversationID: sessionID)
    composer = Self.composers[cacheKey] ?? AgentChatComposerState()
    web.onReady = { [weak self] in self?.surfaceDidBecomeReady() }
    web.onEarlier = { [weak self] generation, cursor in self?.loadEarlier(generation: generation, cursor: cursor) }
    web.onFailure = { [weak self] reason in self?.setUnavailable(reason) }
    web.onReset = { [weak self] in self?.surfaceWasReset() }
  }

  deinit {
    attachmentTasks.values.forEach { $0.cancel() }
    uploadTimeout?.cancel()
  }

  var outgoingText: String {
    ComposerPayload.build(
      draft: composer.draft,
      links: sharedLinks,
      references: attachmentQueue.references
    )
  }

  var canSend: Bool {
    unavailable == nil
      && (snapshot == nil || capabilities.send)
      && !composer.pending
      && queuedDraftText == nil
      && attachmentQueue.allReady
      && !outgoingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && outgoingText.utf16.count <= 16_000
  }
  var liveBannerStatus: String? {
    let quiet: Set<String> = [
      "",
      "可以继续对话",
      "Agent 正在处理",
      "正在连接…",
      "正在验证连接…",
      "正在读取对话…",
    ]
    if quiet.contains(status) { return nil }
    return status
  }

  var isWorking: Bool {
    status == "Agent 正在处理"
  }

  var receiptLabel: String? {
    if queuedDraftText != nil { return "重连后将自动发送" }
    switch composer.state {
    case .accepted, .delivered, .observed, nil: return nil
    case .uncertain: return "上次发送未收到确认，可先检查内容"
    case .failed: return "发送失败，点发送重试"
    }
  }

  func dismissNotice() {
    composer.clearNotice()
  }

  func setTheme(isDark: Bool) {
    let next = isDark ? "dark" : "light"
    guard next != themeName else { return }
    themeName = next
    if surfaceReady {
      web.receive(["op": "theme", "theme": themeName])
    }
  }

  func updateBottomInset(_ height: Double) {
    let rounded = max(0, Int(ceil(height)))
    guard abs(rounded - bottomInsetPx) >= 1 else { return }
    bottomInsetPx = rounded
    if surfaceReady {
      web.receive(["op": "inset", "bottom": bottomInsetPx])
    }
  }

  func start() {
    guard !started else { return }
    started = true
    connect()
  }
  func stop() {
    guard started else { return }
    started = false
    disconnect()
  }
  func reconnect() { guard started else { return }; disconnect(); connect() }

  /// Called when returning to `.active`: starts if stopped on `.background`, or probes
  /// the live socket if the app only transitioned through `.inactive` (brief lock / shade).
  func handleForegroundReturn() {
    if !started {
      start()
      return
    }
    if let client, connected {
      client.probeAlive(timeout: 2.0)
      if !client.isUsingDirectRoute && settings.hasSmartRouteCandidates {
        SmartRouteProber.shared.probeIfNeeded(for: settings, force: true)
      }
    } else if client == nil {
      reconnectWork?.cancel()
      reconnectWork = nil
      connect()
    }
  }

  private func disconnect() {
    connectionTimeout?.cancel(); reconnectWork?.cancel(); receiptTimeout?.cancel(); earlierTimeout?.cancel()
    interruptUploads()
    composer.loseConfirmation("连接或视图已关闭，无法继续确认；请检查终端")
    if subscription.active {
      client?.sendControl(["t": .string(AgentChatProtocol.unsubscribe), "conversationId": .string(conversationID)])
    }
    subscription.end()
    client?.disconnect(); client = nil
    connected = false
    listRequestID = nil; subscribeRequestID = nil; earlierRequestID = nil
    awaitingSnapshot = false
    snapshot = nil; pendingSurface.removeAll()
    web.receive(["op": "clear"])
  }

  /// The WebView threw away its page. Anything the Host produced for the
  /// subscription that page was showing must not land in the new one, so the
  /// subscription ends here and a fresh one starts once the page is ready.
  private func surfaceWasReset() {
    surfaceReady = false
    snapshot = nil
    pendingSurface.removeAll()
    earlierRequestID = nil; earlierTimeout?.cancel()
    interruptUploads()
    capabilities = AgentChatCapabilities(map: nil)
    awaitingSnapshot = false
    guard subscription.active else { return }
    client?.sendControl(["t": .string(AgentChatProtocol.unsubscribe), "conversationId": .string(conversationID)])
    subscription.end()
  }

  private func connect() {
    guard started else { return }
    unavailable = nil
    status = "正在连接…"
    capabilities = AgentChatCapabilities(map: nil)
    if let error = settings.validationError { setUnavailable(error); return }
    let next = TermbridgeClient(settings: settings, listener: self)
    client = next
    next.connect()
    armConnectionTimeout()
  }

  private func armConnectionTimeout() {
    connectionTimeout?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.started else { return }
      self.setUnavailable("Host 尚未提供对话视图，请检查连接或更新 Host 后重试")
    }
    connectionTimeout = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
  }

  private func setUnavailable(_ reason: String) {
    guard started else { return }
    connectionTimeout?.cancel()
    unavailable = reason
    status = "对话模式不可用"
    capabilities = AgentChatCapabilities(map: nil)
    if let queued = queuedDraftText {
      queuedDraftText = nil
      if composer.draft.isEmpty { composer.draft = queued }
    }
    composer.loseConfirmation("对话已不可用，请检查终端中的发送结果")
    onUnavailable?(reason)
  }

  private func subscribe() {
    snapshot = nil
    pendingSurface.removeAll()
    earlierRequestID = nil; earlierTimeout?.cancel()
    capabilities = AgentChatCapabilities(map: nil)
    subscription.begin()
    let requestID = UUID().uuidString
    subscribeRequestID = requestID
    awaitingSnapshot = true
    client?.sendControl(["t": .string(AgentChatProtocol.subscribe),
      "requestId": .string(requestID), "conversationId": .string(conversationID),
      "generation": .int(Int64(subscription.generation))])
    status = "正在读取对话…"
    armConnectionTimeout()
  }

  func removeSharedLink(_ id: UUID) {
    sharedLinks.removeAll { $0.id == id }
  }

  func addFiles(_ urls: [URL]) {
    guard capabilities.attachments else {
      attachmentError = "当前 Host 暂不支持在对话视图发送附件"
      return
    }
    let allowsNonImages = capabilities.fileAttachments
    for url in urls {
      let isVideo = AttachmentPreparation.isVideoURL(url)
      prepareAttachment(name: url.lastPathComponent, isVideo: isVideo) {
        let prepared = try await TerminalAttachmentReader.shared.read(url)
        if !prepared.isImage && !allowsNonImages {
          throw AttachmentPreparation.Failure.image
        }
        return prepared
      }
    }
  }

  func addPhotos(_ photos: [PhotosPickerItem]) {
    guard capabilities.attachments else {
      attachmentError = "当前 Host 暂不支持在对话视图发送附件"
      return
    }
    let allowsVideos = capabilities.fileAttachments
    for photo in photos {
      let isVideo = photo.isVideoSelectionHint
      prepareAttachment(name: isVideo ? "视频" : "照片", isVideo: isVideo) {
        guard let transfer = try await photo.loadTransferable(type: TerminalMediaTransfer.self) else {
          throw isVideo ? AttachmentPreparation.Failure.video : AttachmentPreparation.Failure.image
        }
        if transfer.attachment.isVideo && !allowsVideos {
          throw AttachmentPreparation.Failure.video
        }
        return transfer.attachment
      }
    }
  }

  func pasteClipboard() {
    if capabilities.attachments, UIPasteboard.general.hasImages,
      let type = UIPasteboard.general.types.first(where: { UTType($0)?.conforms(to: .image) == true }),
      let data = UIPasteboard.general.data(forPasteboardType: type)
    {
      prepareAttachment(name: "粘贴的图片") {
        try await TerminalAttachmentReader.shared.imageData(data)
      }
      return
    }
    if let text = UIPasteboard.general.string, !text.isEmpty {
      let existing = composer.draft
      composer.draft = existing.isEmpty ? text : "\(existing)\(text)"
    }
  }

  func removeAttachment(_ id: UUID) {
    attachmentTasks.removeValue(forKey: id)?.cancel()
    if let item = attachmentQueue.items.first(where: { $0.id == id }),
      case .uploading = item.state
    {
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

  private func prepareAttachment(
    name: String,
    isVideo: Bool = false,
    work: @escaping () async throws -> PreparedAttachment
  ) {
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

  private func interruptUploads() {
    uploadTimeout?.cancel()
    uploadTimeout = nil
    attachmentQueue.interrupt()
  }

  private func flushAttachments() {
    guard started, connected, subscription.active, snapshot != nil, capabilities.attachments,
      let chunk = attachmentQueue.nextChunk(session: conversationID)
    else { return }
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
      self.attachmentQueue.finish(
        request: chunk.request,
        session: chunk.session,
        path: nil,
        error: "上传超时，结果未确认；可重新上传"
      )
      self.uploadTimeout = nil
      self.flushAttachments()
    }
    uploadTimeout = work
    let timeoutSeconds: TimeInterval = chunk.totalChunks > 1 ? 25 : 45
    DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
  }

  private func handleUploadResult(_ message: ControlMessage) {
    guard message.string("sessionId") == conversationID,
      let request = message.string("id") else { return }
    if let ackIndex = message.int("ackChunkIndex"), message.string("error") == nil, message.string("path") == nil {
      if let nextChunk = attachmentQueue.acknowledgeChunk(
        request: request,
        session: conversationID,
        chunkIndex: ackIndex
      ) {
        sendUploadChunk(nextChunk)
      }
      return
    }
    guard attachmentQueue.finish(
      request: request,
      session: conversationID,
      path: message.string("path"),
      error: message.string("error")
    )
    else { return }
    uploadTimeout?.cancel()
    uploadTimeout = nil
    flushAttachments()
  }

  @MainActor
  func consumeStagedShares() {
    let pending = ShareHandoffStore.shared.peekForSession(conversationID)
    guard !pending.isEmpty, !pending.contains(where: { !$0.files.isEmpty }) else { return }
    let payloads = ShareHandoffStore.shared.takeForSession(conversationID)
    for payload in payloads {
      for card in payload.links where !sharedLinks.contains(where: { $0.url == card.url }) {
        sharedLinks.append(card)
      }
      let cleanText = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleanText.isEmpty {
        let existing = composer.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        composer.draft = existing.isEmpty ? cleanText : "\(existing)\n\(cleanText)"
      }
    }
  }

  @MainActor
  func send() {
    IMEComposerResponder.commitActiveMarkedText()
    guard canSend else { return }
    let text: String
    if !sharedLinks.isEmpty || !attachmentQueue.items.isEmpty {
      text = outgoingText
      composer.draft = text
      sharedLinks = []
      attachmentQueue.clear()
    } else {
      text = composer.draft
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

    // If the session is still handshaking / reconnecting or the WebView is warming up,
    // queue this prompt instead of silently dropping the user's first tap.
    if !connected || !subscription.active || !surfaceReady || snapshot == nil || client == nil {
      queuedDraftText = text
      composer.draft = ""
      status = "正在连接，就绪后自动发送…"
      if started, client == nil {
        reconnectWork?.cancel()
        reconnectWork = nil
        connect()
      }
      return
    }
    dispatchSend(text)
  }

  private func flushQueuedSendIfReady() {
    guard let queued = queuedDraftText else { return }
    guard unavailable == nil else {
      queuedDraftText = nil
      if composer.draft.isEmpty { composer.draft = queued }
      return
    }
    guard connected, subscription.active, surfaceReady, snapshot != nil, client != nil else { return }
    guard capabilities.send else {
      queuedDraftText = nil
      if composer.draft.isEmpty { composer.draft = queued }
      return
    }
    guard !composer.pending else { return }
    queuedDraftText = nil
    dispatchSend(queued)
  }

  private func dispatchSend(_ text: String) {
    guard let activeClient = client, connected, subscription.active, capabilities.send else {
      queuedDraftText = text
      return
    }
    composer.draft = text
    let requestID = UUID().uuidString
    let generation = subscription.generation
    composer.begin(requestID: requestID, generation: generation)
    let submitted = composer.submittedText ?? text
    let sent = activeClient.sendControl(
      [
        "t": .string(AgentChatProtocol.send),
        "requestId": .string(requestID),
        "conversationId": .string(conversationID),
        "text": .string(submitted),
      ],
      completion: { [weak self, weak activeClient] error in
        guard let self, let error else { return }
        _ = error
        // Local OS socket write failed BEFORE bytes left the device: honestly mark as
        // `.failed` (never delivered) and auto-queue for resend once reconnected.
        if self.composer.markTransportFailed("连接已断开，正在重连并自动重发…", requestID: requestID, generation: generation) {
          self.receiptTimeout?.cancel()
          self.composer.draft = ""
          self.queuedDraftText = submitted
          if self.client === activeClient {
            self.status = "连接中断，正在重连…"
          }
        }
      }
    )
    if !sent {
      let receipt = AgentChatDelivery(map: ["requestId": .string(requestID),
        "conversationId": .string(conversationID), "generation": .int(Int64(generation)),
        "state": .string("failed"), "error": .string("消息未写入连接，正在重连并自动重发…")])!
      composer.apply(receipt)
      composer.draft = ""
      queuedDraftText = submitted
      if started { reconnect() }
      return
    }
    receiptTimeout?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.composer.requestID == requestID,
        self.composer.generation == generation else { return }
      self.composer.loseConfirmation("等待确认超时，请在终端检查；不会自动重发")
    }
    receiptTimeout = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
  }

  private func loadEarlier(generation: Int, cursor: Int) {
    guard started, connected, surfaceReady, snapshot != nil, capabilities.history,
      subscription.generation == generation, earlierRequestID == nil else { return }
    let requestID = UUID().uuidString
    guard let fields = subscription.earlier(requestID: requestID, cursor: cursor) else { return }
    guard client?.sendControl(fields) == true else {
      status = "历史请求未写入连接，请重连后重试"
      return
    }
    earlierRequestID = requestID
    // Without a deadline an unanswered page request disables the renderer's
    // "earlier" button for the rest of the subscription.
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.earlierRequestID == requestID,
        self.subscription.generation == generation else { return }
      self.earlierRequestID = nil
      self.status = "加载更早记录超时，请重试"
    }
    earlierTimeout = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
  }

  private func surfaceDidBecomeReady() {
    let reloaded = surfaceHasLoaded
    surfaceHasLoaded = true
    surfaceReady = true
    web.receive(["op": "theme", "theme": themeName])
    if bottomInsetPx > 0 {
      web.receive(["op": "inset", "bottom": bottomInsetPx])
    }
    if reloaded {
      // A reloaded page has no transcript and the old one cannot be replayed
      // faithfully, so the Host sends a fresh bounded snapshot instead.
      composer.loseConfirmation("对话页面重新加载，请检查之前的发送结果")
      receiptTimeout?.cancel()
      guard started, connected else { return }
      subscribe()
      return
    }
    guard let snapshot else { return }
    web.receive(agentChatSurfaceMessage(snapshot, op: "snapshot"))
    for message in pendingSurface { web.receive(agentChatSurfaceMessage(message, op: "append")) }
    pendingSurface.removeAll()
    flushQueuedSendIfReady()
  }

  private func handle(_ message: ControlMessage) {
    switch message.type {
    case AgentChatProtocol.listResult:
      guard message.string("requestId") == listRequestID else { return }
      listRequestID = nil
      let item = message.fields["conversations"]?.arrayValue?.compactMap {
        $0.mapValue.flatMap(AgentChatConversation.init(map:))
      }.first { $0.conversationID == conversationID }
      guard let item, item.chat else {
        setUnavailable(item?.reason ?? "此会话没有可读取的 Agent 对话记录，请使用终端")
        return
      }
      subscribe()
    case AgentChatProtocol.snapshot, AgentChatProtocol.append:
      guard subscription.accepts(message) else { return }
      if message.type == AgentChatProtocol.snapshot {
        guard let subscribeRequestID, message.string("requestId") == subscribeRequestID else { return }
        connectionTimeout?.cancel()
        awaitingSnapshot = false
        snapshot = message
        pendingSurface.removeAll()
        // A rewind replaces the transcript; a cursor into the old one is dead.
        earlierRequestID = nil; earlierTimeout?.cancel()
      } else if snapshot == nil { return }
      capabilities = AgentChatCapabilities(map: message.fields["capabilities"]?.mapValue)
      if let rawMessages = message.fields["messages"]?.arrayValue {
        let userTexts: [String] = rawMessages.compactMap { item in
          guard let map = item.mapValue, map["role"]?.stringValue == "user",
            let blocks = map["blocks"]?.arrayValue
          else { return nil }
          let joined = blocks.compactMap { block -> String? in
            guard let b = block.mapValue, b["type"]?.stringValue == "text" else { return nil }
            return b["text"]?.stringValue
          }.joined(separator: "\n")
          return joined.isEmpty ? nil : joined
        }
        if !userTexts.isEmpty {
          composer.reconcileObservedUserTexts(userTexts)
        }
      }
      status = message.string("status") == "working" ? "Agent 正在处理" : "可以继续对话"
      if message.string("status") == "unavailable" {
        setUnavailable(message.string("error") ?? capabilities.degraded ?? "对话模式不可用")
      } else {
        flushAttachments()
        flushQueuedSendIfReady()
      }
      if surfaceReady {
        web.receive(agentChatSurfaceMessage(message, op: message.type == AgentChatProtocol.snapshot ? "snapshot" : "append"))
      } else if message.type == AgentChatProtocol.append {
        // Keep the pre-ready queue bounded. A reload obtains a fresh snapshot.
        pendingSurface.append(message)
        if pendingSurface.count > 32 { reconnect() }
      }
    case AgentChatProtocol.earlierResult:
      guard subscription.accepts(message), let earlierRequestID,
        message.string("requestId") == earlierRequestID else { return }
      self.earlierRequestID = nil
      earlierTimeout?.cancel()
      // A failed page must not hide the renderer's earlier-page button.
      if let error = message.string("error") { status = error; return }
      web.receive(agentChatSurfaceMessage(message, op: "earlier"))
    case AgentChatProtocol.delivery:
      guard subscription.accepts(message), let receipt = AgentChatDelivery(map: message.fields),
        composer.apply(receipt) else { return }
      if !composer.pending { receiptTimeout?.cancel() }
    case "session_upload_result":
      handleUploadResult(message)
    case "error":
      let requestID = message.string("requestId")
      if let requestID, requestID == earlierRequestID {
        earlierRequestID = nil; earlierTimeout?.cancel()
        status = message.string("message") ?? "无法加载更早记录，请重试"
      } else if (requestID != nil && (requestID == listRequestID || requestID == subscribeRequestID))
        || (requestID == nil && (listRequestID != nil || awaitingSnapshot)) {
        // An untagged error is only fatal while the open handshake is still
        // outstanding; the retained subscription ID is for rewinds.
        setUnavailable(message.string("message") ?? "Host 无法打开对话，请更新 Host 后重试")
      }
    default: break
    }
  }
}

extension AgentChatViewModel: TermbridgeClientListener {
  func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    guard self.client === client, started else { return }
    switch state {
    case .connecting: status = "正在连接…"
    case .authenticating: status = "正在验证连接…"
    case .connected: break
    case .disconnected, .failed:
      connected = false
      interruptUploads()
      composer.loseConfirmation("连接中断，无法继续确认；请检查终端")
      connectionTimeout?.cancel()
      subscription.end()
      status = "连接中断，正在重连…"
      let fatal: Bool
      if case .failed(let error) = state {
        fatal = ["password", "authentication", "fingerprint", "invalid"].contains {
          error.localizedCaseInsensitiveContains($0)
        }
        if fatal { setUnavailable(error) }
      } else { fatal = false }
      guard !fatal else { return }
      reconnectWork?.cancel()
      let delay: TimeInterval = queuedDraftText != nil ? 0.45 : 2.0
      let work = DispatchWorkItem { [weak self] in self?.reconnect() }
      reconnectWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }
  func clientIsReady(_ client: TermbridgeClient) {
    guard self.client === client, started else { return }
    connected = true
    // Subscribe directly instead of blocking on a full-fleet `agent_chat_list` round-trip.
    // The Host's `agent_chat_subscribe` handler refreshes only this conversation's backend
    // and returns an authoritative `unavailable` snapshot if chat is unsupported.
    subscribe()
  }
  func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    guard self.client === client, started else { return }
    handle(message)
  }
  func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
