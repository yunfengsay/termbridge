import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct TerminalScreen: View {
  @ObservedObject var model: TerminalViewModel
  var switchToChat: (() -> Void)? = nil
  @State private var focusTrigger = 0
  @State private var dismissTrigger = 0
  @State private var isComposerFocused = false
  @State private var showReview = false
  @State private var showsFiles = false
  @State private var showsPhotos = false
  @State private var photos: [PhotosPickerItem] = []

  private static let terminalColor = Color(red: 0.051, green: 0.063, blue: 0.055)
  private static let chromeColor = Color(red: 0.075, green: 0.091, blue: 0.080)

  var body: some View {
    ZStack {
      Self.chromeColor
        .ignoresSafeArea(.all, edges: .all)

      VStack(spacing: 0) {
        ZStack(alignment: .top) {
          TerminalWebView(controller: model.terminal)

          // Soft top & bottom edge fades so scrolled terminal lines dissolve cleanly
          // instead of hard-slicing glyphs mid-character.
          VStack(spacing: 0) {
            LinearGradient(
              colors: [Self.terminalColor.opacity(0.92), Self.terminalColor.opacity(0)],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: 12)
            Spacer(minLength: 0)
            LinearGradient(
              colors: [Self.terminalColor.opacity(0), Self.terminalColor.opacity(0.92)],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: 12)
          }
          .allowsHitTesting(false)

          if model.showsStatus {
            Text(model.status)
              .font(.caption.weight(.medium))
              .foregroundStyle(Color.white.opacity(0.84))
              .padding(.horizontal, 12)
              .padding(.vertical, 6)
              .background(.ultraThinMaterial, in: Capsule())
              .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
              .padding(.top, 10)
              .transition(.opacity)
          } else if model.isAttached && !model.hasReceivedOutput {
            HStack(spacing: 8) {
              ProgressView()
                .controlSize(.mini)
                .tint(Color.white.opacity(0.82))
              Text("正在等待终端输出…")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.white.opacity(0.82))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
            .padding(.top, 10)
            .transition(.opacity)
          }
        }
        .background(Self.terminalColor)

        attachmentStrip
        composer

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            key("ESC", width: 46, action: model.sendEscape)
            key("ENTER", width: 58, highlighted: true, action: model.sendEnter)
            toggleKey("CTRL", width: 50, isOn: model.controlLatched, action: model.toggleControl)
            toggleKey("SHIFT", width: 54, isOn: model.shiftLatched, action: model.toggleShift)
            toggleKey("ALT", width: 44, isOn: model.altLatched, action: model.toggleAlt)
            key("TAB", width: 46, action: model.sendTab)
            key("↑", width: 36, isSymbol: true, action: model.sendUp)
            key("↓", width: 36, isSymbol: true, action: model.sendDown)
            key("←", width: 36, isSymbol: true, action: model.sendLeft)
            key("→", width: 36, isSymbol: true, action: model.sendRight)
            key("HOME", width: 52, action: model.sendHome)
            key("END", width: 46, action: model.sendEnd)
            key("COPY", width: 52, action: model.copySelection)
            key("PASTE", width: 56, action: model.pasteClipboard)
          }
          .padding(.leading, 8)
          .padding(.trailing, 20)
          .padding(.top, 6)
          .padding(.bottom, 8)
        }
        .mask(
          HStack(spacing: 0) {
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: 18)
          }
        )
        .background(Self.chromeColor)
      }
      .background(Self.chromeColor.ignoresSafeArea(.all, edges: .all))
    }
    .navigationTitle(model.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .toolbarColorScheme(.dark, for: .navigationBar)
    .toolbarBackground(Self.chromeColor, for: .navigationBar)
    .toolbarBackground(.visible, for: .navigationBar)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button {
          if isComposerFocused {
            dismissTrigger += 1
          } else {
            focusTrigger += 1
          }
        } label: {
          Image(systemName: isComposerFocused ? "keyboard.chevron.compact.down" : "keyboard")
        }
        .accessibilityLabel(isComposerFocused ? "收起键盘" : "显示键盘")

        Button {
          if model.reviewRoute != nil { showReview = true }
        } label: {
          Image(systemName: "arrow.triangle.branch")
        }
        .disabled(model.reviewRoute == nil)
        .accessibilityLabel("查看改动")

        Menu {
          if let switchToChat {
            Button("切换至对话视图", systemImage: "bubble.left.and.bubble.right", action: switchToChat)
            Divider()
          }
          Button("复制选中", systemImage: "doc.on.doc", action: model.copySelection)
          Button("粘贴", systemImage: "doc.on.clipboard", action: model.pasteClipboard)
          Divider()
          Button("重新连接", systemImage: "arrow.clockwise", action: model.reconnect)
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("session-more-menu")
      }
    }
    .navigationDestination(isPresented: $showReview) {
      if let route = model.reviewRoute {
        ReviewScreen(route: route).id(route.id)
      }
    }
    .environment(\.colorScheme, .dark)
    .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
      switch result {
      case .success(let urls): model.addFiles(urls)
      case .failure(let error): model.attachmentError = error.localizedDescription
      }
    }
    .photosPicker(isPresented: $showsPhotos, selection: $photos,
      maxSelectionCount: max(1, ComposerAttachmentQueue.limit - model.attachmentQueue.items.count),
      matching: .any(of: [.images, .videos]))
    .onChange(of: photos) { _, selected in
      guard !selected.isEmpty else { return }
      model.addPhotos(selected)
      photos = []
    }
    .alert("附件", isPresented: Binding(get: { model.attachmentError != nil }, set: { if !$0 { model.attachmentError = nil } })) {
      Button("好", role: .cancel) { model.attachmentError = nil }
    } message: { Text(model.attachmentError ?? "") }
    .sheet(item: $model.previewRequest) { request in
      ArtifactPreviewView(
        settings: model.settings,
        sessionID: request.sessionID,
        target: request.target
      )
    }
    .fullScreenCover(
      isPresented: Binding(
        get: { model.remoteBrowserURL != nil },
        set: { if !$0 { model.remoteBrowserURL = nil } }
      )
    ) {
      if let url = model.remoteBrowserURL {
        RemoteBrowserScreen(settings: model.settings, initialURL: url)
      }
    }
    .onAppear {
      model.start()
      model.consumeStagedShares()
    }
    .onReceive(ShareHandoffStore.shared.$revision) { _ in
      model.consumeStagedShares()
    }
    .onDisappear { model.stop() }
  }

  /// In mobile presentation the xterm surface is hidden, so it can never take the
  /// keyboard. Typing lives in this native composer on both presentations, the
  /// same split the Android terminal uses.
  private var composer: some View {
    HStack(spacing: 6) {
      Menu {
        Button("照片与视频", systemImage: "photo.on.rectangle.angled") { showsPhotos = true }
        Button("文件", systemImage: "doc") { showsFiles = true }
        Button("粘贴", systemImage: "doc.on.clipboard", action: model.pasteClipboard)
      } label: {
        Image(systemName: "paperclip")
          .font(.system(size: 16, weight: .medium))
          .foregroundStyle(Color.white.opacity(0.72))
          .frame(width: 34, height: 34)
      }
      .accessibilityLabel("添加附件")
      .accessibilityIdentifier("terminal-add-attachment")
      .disabled(model.attachmentQueue.items.count >= ComposerAttachmentQueue.limit)

      SingleLineComposerField(
        text: $model.draft,
        placeholder: "给这个 Agent 发消息",
        focusTrigger: focusTrigger,
        dismissTrigger: dismissTrigger,
        onFocusChange: { focused in
          isComposerFocused = focused
        },
        onSubmit: {
          model.submitComposer()
        },
        onTextChange: { oldValue, newValue in
          model.consumeModifierKeystrokeIfNeeded(oldDraft: oldValue, newDraft: newValue)
        }
      )
      .frame(minHeight: 22)
      .padding(.vertical, 8)
      .padding(.horizontal, 4)

      Button {
        model.submitComposer()
      } label: {
        Image(systemName: "arrow.up")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(model.canSubmitComposer ? Color.white : Color.white.opacity(0.38))
          .frame(width: 30, height: 30)
          .background(
            Circle().fill(
              model.canSubmitComposer ? Color.accentColor : Color.white.opacity(0.11)
            )
          )
      }
      .accessibilityLabel("发送")
      .accessibilityIdentifier("terminal-send")
      .disabled(!model.canSubmitComposer)
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 3)
    .background(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .fill(Color.white.opacity(0.085))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(Color.white.opacity(0.13), lineWidth: 0.5)
    )
    .padding(.horizontal, 10)
    .padding(.top, 8)
    .padding(.bottom, 2)
    .background(Self.chromeColor)
  }

  @ViewBuilder
  private var attachmentStrip: some View {
    if !model.sharedLinks.isEmpty || !model.attachmentQueue.items.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(model.sharedLinks) { card in
            SharedLinkCardChip(card: card, style: .darkTerminal) {
              model.removeSharedLink(card.id)
            }
          }
          ForEach(model.attachmentQueue.items) { item in
            HStack(spacing: 8) {
              attachmentThumbnail(for: item)
              VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.caption.weight(.medium)).lineLimit(1)
                Text(item.statusLabel).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
              }
              .frame(maxWidth: 200, alignment: .leading)
              if item.canRetry {
                Button { model.retryAttachment(item.id) } label: {
                  Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("重新上传 \(item.name)")
              }
              Button { model.removeAttachment(item.id) } label: {
                Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
              }.accessibilityLabel("移除 \(item.name)")
            }
            .padding(.leading, 8)
            .padding(.trailing, 2)
            .padding(.vertical, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
          }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
      }
      .accessibilityIdentifier("terminal-attachments")
      .background(Color(red: 0.075, green: 0.091, blue: 0.080))
    }
  }

  @ViewBuilder
  private func attachmentThumbnail(for item: ComposerAttachmentQueue.Item) -> some View {
    if let data = item.thumbnailData ?? (item.isImage ? item.prepared?.data : nil),
      let uiImage = UIImage(data: data)
    {
      ZStack {
        Image(uiImage: uiImage)
          .resizable()
          .scaledToFill()
          .frame(width: 38, height: 38)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        if item.state.busy {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.black.opacity(0.45))
            .frame(width: 38, height: 38)
          ProgressView().controlSize(.mini).tint(.white)
        } else if item.isVideo {
          Image(systemName: "play.fill")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .padding(5)
            .background(Color.black.opacity(0.55), in: Circle())
        }
        if item.isVideo, let seconds = item.durationSeconds, !item.state.busy {
          VStack {
            Spacer()
            Text(AttachmentPreparation.formatDuration(seconds))
              .font(.system(size: 8.5, weight: .semibold, design: .rounded).monospacedDigit())
              .foregroundStyle(.white)
              .padding(.horizontal, 3)
              .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
          }
          .frame(width: 38, height: 36)
        }
      }
    } else if item.state.busy {
      ProgressView().controlSize(.small).frame(width: 28, height: 28)
    } else {
      Image(systemName: item.isVideo ? "video" : (item.isImage ? "photo" : "doc"))
        .frame(width: 28, height: 28)
    }
  }

  private func key(
    _ title: String,
    width: CGFloat,
    isSymbol: Bool = false,
    highlighted: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
    return Button(title, action: action)
      .font(.system(size: isSymbol ? 14 : 11.5, weight: .semibold))
      .foregroundStyle(highlighted ? Color.white.opacity(0.95) : Color.white.opacity(0.86))
      .frame(width: width, height: 34)
      .background(
        highlighted ? Color.white.opacity(0.145) : Color.white.opacity(0.085),
        in: shape
      )
      .overlay(
        shape.stroke(
          highlighted ? Color.white.opacity(0.22) : Color.white.opacity(0.09),
          lineWidth: 0.5
        )
      )
  }

  private func toggleKey(
    _ title: String,
    width: CGFloat,
    isOn: Bool,
    action: @escaping () -> Void
  ) -> some View {
    let shape = RoundedRectangle(cornerRadius: 8.5, style: .continuous)
    let foreground: Color = isOn
      ? Color(red: 0.72, green: 0.90, blue: 1.0)
      : Color.white.opacity(0.78)
    let background: Color = isOn ? Color.blue.opacity(0.32) : Color.white.opacity(0.085)
    let border: Color = isOn ? Color.blue.opacity(0.72) : Color.white.opacity(0.08)
    let lineWidth: CGFloat = isOn ? 1 : 0.5
    let traits: AccessibilityTraits = isOn ? .isSelected : []

    return Button(title, action: action)
      .font(.system(size: 12, weight: .semibold))
      .foregroundStyle(foreground)
      .frame(width: width, height: 34)
      .background(background, in: shape)
      .overlay(shape.stroke(border, lineWidth: lineWidth))
      .accessibilityAddTraits(traits)
      .accessibilityValue(isOn ? "已按下" : "未按下")
  }
}
