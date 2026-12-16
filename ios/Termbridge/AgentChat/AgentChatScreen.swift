import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The picker changes this device's view only; neither path starts a second Agent.
struct SessionScreen: View {
  let route: TerminalRoute
  let onOpenReview: ((ReviewRoute) -> Void)?
  @State private var chatMode: Bool
  @State private var autoFallback: Bool
  @StateObject private var chat: AgentChatViewModel
  @StateObject private var terminal: TerminalViewModel

  init(route: TerminalRoute, onOpenReview: ((ReviewRoute) -> Void)? = nil) {
    self.route = route
    self.onOpenReview = onOpenReview
    let preference = SessionUIPreference.load()
    let pendingHasFiles = route.sessionID.map {
      ShareHandoffStore.shared.peekForSession($0).contains(where: { !$0.files.isEmpty })
    } ?? false
    let initialChat = !pendingHasFiles
      && preference.startsInChat(sessionID: route.sessionID, source: route.source)
    _chatMode = State(initialValue: initialChat)
    _autoFallback = State(initialValue: !pendingHasFiles && preference == .auto)
    let settings = SettingsStore.profile(id: route.profileID)
    _chat = StateObject(wrappedValue: AgentChatViewModel(sessionID: route.sessionID ?? "", settings: settings))
    _terminal = StateObject(wrappedValue: TerminalViewModel(route: route, settings: settings))
  }

  var body: some View {
    Group {
      if chatMode {
        AgentChatScreen(model: chat, title: route.displayName) {
          chatMode = false
          autoFallback = false
        }
      } else {
        TerminalScreen(
          model: terminal,
          switchToChat: route.sessionID != nil ? {
            chatMode = true
            autoFallback = false
          } : nil,
          onOpenReview: onOpenReview
        )
      }
    }
    .onAppear {
      if let id = route.sessionID {
        ShareHandoffStore.shared.activeSessionID = id
        switchToTerminalIfShareHasFiles(sessionID: id)
      }
      chat.onUnavailable = { _ in
        guard autoFallback, chatMode else { return }
        autoFallback = false
        chatMode = false
      }
    }
    .onReceive(ShareHandoffStore.shared.$revision) { _ in
      if let id = route.sessionID {
        switchToTerminalIfShareHasFiles(sessionID: id)
      }
    }
    .onChange(of: chatMode) { _, active in
      if !active { chat.stop() }
      else { autoFallback = false }
    }
    .onDisappear {
      if let id = route.sessionID, ShareHandoffStore.shared.activeSessionID == id {
        ShareHandoffStore.shared.activeSessionID = nil
      }
      chat.stop()
    }
  }

  private func switchToTerminalIfShareHasFiles(sessionID: String) {
    guard chatMode else { return }
    let pending = ShareHandoffStore.shared.peekForSession(sessionID)
    if pending.contains(where: { !$0.files.isEmpty }) {
      chatMode = false
      autoFallback = false
    }
  }
}

struct AgentChatScreen: View {
  @ObservedObject var model: AgentChatViewModel
  let title: String
  let openTerminal: () -> Void
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  @AppStorage(ThemePreference.defaultsKey) private var themePreferenceRaw = ThemePreference.system.rawValue
  @State private var focusTrigger = 0
  @State private var showsPhotos = false
  @State private var showsFiles = false
  @State private var photos: [PhotosPickerItem] = []

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  private var isDark: Bool { theme.isDark }

  private var surfaceColor: Color { theme.appBackground }

  private var statusPillText: String? {
    if let label = model.receiptLabel { return label }
    if model.outgoingText.utf16.count > 16_000 { return "消息不能超过 16,000 个字符" }
    if let degraded = model.capabilities.degraded, !degraded.isEmpty { return degraded }
    return model.liveBannerStatus
  }

  private var statusPillIsWarning: Bool {
    model.composer.state == .uncertain
      || model.composer.state == .failed
      || model.outgoingText.utf16.count > 16_000
  }

  var body: some View {
    GeometryReader { rootProxy in
      ZStack(alignment: .bottom) {
        surfaceColor.ignoresSafeArea()

        if let reason = model.unavailable {
          ContentUnavailableView {
            Label("暂时无法使用对话视图", systemImage: "bubble.left.and.exclamationmark.bubble.right")
          } description: { Text(reason) } actions: {
            Button("打开终端", action: openTerminal).buttonStyle(.borderedProminent)
            Button("重新连接", action: model.reconnect)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          AgentChatWebView(controller: model.web, theme: theme)
            .ignoresSafeArea(.container, edges: .bottom)
        }

        // Soft bottom edge scrim so scrolled transcript lines fade cleanly beneath the floating glass capsule.
        LinearGradient(
          colors: [surfaceColor.opacity(0), surfaceColor.opacity(isDark ? 0.68 : 0.72), surfaceColor.opacity(isDark ? 0.92 : 0.94)],
          startPoint: .top,
          endPoint: .bottom
        )
        .frame(height: 92)
        .allowsHitTesting(false)
        .ignoresSafeArea(.container, edges: .bottom)

        floatingComposer
          .background(
            GeometryReader { proxy in
              Color.clear.preference(
                key: AgentChatComposerHeightKey.self,
                value: proxy.size.height + rootProxy.safeAreaInsets.bottom
              )
            }
          )
      }
    }
    .onPreferenceChange(AgentChatComposerHeightKey.self) { occupiedBottom in
      model.updateBottomInset(Double(occupiedBottom + 8))
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(theme.appChrome, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("切换至终端视图", systemImage: "terminal", action: openTerminal)
          Divider()
          Menu("主题（\(TerminalThemePreset.from(rawValue: terminalThemeRaw).title)）", systemImage: "paintpalette") {
            ForEach(TerminalThemePreset.allCases) { preset in
              Button {
                terminalThemeRaw = preset.rawValue
                themePreferenceRaw = ThemePreference.system.rawValue
              } label: {
                if TerminalThemePreset.from(rawValue: terminalThemeRaw) == preset {
                  Label(preset.title, systemImage: "checkmark")
                } else {
                  Text(preset.title)
                }
              }
            }
          }
          Divider()
          Button("显示键盘", systemImage: "keyboard") { focusTrigger += 1 }
          Button("重新连接", systemImage: "arrow.clockwise", action: model.reconnect)
          Divider()
          Label(
            model.capabilities.attachments ? "停止与审批请在终端操作" : "附件、停止与审批请在终端操作",
            systemImage: "info.circle"
          )
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("session-more-menu")
      }
    }
    .fileImporter(
      isPresented: $showsFiles,
      allowedContentTypes: model.capabilities.fileAttachments ? [.item] : [.image],
      allowsMultipleSelection: true
    ) { result in
      switch result {
      case .success(let urls): model.addFiles(urls)
      case .failure(let error): model.attachmentError = error.localizedDescription
      }
    }
    .photosPicker(
      isPresented: $showsPhotos,
      selection: $photos,
      maxSelectionCount: max(1, ComposerAttachmentQueue.limit - model.attachmentQueue.items.count),
      matching: model.capabilities.fileAttachments ? .any(of: [.images, .videos]) : .images
    )
    .onChange(of: photos) { _, selected in
      guard !selected.isEmpty else { return }
      model.addPhotos(selected)
      photos = []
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
    .onAppear {
      model.setTheme(isDark: theme.isDark)
      model.web.applyTheme(theme)
      model.start()
      model.consumeStagedShares()
    }
    .onChange(of: theme) { _, next in
      model.setTheme(isDark: next.isDark)
      model.web.applyTheme(next)
    }
    .onReceive(ShareHandoffStore.shared.$revision) { _ in
      model.consumeStagedShares()
    }
    .onDisappear { model.stop() }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { model.handleForegroundReturn() }
      else if phase == .background { model.stop() }
    }
  }

  private var floatingComposer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let pill = statusPillText {
        HStack(spacing: 6) {
          if model.isWorking && model.receiptLabel == nil {
            ProgressView()
              .controlSize(.mini)
              .tint(Color.accentColor)
          }
          Text(pill)
            .font(.caption.weight(.medium))
            .foregroundStyle(statusPillIsWarning ? Color.orange : Color.secondary)
            .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .modifier(AgentChatGlassSurfaceModifier(cornerRadius: 14, isDark: isDark))
        .accessibilityIdentifier("agent-chat-receipt")
        .transition(.opacity.combined(with: .move(edge: .bottom)))
      }

      if let detail = model.composer.detail, model.composer.state == .failed || model.composer.state == .uncertain {
        Text(detail)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .padding(.horizontal, 12)
          .padding(.vertical, 5)
          .modifier(AgentChatGlassSurfaceModifier(cornerRadius: 12, isDark: isDark))
      }

      if !model.sharedLinks.isEmpty || !model.attachmentQueue.items.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(model.sharedLinks) { card in
              SharedLinkCardChip(card: card, style: .adaptive) {
                model.removeSharedLink(card.id)
              }
            }
            ForEach(model.attachmentQueue.items) { item in
              chatAttachmentChip(item)
            }
          }
          .padding(.horizontal, 2)
        }
      }

      HStack(alignment: .bottom, spacing: 6) {
        if model.capabilities.attachments {
          Menu {
            Button(
              model.capabilities.fileAttachments ? "照片与视频" : "照片",
              systemImage: model.capabilities.fileAttachments ? "photo.on.rectangle.angled" : "photo"
            ) {
              showsPhotos = true
            }
            if model.capabilities.fileAttachments {
              Button("文件", systemImage: "doc") { showsFiles = true }
            }
            Button("粘贴", systemImage: "doc.on.clipboard", action: model.pasteClipboard)
          } label: {
            Image(systemName: "paperclip")
              .font(.system(size: 16, weight: .medium))
              .foregroundStyle(Color.secondary)
              .frame(width: 34, height: 34)
          }
          .padding(.leading, 6)
          .padding(.bottom, 5)
          .accessibilityLabel("添加附件")
          .accessibilityIdentifier("agent-chat-add-attachment")
          .disabled(model.attachmentQueue.items.count >= ComposerAttachmentQueue.limit)
        }

        MultiLineComposerField(
          text: $model.composer.draft,
          placeholder: "给这个 Agent 发消息",
          focusTrigger: focusTrigger,
          autocapitalization: .none,
          autocorrection: .no
        )
        .padding(.leading, model.capabilities.attachments ? 4 : 14)
        .padding(.trailing, 4)
        .padding(.vertical, 10)
        .accessibilityIdentifier("agent-chat-composer")

        Button {
          model.send()
        } label: {
          Image(systemName: "arrow.up")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(model.canSend ? Color.white : Color.secondary.opacity(0.65))
            .frame(width: 34, height: 34)
            .background(
              Circle().fill(
                model.canSend
                  ? Color.accentColor
                  : Color.primary.opacity(isDark ? 0.12 : 0.08)
              )
            )
            .scaleEffect(model.canSend ? 1.0 : 0.94)
            .animation(.easeOut(duration: 0.16), value: model.canSend)
        }
        .padding(.trailing, 6)
        .padding(.bottom, 5)
        .accessibilityLabel(model.composer.canRetry ? "重试发送" : "发送")
        .accessibilityIdentifier("agent-chat-send")
        .disabled(!model.canSend)
      }
      .modifier(AgentChatGlassSurfaceModifier(cornerRadius: 24, isDark: isDark))
    }
    .padding(.horizontal, 12)
    .padding(.top, 4)
    .padding(.bottom, 8)
    .animation(.easeOut(duration: 0.18), value: statusPillText != nil)
  }

  private func chatAttachmentChip(_ item: ComposerAttachmentQueue.Item) -> some View {
    HStack(spacing: 8) {
      if let data = item.thumbnailData ?? (item.isImage ? item.prepared?.data : nil),
        let uiImage = UIImage(data: data)
      {
        ZStack {
          Image(uiImage: uiImage)
            .resizable()
            .scaledToFill()
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
          if item.state.busy {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.black.opacity(0.45))
              .frame(width: 34, height: 34)
            ProgressView().controlSize(.mini).tint(.white)
          } else if item.isVideo {
            Image(systemName: "play.fill")
              .font(.system(size: 10, weight: .bold))
              .foregroundStyle(.white)
              .padding(4)
              .background(Color.black.opacity(0.58), in: Circle())
          }
        }
      } else if item.state.busy {
        ProgressView().controlSize(.mini).frame(width: 24, height: 24)
      } else {
        Image(systemName: item.isVideo ? "video" : (item.isImage ? "photo" : "doc"))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .frame(width: 24, height: 24)
      }

      VStack(alignment: .leading, spacing: 2) {
        Text(item.name)
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        HStack(spacing: 4) {
          if item.isVideo, let seconds = item.durationSeconds {
            Text(AttachmentPreparation.formatDuration(seconds))
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }
          Text(item.statusLabel)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      .frame(maxWidth: 168, alignment: .leading)

      if item.canRetry {
        Button {
          model.retryAttachment(item.id)
        } label: {
          Image(systemName: "arrow.clockwise")
            .font(.caption.weight(.semibold))
            .frame(width: 28, height: 28)
        }
        .accessibilityLabel("重新上传 \(item.name)")
      }

      Button {
        model.removeAttachment(item.id)
      } label: {
        Image(systemName: "xmark.circle.fill")
          .font(.system(size: 16))
          .foregroundStyle(.secondary)
          .frame(width: 28, height: 28)
      }
      .accessibilityLabel("移除 \(item.name)")
    }
    .padding(.leading, 8)
    .padding(.trailing, 4)
    .padding(.vertical, 6)
    .modifier(AgentChatGlassSurfaceModifier(cornerRadius: 14, isDark: isDark))
  }
}

private struct AgentChatComposerHeightKey: PreferenceKey {
  static var defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

/// Native iOS 26+ Liquid Glass surface with restrained specular rim and layered depth,
/// falling back cleanly to `.ultraThinMaterial` on iOS 17–25.
private struct AgentChatGlassSurfaceModifier: ViewModifier {
  let cornerRadius: CGFloat
  let isDark: Bool

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let rim = LinearGradient(
      colors: isDark
        ? [Color.white.opacity(0.22), Color.white.opacity(0.06)]
        : [Color.white.opacity(0.92), Color.black.opacity(0.08)],
      startPoint: .top,
      endPoint: .bottom
    )
    if #available(iOS 26.0, *) {
      content
        .glassEffect(.regular, in: shape)
        .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.06), radius: 3, x: 0, y: 1.5)
        .shadow(color: Color.black.opacity(isDark ? 0.30 : 0.08), radius: 14, x: 0, y: 6)
    } else {
      content
        .background(.ultraThinMaterial, in: shape)
        .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.06), radius: 3, x: 0, y: 1.5)
        .shadow(color: Color.black.opacity(isDark ? 0.30 : 0.08), radius: 14, x: 0, y: 6)
    }
  }
}
