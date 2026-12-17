import AppKit
import SwiftUI

@main
struct TermBridgeControlCenterApp: App {
    @NSApplicationDelegateAdaptor(MacNotificationAppDelegate.self) private var appDelegate
    @StateObject private var model: ControlCenterModel

    init() {
        let sharedModel = ControlCenterModel()
        _model = StateObject(wrappedValue: sharedModel)
        MacNotificationAppDelegate.menuBarModel = sharedModel
        TermbridgeClient.setDiagnosticHandler { AppDiagnostics.shared.record($0, $1) }
        AppDiagnostics.shared.record("app.started", [
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"])
    }

    var body: some Scene {
        WindowGroup("TermBridge", id: "sessions") {
            ControlCenterView(
                model: model,
                usesTranslucentBackdrop: true,
                isStandaloneWindow: true
            )
            .background(WindowOpenerBridge(model: model))
            .background(MacGlassWindowConfigurator())
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            NewSessionCommands(model: model)
            CommandGroup(after: .appInfo) { CheckAppUpdateButton(updater: .shared) }
            CommandGroup(after: .textEditing) {
                Divider()
                Button("查找…") {
                    NSApp.sendAction(#selector(TermBridgeFindResponder.showFindBar(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
                Button("查找下一个") {
                    NSApp.sendAction(#selector(TermBridgeFindResponder.findNextMatch(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("g", modifiers: .command)
                Button("查找上一个") {
                    NSApp.sendAction(#selector(TermBridgeFindResponder.findPreviousMatch(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            }
            // The secondary way back to a session's own terminal. Which view a
            // session opens in belongs in settings; this is here for the case
            // where the conversation cannot be shown and the user needs the
            // terminal for *this* session rather than whichever Host is current.
            CommandGroup(after: .toolbar) {
                Button("快捷搜索对话…", action: model.toggleQuickSearch)
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("全局 Agent 悬浮对话", action: model.toggleGlobalAgent)
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Divider()
                Button("打开当前 Host 的远程桌面", action: model.openDesktop)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("打开当前 Host 的代理浏览器", action: model.openProxyBrowser)
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Button("在终端中打开此会话") {
                    NSApp.sendAction(#selector(TerminalWindowController.showTerminalForSession(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                // The way back, in the same window: switching views must not
                // cost the draft or reopen the session.
                Button("在对话中打开此会话") {
                    NSApp.sendAction(#selector(TerminalWindowController.showChatForSession(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("查看此会话的改动") {
                    NSApp.sendAction(#selector(TerminalWindowController.showChangesForSession(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                // Moving through the navigator's list without leaving the session.
                Divider()
                Button("下一个会话") {
                    NSApp.sendAction(#selector(SessionNavigatorController.selectNextSession(_:)), to: nil, from: nil)
                }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("上一个会话") {
                    NSApp.sendAction(#selector(SessionNavigatorController.selectPreviousSession(_:)), to: nil, from: nil)
                }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            }
        }
        Window("新建对话", id: "new-session") {
            if let creator = model.sessionCreator {
                NewSessionView(creator: creator).id(ObjectIdentifier(creator))
            } else {
                Text(model.sessionCreationError ?? "请先从会话列表选择一个 Host。")
                    .padding(24).frame(width: 440)
            }
        }.windowResizability(.contentSize)
        Window("设置", id: "connection-settings") {
            ConnectionSettingsView(model: model)
        }.windowResizability(.contentMinSize)
        Settings {
            ConnectionSettingsView(model: model)
        }
    }
}

private struct WindowOpenerBridge: View {
    let model: ControlCenterModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                model.openSwiftUIWindow = { id in openWindow(id: id) }
            }
    }
}

/// Configures the standalone Control Center window as a true transparent-titlebar
/// Liquid Glass macOS surface (no opaque titlebar, no duplicate chrome, draggable background).
struct MacGlassWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                Self.configure(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            Self.configure(window)
        }
    }

    @MainActor
    static func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.zoomButton)?.isEnabled = false
    }
}
