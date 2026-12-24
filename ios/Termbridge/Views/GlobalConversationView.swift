import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct GlobalConversationView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  @AppStorage(ThemePreference.defaultsKey) private var themePreferenceRaw = ThemePreference.system.rawValue
  @StateObject private var model: GlobalConversationViewModel
  @State private var showClearConfirmation = false
  @State private var showCancelConfirmation = false
  @State private var showPhotosPicker = false
  @State private var showFileImporter = false
  @State private var showCallSheet = false
  @State private var previewRequest: ArtifactPreviewRequest?
  @State private var selectedPhotos: [PhotosPickerItem] = []
  @State private var expandedToolCards: Set<String> = []
  @State private var expandedExecutions: Set<String> = []
  @State private var hasRenderedOnce = false
  @State private var lastTimelineID: String?

  var callPresentationID: UUID?
  var phoneActions: IOSPhoneActionCenter?
  let openSession: (String, String, String) -> Void

  init(
    profileID: UUID? = nil,
    initialDraft: String? = nil,
    callPresentationID: UUID? = nil,
    phoneActions: IOSPhoneActionCenter? = nil,
    openSession: @escaping (String, String, String) -> Void
  ) {
    _model = StateObject(
      wrappedValue: GlobalConversationViewModel(profileID: profileID, initialDraft: initialDraft)
    )
    self.callPresentationID = callPresentationID
    self.phoneActions = phoneActions
    self.openSession = openSession
  }

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var themeMenu: some View {
    let activePreset = TerminalThemePreset.from(rawValue: terminalThemeRaw)
    return Menu("主题（\(activePreset.title)）", systemImage: "paintpalette") {
      ForEach(TerminalThemePreset.allCases) { preset in
        Button {
          terminalThemeRaw = preset.rawValue
          themePreferenceRaw = ThemePreference.system.rawValue
        } label: {
          if activePreset == preset {
            Label(preset.title, systemImage: "checkmark")
          } else {
            Text(preset.title)
          }
        }
      }
    }
  }

  private var mainContent: some View {
    VStack(spacing: 0) {
      connectionBar
      if model.call.isActive && !showCallSheet {
        activeCallBar
      }
      timelineScrollView
      attachmentStrip
      composer
    }
    .background(theme.appBackground)
  }

  private var timelineScrollView: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 12) {
          if model.timelineItems.isEmpty && !model.isLoading {
            ContentUnavailableView(
              "开始 Global 对话",
              systemImage: "sparkles",
              description: nil
            )
            .padding(.top, 84)
          }
          ForEach(model.timelineItems) { item in
            timelineRow(for: item)
              .id(item.stableID)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
      }
      .scrollDismissesKeyboard(.interactively)
      .onChange(of: model.timelineItems.last?.stableID) { _, nextID in
        let shouldScroll = BrainTimelineState.shouldFollowLatestTimelineItem(
          firstRender: !hasRenderedOnce,
          wasAtBottom: true,
          previousLastID: lastTimelineID,
          nextLastID: nextID
        )
        hasRenderedOnce = true
        lastTimelineID = nextID
        if shouldScroll, let nextID {
          withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo(nextID, anchor: .bottom)
          }
        }
      }
      .onChange(of: model.messages.last?.text.count ?? 0) { _, _ in
        if let lastID = model.timelineItems.last?.stableID {
          proxy.scrollTo(lastID, anchor: .bottom)
        }
      }
    }
  }

  @ToolbarContentBuilder
  private var toolbarItems: some ToolbarContent {
    ToolbarItemGroup(placement: .topBarTrailing) {
      Button {
        model.prepareForVoiceCall()
        showCallSheet = true
      } label: {
        Image(systemName: model.call.isActive ? "waveform.circle.fill" : "phone.fill")
          .foregroundStyle(model.call.isActive ? theme.appAccent : Color.primary)
      }
      .accessibilityLabel("Global 语音通话")
      .accessibilityIdentifier("global-open-call")
      Button("新对话", systemImage: "plus", action: model.newConversation)
        .disabled(!model.isConnected || model.isGenerating)
      Menu("历史", systemImage: "clock.arrow.circlepath") {
        if model.history.isEmpty {
          Text("暂无历史对话")
        } else {
          ForEach(model.history) { conversation in
            Button {
              model.restoreHistory(conversation)
            } label: {
              Text(conversation.title)
              Text(conversation.updatedAt, style: .relative)
            }
          }
        }
      }
      Menu("更多", systemImage: "ellipsis.circle") {
        if model.supportsSilentWorkflow {
          Picker("执行档位", selection: $model.modelTier) {
            Text("标准思考").tag(BrainModelTier.advanced)
            Text("深度分析").tag(BrainModelTier.deep)
          }
          Divider()
        }
        if !model.toolCatalog.isEmpty {
          Menu("可用工具 (\(model.toolCatalog.count))") {
            ForEach(model.toolCatalog) { tool in
              Text("\(tool.label) · \(tool.category)")
            }
          }
          Divider()
        }
        themeMenu
        Divider()
        Button("刷新", systemImage: "arrow.clockwise", action: model.refresh)
        Button("清空全部历史", systemImage: "trash", role: .destructive) {
          showClearConfirmation = true
        }
        .disabled(model.isGenerating)
      }
    }
  }

  var body: some View {
    mainContent
      .navigationTitle("Global")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(theme.appChrome, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
      .toolbar { toolbarItems }
    .photosPicker(
      isPresented: $showPhotosPicker,
      selection: $selectedPhotos,
      maxSelectionCount: max(1, IOSSelectedAssetStore.maxItems - model.pendingImages.count),
      matching: .any(of: [.images, .videos])
    )
    .onChange(of: selectedPhotos) { _, items in
      guard !items.isEmpty else { return }
      model.addPhotos(items)
      selectedPhotos = []
    }
    .fileImporter(
      isPresented: $showFileImporter,
      allowedContentTypes: [.image, .movie],
      allowsMultipleSelection: true
    ) { result in
      switch result {
      case .success(let urls): model.addImageFiles(urls)
      case .failure(let error): model.attachmentError = error.localizedDescription
      }
    }
    .confirmationDialog(
      "清空全部 Global 历史？",
      isPresented: $showClearConfirmation,
      titleVisibility: .visible
    ) {
      Button("清空", role: .destructive, action: model.clearConversation)
    } message: {
      Text("当前对话及全部已归档对话将被永久删除。")
    }
    .confirmationDialog(
      "停止当前生成？",
      isPresented: $showCancelConfirmation,
      titleVisibility: .visible
    ) {
      Button("停止生成", role: .destructive, action: model.cancelActiveGeneration)
    } message: {
      Text("将中止当前 Global 编排；已派发的终端 Agent 需单独停止。")
    }
    .alert(
      "附件",
      isPresented: Binding(
        get: { model.attachmentError != nil },
        set: { if !$0 { model.attachmentError = nil } }
      )
    ) {
      Button("好", role: .cancel) { model.attachmentError = nil }
    } message: {
      Text(model.attachmentError ?? "")
    }
    .alert(
      "语音听写",
      isPresented: Binding(
        get: { model.dictation.error != nil },
        set: { if !$0 { model.dictation.clearError() } }
      )
    ) {
      Button("好", role: .cancel) { model.dictation.clearError() }
    } message: {
      Text(model.dictation.error ?? "")
    }
    .sheet(isPresented: $showCallSheet) {
      GlobalCallView(
        call: model.call,
        connected: model.isConnected,
        tier: model.modelTier,
        supportsSilentCall: model.supportsSilentCall,
        autoStart: callPresentationID != nil,
        phoneActions: phoneActions
      )
    }
    .sheet(item: $previewRequest) { request in
      ArtifactPreviewView(
        settings: SettingsStore.load(),
        sessionID: request.sessionID,
        target: request.target
      )
    }
    .onAppear {
      model.start()
      model.consumeStagedShares()
      if callPresentationID != nil {
        model.prepareForVoiceCall()
        showCallSheet = true
      }
    }
    .onReceive(ShareHandoffStore.shared.$revision) { _ in
      model.consumeStagedShares()
    }
    .onChange(of: callPresentationID) { _, next in
      if next != nil {
        model.prepareForVoiceCall()
        showCallSheet = true
      }
    }
    .onChange(of: model.pendingOpenSession) { _, next in
      guard let nav = next else { return }
      model.consumePendingOpenSession(nav.id)
      if showCallSheet {
        showCallSheet = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
          openSession(nav.sessionID, nav.name, nav.source)
        }
      } else {
        openSession(nav.sessionID, nav.name, nav.source)
      }
    }
    .onDisappear { model.stop() }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        model.handleForegroundReturn()
      }
    }
  }

  @ViewBuilder
  private func timelineRow(for item: BrainTimelineItem) -> some View {
    switch item {
    case .message(let message):
      BrainMessageBubble(
        message: message,
        assistantSurface: theme.appSurface,
        userSurface: theme.appAccent.opacity(theme.isDark ? 0.22 : 0.14)
      )
    case .task(let task):
      BrainTaskCard(task: task, surfaceColor: theme.appSurface) {
        if let sessionID = task.sessionID {
          openSession(sessionID, task.agent, "pty")
        }
      }
    case .toolResult(let result):
      let cardKey = String(result.id.split(separator: "..", maxSplits: 1).first ?? Substring(result.id))
      BrainToolResultCard(
        result: result,
        surfaceColor: theme.appSurface,
        isExpanded: expandedToolCards.contains(cardKey),
        toggleExpand: {
          if expandedToolCards.contains(cardKey) {
            expandedToolCards.remove(cardKey)
          } else {
            expandedToolCards.insert(cardKey)
          }
        },
        openItem: { row in
          if let sessionID = row.sessionID {
            openSession(sessionID, row.title, row.source ?? "herdr")
          }
        }
      )
    case .deliverable(let deliverable):
      BrainDeliverableCard(deliverable: deliverable, surfaceColor: theme.appSurface) {
        if let path = deliverable.path, let target = ArtifactTarget.parse(path) {
          previewRequest = ArtifactPreviewRequest(
            sessionID: deliverable.sessionID ?? SessionFileChunk.globalSessionID,
            target: target
          )
        }
      }
    case .execution(let trace):
      let isExpanded = trace.isActive || expandedExecutions.contains(trace.forkID)
      ExecutionForkCard(
        trace: trace,
        surfaceColor: theme.appSurface,
        isExpanded: isExpanded,
        toggleExpand: {
          if expandedExecutions.contains(trace.forkID) {
            expandedExecutions.remove(trace.forkID)
          } else {
            expandedExecutions.insert(trace.forkID)
          }
        }
      )
    }
  }

  private var activeCallBar: some View {
    HStack(spacing: 10) {
      Button {
        showCallSheet = true
      } label: {
        HStack(spacing: 8) {
          VoiceAuraOrbView(
            mode: model.call.auraMode,
            levelProvider: { model.call.liveAuraEnergy() },
            compact: true
          )
          .frame(width: 24, height: 24)
          Text(model.call.status)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Button {
        model.call.toggleMute()
      } label: {
        Image(systemName: model.call.muted ? "mic.slash.fill" : "mic.fill")
          .font(.caption.weight(.semibold))
          .foregroundStyle(model.call.muted ? Color.red : Color.primary)
          .frame(width: 30, height: 28)
      }
      .buttonStyle(.bordered)

      Button(role: .destructive) {
        model.call.stop()
      } label: {
        Image(systemName: "phone.down.fill")
          .font(.caption.weight(.semibold))
          .frame(width: 30, height: 28)
      }
      .buttonStyle(.borderedProminent)
      .tint(.red)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(theme.appAccent.opacity(theme.isDark ? 0.14 : 0.09))
  }

  private var connectionBar: some View {
    HStack(spacing: 8) {
      Circle()
        .fill(model.isConnected ? theme.appAccent : Color.secondary)
        .frame(width: 7, height: 7)
      Text(model.connectionLabel)
        .font(.caption.weight(.medium))
        .lineLimit(1)
      Spacer()
      if model.isLoading || model.isPreparingAttachments {
        ProgressView().controlSize(.small)
      }
    }
    .foregroundStyle(.secondary)
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
    .background(theme.appChrome)
    .overlay(alignment: .bottom) {
      Rectangle().fill(theme.appDivider).frame(height: 0.5)
    }
  }

  @ViewBuilder
  private var attachmentStrip: some View {
    if !model.sharedLinks.isEmpty || !model.pendingImages.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 10) {
          ForEach(model.sharedLinks) { card in
            SharedLinkCardChip(card: card, style: .adaptive) {
              model.removeSharedLink(card.id)
            }
          }
          ForEach(model.pendingImages) { item in
            ZStack(alignment: .topTrailing) {
              ZStack {
                if let uiImage = item.thumbnail {
                  Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                  RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.tertiarySystemGroupedBackground))
                    .frame(width: 58, height: 58)
                    .overlay(
                      Image(systemName: item.isVideo ? "video" : "photo")
                        .foregroundStyle(.secondary)
                    )
                }
                if item.isVideo {
                  Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(Color.black.opacity(0.55), in: Circle())
                  if let seconds = item.durationSeconds {
                    VStack {
                      Spacer()
                      HStack {
                        Spacer()
                        Text(AttachmentPreparation.formatDuration(seconds))
                          .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                          .foregroundStyle(.white)
                          .padding(.horizontal, 4)
                          .padding(.vertical, 1)
                          .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 4))
                      }
                    }
                    .padding(3)
                    .frame(width: 58, height: 58)
                  }
                }
              }
              Button {
                model.removePendingImage(item.id)
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 18))
                  .symbolRenderingMode(.palette)
                  .foregroundStyle(.white, .black.opacity(0.7))
              }
              .offset(x: 5, y: -5)
              .accessibilityLabel("移除 \(item.name)")
            }
            .padding(.top, 6)
          }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
      }
      .background(theme.appChrome)
    }
  }

  private var composer: some View {
    VStack(spacing: 6) {
      if let status = model.composerStatus {
        HStack {
          Spacer()
          Text(status).font(.caption2).foregroundStyle(.secondary)
        }
      }
      HStack(alignment: .bottom, spacing: 8) {
        Menu {
          Button("照片与视频", systemImage: "photo.on.rectangle.angled") { showPhotosPicker = true }
          Button("图片或视频文件", systemImage: "doc") { showFileImporter = true }
          Button("粘贴图片", systemImage: "doc.on.clipboard", action: model.pasteImageFromClipboard)
        } label: {
          Image(systemName: "paperclip")
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 36)
        }
        .disabled(model.pendingImages.count >= IOSSelectedAssetStore.maxItems || model.isGenerating)
        .accessibilityLabel("添加图片或视频")

        if model.supportsDictation {
          Button(action: model.toggleDictation) {
            Image(
              systemName: model.dictation.isRecording
                ? "waveform.circle.fill"
                : (model.dictation.isFinishing ? "ellipsis.circle" : "mic.fill")
            )
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(model.dictation.isRecording ? Color.red : Color.secondary)
            .frame(width: 36, height: 36)
          }
          .disabled(!model.isConnected || model.call.isActive || model.dictation.isFinishing)
          .accessibilityLabel(model.dictation.isRecording ? "结束听写" : "语音听写")
          .accessibilityIdentifier("global-dictation")
        }

        MultiLineComposerField(
          text: $model.draft,
          placeholder: model.dictation.isRecording
            ? "正在听写，说完可点击停止或说“发送”…"
            : "向 Global 提问或派发任务…"
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
          theme.composerFill,
          in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(theme.composerBorder, lineWidth: 0.5)
        )

        if model.activeCancellableRequestID != nil {
          Button {
            showCancelConfirmation = true
          } label: {
            Image(systemName: "stop.circle.fill")
              .font(.system(size: 32))
              .foregroundStyle(Color.red)
          }
          .disabled(model.isCancelling)
          .accessibilityLabel("停止生成")
          .accessibilityIdentifier("global-stop-generation")
        } else {
          Button(action: model.send) {
            Image(systemName: "arrow.up.circle.fill")
              .font(.system(size: 32))
          }
          .disabled(!model.canSend)
          .accessibilityLabel("发送")
          .accessibilityIdentifier("global-send")
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(theme.appChrome)
    .overlay(alignment: .top) {
      Rectangle().fill(theme.appDivider).frame(height: 0.5)
    }
  }
}

private struct BrainMessageBubble: View {
  let message: BrainMessageInfo
  var assistantSurface: Color = Color(.secondarySystemGroupedBackground)
  var userSurface: Color = Color.accentColor.opacity(0.18)

  private var isUser: Bool { message.role == "user" }
  private var isStreaming: Bool { message.voiceStatus == "streaming" }

  var body: some View {
    HStack {
      if isUser { Spacer(minLength: 44) }
      VStack(alignment: .leading, spacing: 6) {
        if let status = message.voiceStatus, status != "completed" {
          HStack(spacing: 6) {
            if isStreaming {
              ProgressView().controlSize(.mini)
            }
            Text(status == "interrupted" ? "已打断" : "正在输出")
              .font(.caption2.weight(.medium))
              .foregroundStyle(.secondary)
          }
        }
        if isUser {
          Text(message.text)
            .textSelection(.enabled)
        } else {
          MarkdownMessageContent(text: message.text)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
      .background(
        isUser ? userSurface : assistantSurface,
        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
      )
      if !isUser { Spacer(minLength: message.text.contains("|") ? 16 : 32) }
    }
  }
}

struct MarkdownMessageContent: View {
  let text: String

  private var blocks: [MarkdownBlock] { MarkdownBlockParser.parse(text) }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(blocks) { block in
        switch block {
        case .heading(let level, let content, _):
          inlineText(content)
            .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
            .textSelection(.enabled)
        case .codeBlock(let language, let code, _):
          MarkdownCodeBlockView(language: language, code: code)
        case .quote(let content, _):
          HStack(alignment: .top, spacing: 8) {
            Rectangle()
              .fill(Color.secondary.opacity(0.4))
              .frame(width: 2.5)
            inlineText(content)
              .font(.callout)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
        case .listItem(let marker, let content, _):
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
              .font(.callout.weight(.semibold))
              .foregroundStyle(.secondary)
            inlineText(content)
              .textSelection(.enabled)
          }
        case .table(let headers, let alignments, let rows, _):
          MarkdownTableView(headers: headers, alignments: alignments, rows: rows)
            .padding(.vertical, 2)
        case .thematicBreak:
          Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 0.75)
            .padding(.vertical, 4)
        case .paragraph(let content, _):
          inlineText(content)
            .textSelection(.enabled)
        }
      }
    }
  }

  private func inlineText(_ value: String) -> Text {
    Self.renderInlineText(value)
  }

  static func renderInlineText(_ value: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    if let attributed = try? AttributedString(markdown: value, options: options) {
      return Text(attributed)
    }
    return Text(value)
  }
}

private extension MarkdownTableAlignment {
  var textAlignment: TextAlignment {
    switch self {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
  }

  var frameAlignment: Alignment {
    switch self {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
  }
}

private struct MarkdownTableView: View {
  let headers: [String]
  let alignments: [MarkdownTableAlignment]
  let rows: [[String]]

  private let headerFontSize: CGFloat = 12.5
  private let bodyFontSize: CGFloat = 13.0
  private let cellPadH: CGFloat = 10
  private let cellPadV: CGFloat = 7

  private var columnWidths: [CGFloat] {
    let count = headers.count
    guard count > 0 else { return [] }
    let minColWidth: CGFloat = 54
    let maxColWidth: CGFloat = count <= 2 ? 240 : (count == 3 ? 235 : 195)
    return (0..<count).map { col in
      var best = estimateWidth(headers[col], fontSize: headerFontSize * 1.05) + cellPadH * 2 + 4
      for row in rows where col < row.count {
        let candidate = estimateWidth(row[col], fontSize: bodyFontSize) + cellPadH * 2 + 4
        if candidate > best { best = candidate }
      }
      return max(minColWidth, min(maxColWidth, ceil(best)))
    }
  }

  private func estimateWidth(_ raw: String, fontSize: CGFloat) -> CGFloat {
    let plain = raw
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "__", with: "")
      .replacingOccurrences(of: "`", with: "")
    var maxLineWidth: CGFloat = 0
    for segment in plain.split(separator: "\n", omittingEmptySubsequences: false) {
      var lineWidth: CGFloat = 0
      for scalar in segment.unicodeScalars {
        lineWidth += scalar.value <= 0x7E ? fontSize * 0.58 : fontSize * 1.04
      }
      if lineWidth > maxLineWidth { maxLineWidth = lineWidth }
    }
    return maxLineWidth
  }

  var body: some View {
    let widths = columnWidths
    let totalWidth = widths.reduce(0, +)

    ScrollView(.horizontal, showsIndicators: false) {
      VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .top, spacing: 0) {
          ForEach(headers.indices, id: \.self) { col in
            let align = col < alignments.count ? alignments[col] : .leading
            MarkdownMessageContent.renderInlineText(headers[col])
              .font(.system(size: headerFontSize, weight: .semibold))
              .monospacedDigit()
              .foregroundStyle(.primary)
              .multilineTextAlignment(align.textAlignment)
              .lineSpacing(2)
              .fixedSize(horizontal: false, vertical: true)
              .frame(width: max(32, widths[col] - cellPadH * 2), alignment: align.frameAlignment)
              .padding(.horizontal, cellPadH)
              .padding(.vertical, cellPadV)
          }
        }
        .frame(width: totalWidth, alignment: .leading)
        .background(Color.primary.opacity(0.06))

        Rectangle()
          .fill(Color.primary.opacity(0.14))
          .frame(width: totalWidth, height: 0.75)

        ForEach(rows.indices, id: \.self) { rowIdx in
          let row = rows[rowIdx]
          HStack(alignment: .top, spacing: 0) {
            ForEach(headers.indices, id: \.self) { col in
              let align = col < alignments.count ? alignments[col] : .leading
              let cell = col < row.count ? row[col] : ""
              MarkdownMessageContent.renderInlineText(cell)
                .font(.system(size: bodyFontSize))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .multilineTextAlignment(align.textAlignment)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: max(32, widths[col] - cellPadH * 2), alignment: align.frameAlignment)
                .padding(.horizontal, cellPadH)
                .padding(.vertical, cellPadV)
            }
          }
          .frame(width: totalWidth, alignment: .leading)
          .background(rowIdx % 2 == 1 ? Color.primary.opacity(0.028) : Color.clear)

          if rowIdx + 1 < rows.count {
            Rectangle()
              .fill(Color.primary.opacity(0.08))
              .frame(width: totalWidth, height: 0.5)
          }
        }
      }
      .frame(width: totalWidth, alignment: .leading)
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
      )
      .contextMenu {
        Button("复制表格 (Markdown)", systemImage: "doc.on.doc") {
          UIPasteboard.general.string = MarkdownBlockParser.formatTableMarkdown(
            headers: headers,
            alignments: alignments,
            rows: rows
          )
        }
      }
    }
  }
}

private struct MarkdownCodeBlockView: View {
  let language: String?
  let code: String
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(language?.isEmpty == false ? language! : "code")
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          UIPasteboard.general.string = code
          copied = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
          Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      }
      ScrollView(.horizontal, showsIndicators: false) {
        Text(code)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(10)
    .background(
      Color.primary.opacity(0.055),
      in: RoundedRectangle(cornerRadius: 10, style: .continuous)
    )
  }
}

private struct TappableCardButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(configuration.isPressed ? 0.72 : 1.0)
      .scaleEffect(configuration.isPressed ? 0.99 : 1.0)
      .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
  }
}

private struct BrainToolResultCard: View {
  let result: BrainToolResultInfo
  var surfaceColor: Color = Color(.secondarySystemGroupedBackground)
  let isExpanded: Bool
  let toggleExpand: () -> Void
  let openItem: (VoiceToolViewItemInfo) -> Void

  var body: some View {
    let display = BrainTimelineState.visibleToolRows(for: result.view, expanded: isExpanded)
    let isExpandable = result.view.items.count > BrainTimelineState.maxCollapsedToolRows
    let singleOpenableRow: VoiceToolViewItemInfo? =
      (!isExpandable && display.rows.count == 1 && display.rows[0].isOpenable)
      ? display.rows[0] : nil

    if let row = singleOpenableRow {
      Button { openItem(row) } label: {
        VStack(alignment: .leading, spacing: 8) {
          headerRow(isExpandable: false)
          toolRowContent(row, openable: true)
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
          surfaceColor,
          in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      }
      .buttonStyle(TappableCardButtonStyle())
    } else {
      VStack(alignment: .leading, spacing: 8) {
        if isExpandable {
          Button(action: toggleExpand) {
            headerRow(isExpandable: true)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        } else {
          headerRow(isExpandable: false)
        }

        if !display.rows.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(display.rows) { row in
              if row.isOpenable {
                Button { openItem(row) } label: {
                  toolRowContent(row, openable: true)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TappableCardButtonStyle())
              } else {
                toolRowContent(row, openable: false)
                  .padding(.vertical, 2)
              }
            }
          }
        }

        if display.hiddenCount > 0 {
          Button(action: toggleExpand) {
            Text("展开其余 \(display.hiddenCount) 项")
              .font(.caption2.weight(.medium))
              .foregroundStyle(Color.accentColor)
              .padding(.vertical, 4)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(12)
      .background(
        surfaceColor,
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
    }
  }

  private func headerRow(isExpandable: Bool) -> some View {
    HStack(spacing: 8) {
      Image(systemName: iconName)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      Text(result.view.title)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)
      Spacer(minLength: 4)
      if isExpandable {
        Text("\(result.view.items.count)")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
  }

  private func toolRowContent(_ row: VoiceToolViewItemInfo, openable: Bool) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(row.title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          if let status = row.status, !status.isEmpty {
            Text(status)
              .font(.system(size: 10, weight: .semibold, design: .monospaced))
              .foregroundStyle(statusColor(status))
          }
        }
        if let detail = row.detail ?? row.subtitle, !detail.isEmpty {
          Text(detail)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      Spacer(minLength: 4)
      if openable {
        Image(systemName: "chevron.right")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var iconName: String {
    switch result.view.kind {
    case "agent_list", "agent": return "terminal"
    case "completion_list": return "checkmark.circle"
    case "task_list": return "list.bullet"
    default: return "wrench.and.screwdriver"
    }
  }

  private func statusColor(_ status: String) -> Color {
    let lowered = status.lowercased()
    if ["failed", "error", "blocked", "waiting_approval", "waiting"].contains(lowered) {
      return .red
    }
    if ["working", "running", "active", "dispatched"].contains(lowered) {
      return .blue
    }
    return .secondary
  }
}

private struct ExecutionForkCard: View {
  let trace: BrainExecutionTrace
  var surfaceColor: Color = Color(.secondarySystemGroupedBackground)
  let isExpanded: Bool
  let toggleExpand: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button(action: toggleExpand) {
        HStack(spacing: 8) {
          if trace.isActive {
            ProgressView().controlSize(.mini)
          } else {
            Image(systemName: trace.isFailed ? "exclamationmark.circle.fill" : trace.isCancelled ? "stop.circle" : "checkmark.circle.fill")
              .font(.caption)
              .foregroundStyle(trace.isFailed ? Color.red : Color.secondary)
          }
          Text(headerSummary)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(trace.statusLabel)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(trace.isFailed ? Color.red : trace.isActive ? Color.blue : Color.secondary)
          if !trace.tools.isEmpty && !trace.isActive {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
              .font(.caption2)
              .foregroundStyle(.tertiary)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if isExpanded {
        if trace.tools.isEmpty {
          if trace.isActive {
            Text("正在分析上下文…")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        } else {
          VStack(alignment: .leading, spacing: 5) {
            ForEach(trace.tools) { step in
              HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(
                  systemName: step.isFailed
                    ? "exclamationmark.circle"
                    : step.isCompleted ? "checkmark.circle" : "circle.dotted"
                )
                .foregroundStyle(step.isFailed ? Color.red : step.isCompleted ? Color.secondary : Color.blue)
                Text(step.summary)
                  .lineLimit(2)
              }
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    .padding(12)
    .background(
      surfaceColor,
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
  }

  private var headerSummary: String {
    if trace.tools.isEmpty { return trace.model }
    return "\(trace.model) · \(trace.tools.count) 次工具调用"
  }
}

private struct BrainTaskCard: View {
  let task: BrainTaskInfo
  var surfaceColor: Color = Color(.secondarySystemGroupedBackground)
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 12) {
        Image(systemName: statusSymbol).foregroundStyle(statusColor)
        VStack(alignment: .leading, spacing: 3) {
          Text(task.agent)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
          Text(task.error ?? task.text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer(minLength: 4)
        Text(statusLabel)
          .font(.caption2.weight(.semibold))
          .foregroundStyle(statusColor)
        if task.sessionID != nil {
          Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
      .background(
        surfaceColor,
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(TappableCardButtonStyle())
    .disabled(task.sessionID == nil)
  }

  private var statusSymbol: String {
    switch task.status {
    case "completed": return "checkmark.circle.fill"
    case "failed", "cancelled": return "xmark.circle.fill"
    default: return "bolt.circle.fill"
    }
  }

  private var statusColor: Color {
    switch task.status {
    case "failed", "cancelled": return .red
    case "completed": return .secondary
    default: return .blue
    }
  }

  private var statusLabel: String {
    switch task.status {
    case "completed": return "已完成"
    case "failed": return "失败"
    case "cancelled": return "已取消"
    case "dispatched": return "执行中"
    case "queued": return "排队中"
    default: return task.status
    }
  }
}

private struct BrainDeliverableCard: View {
  let deliverable: BrainDeliverableInfo
  var surfaceColor: Color = Color(.secondarySystemGroupedBackground)
  let openPath: () -> Void

  var body: some View {
    Group {
      if let url = deliverable.url {
        Link(destination: url) { content }
      } else if deliverable.path != nil {
        Button(action: openPath) { content }
      } else {
        content
      }
    }
    .buttonStyle(.plain)
  }

  private var content: some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 3) {
        Text(deliverable.title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
        Text(deliverable.path ?? deliverable.url?.absoluteString ?? deliverable.kind)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      Spacer(minLength: 4)
      if deliverable.url != nil {
        Image(systemName: "arrow.up.right")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(
      surfaceColor,
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  private var symbol: String {
    switch deliverable.kind {
    case "preview": return "safari"
    case "report": return "doc.text"
    case "canvas": return "paintpalette"
    case "diff": return "arrow.left.arrow.right"
    case "file": return "doc"
    default: return "link"
    }
  }
}
