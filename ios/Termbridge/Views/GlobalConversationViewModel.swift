import Combine
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct GlobalPendingImage: Identifiable, Equatable {
  let id: UUID
  let name: String
  let mime: String
  let data: Data
  let thumbnailData: Data?
  let durationSeconds: Double?

  init(
    id: UUID,
    name: String,
    mime: String,
    data: Data,
    thumbnailData: Data? = nil,
    durationSeconds: Double? = nil
  ) {
    self.id = id
    self.name = name
    self.mime = mime
    self.data = data
    self.thumbnailData = thumbnailData
    self.durationSeconds = durationSeconds
  }

  var isVideo: Bool { mime.hasPrefix("video/") }
  var thumbnail: UIImage? { UIImage(data: thumbnailData ?? data) }
}

@MainActor
final class GlobalConversationViewModel: ObservableObject {
  @Published private(set) var timelineItems: [BrainTimelineItem] = []
  @Published private(set) var messages: [BrainMessageInfo] = []
  @Published private(set) var tasks: [BrainTaskInfo] = []
  @Published private(set) var deliverables: [BrainDeliverableInfo] = []
  @Published private(set) var toolCatalog: [BrainToolDescriptorInfo] = []
  @Published private(set) var history: [BrainConversationSummaryInfo] = []
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var isLoading = true
  @Published private(set) var composerStatus: String?
  @Published private(set) var supportsSilentWorkflow = false
  @Published private(set) var supportsDictation = false
  @Published private(set) var supportsSilentCall = false
  @Published private(set) var localBrainCapability: LocalBrainCapabilityInfo?
  @Published private(set) var isCancelling = false
  @Published private(set) var pendingImages: [GlobalPendingImage] = []
  @Published private(set) var sharedLinks: [SharedLinkCard] = []
  @Published private(set) var isPreparingAttachments = false
  @Published var attachmentError: String?
  @Published private(set) var pendingOpenSession: BrainSessionNavigation?
  @Published var modelTier: BrainModelTier = .advanced
  @Published var draft = ""

  let call = GlobalCallController()
  let dictation = ComposerDictationController()

  private var timeline = BrainTimelineState()
  private var cancellables: Set<AnyCancellable> = []
  private var client: TermbridgeClient?
  private var reconnectWork: DispatchWorkItem?
  private var pollWork: DispatchWorkItem?
  private var unacceptedWatchdog: DispatchWorkItem?
  private var pendingRequestID: String?
  private var pendingText: String?
  private var pendingCreatedAtMilliseconds: Double = 0
  private var pendingWorkflow: BrainWorkflow = .standard
  private var pendingModelTier: BrainModelTier = .advanced
  private var pendingAttachment: BrainImageAttachmentInfo?
  private var pendingAccepted = false
  private var consecutiveReconnectFailures = 0
  private var handledNavigationIDs: Set<String> = []
  private let profileID: UUID?
  private var fatal = false
  var started = false

  init(profileID: UUID? = nil, initialDraft: String? = nil) {
    self.profileID = profileID
    if let initialDraft, !initialDraft.isEmpty {
      self.draft = initialDraft
    }
    call.send = { [weak self] fields in
      self?.client?.sendControl(fields) == true
    }
    dictation.send = { [weak self] fields in
      self?.client?.sendControl(fields) == true
    }
    dictation.onDraftUpdated = { [weak self] text in
      self?.draft = text
    }
    dictation.onAutoSubmit = { [weak self] in
      self?.send()
    }
    call.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    dictation.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
  }

  var isConnected: Bool { connectionState == .connected }

  var activeCancellableRequestID: String? {
    timeline.activeSilentRequestID(
      pendingRequestID: pendingRequestID,
      pendingWorkflow: pendingWorkflow
    )
  }

  var isGenerating: Bool {
    pendingRequestID != nil || timeline.hasActiveStreamingDraft || activeCancellableRequestID != nil
  }

  var canSend: Bool {
    !fatal
      && !isPreparingAttachments
      && pendingRequestID == nil
      && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !pendingImages.isEmpty
        || !sharedLinks.isEmpty)
  }

  var connectionLabel: String {
    switch connectionState {
    case .connecting: return "正在连接…"
    case .authenticating: return "正在认证…"
    case .connected: return SettingsStore.profile(id: profileID).displayName
    case .disconnected: return "未连接"
    case .failed(let message): return message
    }
  }

  func start() {
    guard !started else { return }
    started = true
    connectNow()
  }

  func stop() {
    started = false
    pendingOpenSession = nil
    call.stop()
    dictation.cancel()
    reconnectWork?.cancel()
    pollWork?.cancel()
    unacceptedWatchdog?.cancel()
    reconnectWork = nil
    pollWork = nil
    unacceptedWatchdog = nil
    client?.disconnect()
    client = nil
  }

  /// Actively probes liveness when returning to foreground so zombie sockets are
  /// replaced before the user taps Send.
  func handleForegroundReturn() {
    guard started, !fatal else { return }
    if let client, isConnected {
      client.probeAlive(timeout: 2.0)
    } else if client == nil || connectionState == .disconnected {
      consecutiveReconnectFailures = 0
      reconnectWork?.cancel()
      reconnectWork = nil
      connectNow()
    }
  }

  func consumePendingOpenSession(_ id: String) {
    if pendingOpenSession?.id == id {
      pendingOpenSession = nil
    }
  }

  func toggleDictation() {
    guard isConnected, !call.isActive else { return }
    if dictation.isActive {
      dictation.finish(shouldSubmit: false)
    } else {
      dictation.start(initialDraft: draft)
    }
  }

  func prepareForVoiceCall() {
    if dictation.isActive {
      dictation.cancel()
    }
  }

  func refresh() {
    guard let client, isConnected else {
      consecutiveReconnectFailures = 0
      fatal = false
      connectNow()
      return
    }
    client.sendControl(["t": .string("brain_snapshot")])
  }

  func send() {
    IMEComposerResponder.commitActiveMarkedText()
    if dictation.isActive {
      dictation.finish(shouldSubmit: true)
      return
    }
    guard canSend else { return }
    let hasImages = pendingImages.contains { !$0.isVideo }
    let hasVideos = pendingImages.contains { $0.isVideo }
    let text = SharedIncomingPayload.composeGlobalMessage(
      draft: draft,
      links: sharedLinks,
      hasImages: hasImages,
      hasVideos: hasVideos
    )

    var importedAttachment: BrainImageAttachmentInfo?
    if !pendingImages.isEmpty {
      do {
        let inputs = pendingImages.map {
          IOSSelectedAssetStore.ImportInput(name: $0.name, mime: $0.mime, data: $0.data)
        }
        importedAttachment = try IOSSelectedAssetStore.shared.importBatch(inputs: inputs)
      } catch {
        attachmentError = error.localizedDescription
        return
      }
    }

    let requestID = UUID().uuidString.lowercased()
    let workflow: BrainWorkflow = supportsSilentWorkflow ? .silent : .standard
    let tier = modelTier
    pendingRequestID = requestID
    pendingText = text
    pendingCreatedAtMilliseconds = Date().timeIntervalSince1970 * 1_000
    pendingWorkflow = workflow
    pendingModelTier = tier
    pendingAttachment = importedAttachment
    pendingAccepted = false
    isCancelling = false
    draft = ""
    sharedLinks = []
    pendingImages = []

    if isConnected, client != nil {
      composerStatus = "正在发送…"
      syncPublishedTimeline()
      let sent = sendRequest(
        requestID: requestID,
        text: text,
        workflow: workflow,
        modelTier: tier,
        attachment: importedAttachment,
        completion: { [weak self] error in
          guard let self, error != nil, self.pendingRequestID == requestID, !self.pendingAccepted else { return }
          self.composerStatus = "连接中断，正在重连并自动重发…"
        }
      )
      if sent {
        armUnacceptedWatchdog(for: requestID)
        schedulePoll()
      } else {
        composerStatus = "正在重连，就绪后自动发送…"
        consecutiveReconnectFailures = 0
        connectNow()
      }
    } else {
      composerStatus = "正在连接，就绪后自动发送…"
      syncPublishedTimeline()
      if client == nil {
        consecutiveReconnectFailures = 0
        reconnectWork?.cancel()
        reconnectWork = nil
        connectNow()
      }
    }
  }

  func cancelActiveGeneration() {
    guard isConnected, let requestID = activeCancellableRequestID, !isCancelling else { return }
    isCancelling = true
    composerStatus = "正在停止…"
    if client?.sendControl([
      "t": .string(BrainSilentProtocol.cancel),
      "requestId": .string(requestID),
    ]) != true {
      isCancelling = false
      composerStatus = "连接未就绪，无法停止"
    }
  }

  func addPhotos(_ items: [PhotosPickerItem]) {
    guard !items.isEmpty else { return }
    let remaining = max(0, IOSSelectedAssetStore.maxItems - pendingImages.count)
    guard remaining > 0 else {
      attachmentError = "单次最多附加 \(IOSSelectedAssetStore.maxItems) 个图片或视频"
      return
    }
    let batch = Array(items.prefix(remaining))
    isPreparingAttachments = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isPreparingAttachments = false }
      for item in batch {
        do {
          guard let transfer = try await item.loadTransferable(type: TerminalMediaTransfer.self) else {
            self.attachmentError = item.isVideoSelectionHint ? "无法读取所选视频" : "无法读取所选照片"
            continue
          }
          self.appendPreparedImage(transfer.attachment)
        } catch {
          self.attachmentError = error.localizedDescription
        }
      }
    }
  }

  func addImageFiles(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    let remaining = max(0, IOSSelectedAssetStore.maxItems - pendingImages.count)
    guard remaining > 0 else {
      attachmentError = "单次最多附加 \(IOSSelectedAssetStore.maxItems) 个图片或视频"
      return
    }
    let batch = Array(urls.prefix(remaining))
    isPreparingAttachments = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isPreparingAttachments = false }
      for url in batch {
        do {
          let prepared = try await TerminalAttachmentReader.shared.read(url)
          guard prepared.isImage || prepared.isVideo else {
            self.attachmentError = "Global 对话暂仅支持图片或视频附件（JPEG / PNG / WebP / MP4 / MOV）"
            continue
          }
          self.appendPreparedImage(prepared)
        } catch {
          self.attachmentError = error.localizedDescription
        }
      }
    }
  }

  func pasteImageFromClipboard() {
    guard UIPasteboard.general.hasImages,
      let type = UIPasteboard.general.types.first(where: { UTType($0)?.conforms(to: .image) == true }),
      let data = UIPasteboard.general.data(forPasteboardType: type)
    else {
      attachmentError = "剪贴板中没有图片"
      return
    }
    guard pendingImages.count < IOSSelectedAssetStore.maxItems else {
      attachmentError = "单次最多附加 \(IOSSelectedAssetStore.maxItems) 张图片"
      return
    }
    isPreparingAttachments = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isPreparingAttachments = false }
      do {
        let prepared = try await TerminalAttachmentReader.shared.imageData(data)
        self.appendPreparedImage(prepared)
      } catch {
        self.attachmentError = error.localizedDescription
      }
    }
  }

  func removePendingImage(_ id: UUID) {
    pendingImages.removeAll { $0.id == id }
  }

  func removeSharedLink(_ id: UUID) {
    sharedLinks.removeAll { $0.id == id }
  }

  func consumeStagedShares() {
    let payloads = ShareHandoffStore.shared.takeForGlobal()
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
      draft = existing.isEmpty ? cleanText : "\(existing)\n\(cleanText)"
    }
    let mediaURLs = payload.resolvedMediaFileURLs
    if !mediaURLs.isEmpty {
      addImageFiles(mediaURLs)
    }
    if payload.hasNonMediaFiles {
      attachmentError = "Global 对话暂仅支持图片或视频附件；其他文件可发送到具体会话。"
    }
  }

  func newConversation() {
    guard isConnected, pendingRequestID == nil, activeCancellableRequestID == nil else { return }
    timeline.clearStreamingDrafts()
    client?.sendControl(["t": .string("brain_new")])
  }

  func clearConversation() {
    guard isConnected, pendingRequestID == nil, activeCancellableRequestID == nil else { return }
    timeline.clearStreamingDrafts()
    client?.sendControl(["t": .string("brain_clear")])
  }

  func restoreHistory(_ conversation: BrainConversationSummaryInfo) {
    guard isConnected, pendingRequestID == nil, activeCancellableRequestID == nil else { return }
    timeline.clearStreamingDrafts()
    client?.sendControl([
      "t": .string("brain_restore"),
      "conversationId": .string(conversation.id),
    ])
  }

  private func appendPreparedImage(_ prepared: PreparedAttachment) {
    guard pendingImages.count < IOSSelectedAssetStore.maxItems else { return }
    pendingImages.append(
      GlobalPendingImage(
        id: UUID(),
        name: prepared.name,
        mime: prepared.mime,
        data: prepared.data,
        thumbnailData: prepared.thumbnailData,
        durationSeconds: prepared.durationSeconds
      ))
  }

  private func syncPublishedTimeline() {
    var merged = timeline.mergedMessages()
    var items = timeline.buildTimelineItems()
    if let pendingRequestID, let pendingText, !pendingText.isEmpty,
      !merged.contains(where: { $0.id == pendingRequestID })
    {
      let optimistic = BrainMessageInfo(
        id: pendingRequestID,
        role: "user",
        text: pendingText,
        createdAtMilliseconds: pendingCreatedAtMilliseconds
      )
      merged.append(optimistic)
      items.append(.message(optimistic))
    }
    messages = merged
    tasks = timeline.tasks
    deliverables = timeline.deliverables
    history = timeline.history
    timelineItems = items
  }

  private func clearPendingState() {
    unacceptedWatchdog?.cancel()
    unacceptedWatchdog = nil
    pendingRequestID = nil
    pendingText = nil
    pendingCreatedAtMilliseconds = 0
    pendingAttachment = nil
    pendingAccepted = false
    isCancelling = false
  }

  private func armUnacceptedWatchdog(for requestID: String) {
    unacceptedWatchdog?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.pendingRequestID == requestID, !self.pendingAccepted else { return }
      if let client = self.client, self.isConnected {
        client.probeAlive(timeout: 2.0)
      } else if self.started, !self.fatal {
        self.connectNow()
      }
    }
    unacceptedWatchdog = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
  }

  private func connectNow() {
    reconnectWork?.cancel()
    pollWork?.cancel()
    reconnectWork = nil
    pollWork = nil
    client?.disconnect()
    client = nil
    fatal = false

    let settings = SettingsStore.profile(id: profileID)
    guard SettingsStore.isConfigured else {
      connectionState = .disconnected
      isLoading = false
      return
    }
    if let error = settings.validationError {
      connectionState = .failed(error)
      isLoading = false
      return
    }
    let next = TermbridgeClient(
      settings: settings,
      listener: self,
      quietDiagnostics: consecutiveReconnectFailures > 0
    )
    client = next
    next.connect()
  }

  @discardableResult
  private func sendRequest(
    requestID: String,
    text: String,
    workflow: BrainWorkflow,
    modelTier: BrainModelTier,
    attachment: BrainImageAttachmentInfo?,
    completion: ((Error?) -> Void)? = nil
  ) -> Bool {
    var fields: [String: MessagePackValue] = [
      "t": .string("brain_send"),
      "requestId": .string(requestID),
      "text": .string(text),
      "clientPlatform": .string("ios"),
    ]
    if workflow == .silent {
      fields["workflow"] = .string(workflow.rawValue)
      fields["modelTier"] = .string(modelTier.rawValue)
    }
    let backend = GlobalBrainBackend.from(
      rawValue: UserDefaults.standard.string(forKey: GlobalBrainBackend.defaultsKey)
    )
    if backend == .localAgy {
      fields["backend"] = .string(backend.rawValue)
      let model = (UserDefaults.standard.string(forKey: GlobalBrainBackend.localModelDefaultsKey) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !model.isEmpty && model != LocalBrainModelOption.autoFollowMac.id {
        fields["localModel"] = .string(model)
      }
    }
    if let attachment {
      fields["imageAttachment"] = attachment.messagePackValue
    }
    return client?.sendControl(fields, completion: completion) == true
  }

  private func schedulePoll() {
    pollWork?.cancel()
    pollWork = nil
    guard started, isConnected else { return }
    let interval: TimeInterval = (pendingRequestID != nil || timeline.hasActiveWork) ? 2.5 : 15.0
    let work = DispatchWorkItem { [weak self] in self?.refresh() }
    pollWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
  }

  private func scheduleReconnect(_ message: String) {
    connectionState = .failed(message)
    isLoading = false
    fatal = !shouldRetry(message)
    guard started, !fatal else { return }
    let delay: TimeInterval = (pendingRequestID != nil && !pendingAccepted && consecutiveReconnectFailures == 0)
      ? 0.45
      : BrainTimelineState.reconnectDelaySeconds(attempt: consecutiveReconnectFailures)
    consecutiveReconnectFailures += 1
    let work = DispatchWorkItem { [weak self] in self?.connectNow() }
    reconnectWork?.cancel()
    reconnectWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func shouldRetry(_ message: String) -> Bool {
    let fatalWords = ["password", "fingerprint", "authentication", "host not found", "invalid"]
    return !fatalWords.contains { message.localizedCaseInsensitiveContains($0) }
  }
}

extension GlobalConversationViewModel: TermbridgeClientListener {
  nonisolated func client(_ client: TermbridgeClient, changedState state: ConnectionState) {
    Task { @MainActor in
      guard self.client === client else { return }
      connectionState = state
      switch state {
      case .disconnected:
        call.stop(error: call.isActive ? "网络连接已断开。" : nil)
        dictation.cancel(sendRemoteCancel: false)
        if !fatal { scheduleReconnect("已断开连接") }
      case .failed(let message):
        call.stop(error: call.isActive ? message : nil)
        dictation.cancel(sendRemoteCancel: false)
        scheduleReconnect(message)
      default:
        break
      }
    }
  }

  nonisolated func clientIsReady(_ client: TermbridgeClient) {
    Task { @MainActor in
      guard self.client === client else { return }
      consecutiveReconnectFailures = 0
      refresh()
      if let pendingRequestID, let pendingText, !pendingAccepted {
        composerStatus = "正在发送…"
        let sent = sendRequest(
          requestID: pendingRequestID,
          text: pendingText,
          workflow: pendingWorkflow,
          modelTier: pendingModelTier,
          attachment: pendingAttachment
        )
        if sent {
          armUnacceptedWatchdog(for: pendingRequestID)
        }
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedControl message: ControlMessage) {
    Task { @MainActor in
      guard self.client === client else { return }
      switch message.type {
      case "brain_snapshot_result":
        consecutiveReconnectFailures = 0
        supportsSilentWorkflow = message.supportsSilentWorkflow
        supportsDictation = message.supportsDictation
        supportsSilentCall = message.supportsSilentCall
        localBrainCapability = message.localBrainCapability()
        toolCatalog = message.brainToolCatalog()
        timeline.applySnapshot(
          messages: message.brainMessages(),
          tasks: message.brainTasks(),
          toolResults: message.brainToolResults(),
          deliverables: message.brainDeliverables(),
          executionEvents: message.brainExecutionEvents(),
          history: message.brainHistory()
        )
        isLoading = false
        if let pendingRequestID, timeline.snapshotCompletes(requestID: pendingRequestID) {
          clearPendingState()
          composerStatus = nil
        }
        syncPublishedTimeline()
        schedulePoll()

      case "brain_execution_event":
        if let event = message.brainExecutionEvent() {
          timeline.applyExecutionEvent(event)
          if event.requestID == pendingRequestID,
            BrainExecutionTrace.terminalPhases.contains(event.phase)
          {
            isCancelling = false
            if event.phase == "fork_cancelled" {
              composerStatus = "已停止生成"
            }
          }
          syncPublishedTimeline()
          schedulePoll()
        }

      case "brain_voice_tool_result":
        if let result = message.brainVoiceToolResult() {
          timeline.applyToolResult(result)
          syncPublishedTimeline()
        }

      case BrainSilentProtocol.openSession:
        if let nav = BrainSessionNavigation(message: message),
          handledNavigationIDs.insert(nav.id).inserted
        {
          pendingOpenSession = nav
        }

      case "brain_voice_ready", "brain_voice_transcript", "brain_voice_text",
        "brain_voice_output_audio", "brain_voice_status", "brain_voice_error", "brain_voice_stopped":
        call.receive(message)

      case DictationProtocol.result:
        _ = dictation.receive(message)

      case BrainSilentProtocol.textDelta:
        if let requestID = message.string("requestId"),
          let text = message.string("text")
        {
          let isFinal = message.bool("final") == true
          if timeline.applyTextDelta(requestID: requestID, text: text, isFinal: isFinal) {
            if requestID == pendingRequestID {
              composerStatus = isFinal ? nil : "正在回复…"
            }
            syncPublishedTimeline()
          }
        }

      case BrainSilentProtocol.textResult:
        if let requestID = message.string("requestId") {
          timeline.clearStreamingDraft(requestID: requestID)
          if requestID == pendingRequestID {
            let status = message.string("status")
            clearPendingState()
            composerStatus = status == "cancelled" ? "已停止生成" : nil
          } else {
            isCancelling = false
          }
          syncPublishedTimeline()
          refresh()
        }

      case BrainSilentProtocol.cancelResult:
        isCancelling = false
        if message.bool("cancelled") == true {
          if let requestID = message.string("requestId") {
            timeline.clearStreamingDraft(requestID: requestID)
            if requestID == pendingRequestID {
              clearPendingState()
            }
          }
          composerStatus = "已停止生成"
          syncPublishedTimeline()
          refresh()
        } else {
          composerStatus = "当前回答已结束，无需停止"
        }

      case "brain_accepted":
        if message.string("requestId") == pendingRequestID {
          pendingAccepted = true
          unacceptedWatchdog?.cancel()
          unacceptedWatchdog = nil
          composerStatus = pendingWorkflow == .silent ? "正在执行…" : "已接收…"
        }

      case "error":
        let detail = message.string("message") ?? "Host rejected the request"
        composerStatus = detail
        if let pendingText, !pendingAccepted, draft.isEmpty {
          draft = pendingText
        }
        clearPendingState()
        syncPublishedTimeline()
        if !shouldRetry(detail) {
          client.disconnect()
          self.client = nil
          scheduleReconnect(detail)
        }

      default:
        break
      }
    }
  }

  nonisolated func client(_ client: TermbridgeClient, receivedPTYOutput data: Data, sid: Int) {}
}
