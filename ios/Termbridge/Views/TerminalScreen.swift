import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct TerminalScreen: View {
  @ObservedObject var model: TerminalViewModel
  var switchToChat: (() -> Void)? = nil
  var onOpenReview: ((ReviewRoute) -> Void)? = nil
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  @AppStorage(ThemePreference.defaultsKey) private var themePreferenceRaw = ThemePreference.system.rawValue
  @State private var focusTrigger = 0
  @State private var dismissTrigger = 0
  @State private var isComposerFocused = false
  @State private var showReview = false
  @State private var showsFiles = false
  @State private var showsPhotos = false
  @State private var photos: [PhotosPickerItem] = []

  private var theme: ResolvedTerminalTheme {
    TerminalThemePreset.from(rawValue: terminalThemeRaw).resolve(for: colorScheme)
  }

  var body: some View {
    ZStack {
      theme.chromeColor
        .ignoresSafeArea(.all, edges: .all)

      VStack(spacing: 0) {
        ZStack(alignment: .top) {
          TerminalWebView(controller: model.terminal, theme: theme)

          // Soft top & bottom edge fades so scrolled terminal lines dissolve cleanly
          // instead of hard-slicing glyphs mid-character.
          VStack(spacing: 0) {
            LinearGradient(
              colors: [theme.terminalColor.opacity(0.92), theme.terminalColor.opacity(0)],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: 12)
            Spacer(minLength: 0)
            LinearGradient(
              colors: [theme.terminalColor.opacity(0), theme.terminalColor.opacity(0.92)],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: 12)
          }
          .allowsHitTesting(false)

          if model.showsStatus {
            Text(model.status)
              .font(.caption.weight(.medium))
              .foregroundStyle(theme.statusPillForeground)
              .padding(.horizontal, 12)
              .padding(.vertical, 6)
              .background(.ultraThinMaterial, in: Capsule())
              .overlay(Capsule().stroke(theme.statusPillBorder, lineWidth: 0.5))
              .padding(.top, 10)
              .transition(.opacity)
          } else if model.isAttached && !model.hasReceivedOutput {
            HStack(spacing: 8) {
              ProgressView()
                .controlSize(.mini)
                .tint(theme.statusPillForeground)
              Text("正在等待终端输出…")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.statusPillForeground)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(theme.statusPillBorder, lineWidth: 0.5))
            .padding(.top, 10)
            .transition(.opacity)
          }
        }
        .background(theme.terminalColor)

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
        .background(theme.chromeColor)
      }
      .background(theme.chromeColor.ignoresSafeArea(.all, edges: .all))
    }
    .environment(\.colorScheme, theme.colorScheme)
    .navigationTitle(model.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .toolbarColorScheme(theme.colorScheme, for: .navigationBar)
    .toolbarBackground(theme.chromeColor, for: .navigationBar)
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
          if let route = model.reviewRoute {
            if let onOpenReview {
              onOpenReview(route)
            } else {
              showReview = true
            }
          }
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
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        model.handleForegroundReturn()
      }
    }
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
          .foregroundStyle(theme.iconInk)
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
        textColor: theme.uiTextColor,
        placeholderColor: theme.uiPlaceholderColor,
        tintColor: theme.uiTintColor,
        keyboardAppearance: theme.keyboardAppearance,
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
          .foregroundStyle(model.canSubmitComposer ? Color.white : theme.sendDisabledForeground)
          .frame(width: 30, height: 30)
          .background(
            Circle().fill(
              model.canSubmitComposer ? Color.accentColor : theme.sendDisabledFill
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
        .fill(theme.composerFill)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .stroke(theme.composerBorder, lineWidth: 0.5)
    )
    .padding(.horizontal, 10)
    .padding(.top, 8)
    .padding(.bottom, 2)
    .background(theme.chromeColor)
  }

  @ViewBuilder
  private var attachmentStrip: some View {
    if !model.sharedLinks.isEmpty || !model.attachmentQueue.items.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(model.sharedLinks) { card in
            SharedLinkCardChip(card: card, style: theme.isDark ? .darkTerminal : .adaptive) {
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
      .background(theme.chromeColor)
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
      .foregroundStyle(highlighted ? theme.keyHighlightedForeground : theme.keyForeground)
      .frame(width: width, height: 34)
      .background(
        highlighted ? theme.keyHighlightedFill : theme.keyFill,
        in: shape
      )
      .overlay(
        shape.stroke(
          highlighted ? theme.keyHighlightedBorder : theme.keyBorder,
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
    let foreground: Color = isOn ? theme.toggleActiveForeground : theme.keyForeground
    let background: Color = isOn ? theme.toggleActiveFill : theme.keyFill
    let border: Color = isOn ? theme.toggleActiveBorder : theme.keyBorder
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
