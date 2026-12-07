import SwiftUI

/// The picker changes this device's view only; neither path starts a second Agent.
struct SessionScreen: View {
  let route: TerminalRoute
  @State private var chatMode: Bool
  @State private var autoFallback: Bool
  @StateObject private var chat: AgentChatViewModel
  @StateObject private var terminal: TerminalViewModel

  init(route: TerminalRoute) {
    self.route = route
    let preference = SessionUIPreference.load()
    let pendingHasFiles = route.sessionID.map {
      ShareHandoffStore.shared.peekForSession($0).contains(where: { !$0.files.isEmpty })
    } ?? false
    let initialChat = !pendingHasFiles
      && preference.startsInChat(sessionID: route.sessionID, source: route.source)
    _chatMode = State(initialValue: initialChat)
    _autoFallback = State(initialValue: !pendingHasFiles && preference == .auto)
    let settings = SettingsStore.load()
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
          } : nil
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
  @FocusState private var composerFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      if let reason = model.unavailable {
        ContentUnavailableView {
          Label("暂时无法使用对话视图", systemImage: "bubble.left.and.exclamationmark.bubble.right")
        } description: { Text(reason) } actions: {
          Button("打开终端", action: openTerminal).buttonStyle(.borderedProminent)
          Button("重新连接", action: model.reconnect)
        }
      } else {
        AgentChatWebView(controller: model.web)
      }
      VStack(alignment: .leading, spacing: 6) {
        if let label = model.receiptLabel {
          Text(label).font(.caption).foregroundStyle(model.composer.state == .uncertain ? .orange : .secondary)
            .accessibilityIdentifier("agent-chat-receipt")
        } else {
          Text(model.capabilities.degraded ?? model.status).font(.caption).foregroundStyle(.secondary)
        }
        if let detail = model.composer.detail, model.composer.state == .failed || model.composer.state == .uncertain {
          Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
        }
        if model.outgoingText.utf16.count > 16_000 {
          Text("消息不能超过 16,000 个字符").font(.caption).foregroundStyle(.orange)
        }
        if !model.sharedLinks.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(model.sharedLinks) { card in
                SharedLinkCardChip(card: card, style: .adaptive) {
                  model.removeSharedLink(card.id)
                }
              }
            }
          }
        }
        HStack(alignment: .bottom, spacing: 8) {
          TextField("给这个 Agent 发消息", text: $model.composer.draft, axis: .vertical)
            .lineLimit(1...6)
            .focused($composerFocused)
            .foregroundStyle(.primary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("agent-chat-composer")
          Button {
            model.send()
            composerFocused = true
          } label: {
            Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
          }
          .accessibilityLabel(model.composer.canRetry ? "重试发送" : "发送")
          .accessibilityIdentifier("agent-chat-send")
          .disabled(!model.canSend)
        }
      }
      .padding(.horizontal, 10).padding(.vertical, 8)
      .background(.bar)
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("切换至终端视图", systemImage: "terminal", action: openTerminal)
          Divider()
          Button("显示键盘", systemImage: "keyboard") { composerFocused = true }
          Button("重新连接", systemImage: "arrow.clockwise", action: model.reconnect)
          Divider()
          Label("附件、停止与审批请在终端操作", systemImage: "info.circle")
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("session-more-menu")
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
      if phase == .active { model.start() }
      else if phase == .background { model.stop() }
    }
  }
}
