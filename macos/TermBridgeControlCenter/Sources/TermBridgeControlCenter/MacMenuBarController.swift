import AppKit
import Combine
import SwiftUI

/// Arrowless macOS Control Center-style transient panel anchored beneath the menu bar item.
/// Uses an active vibrancy surface without private NSPopoverFrame chrome or mismatched arrow tips,
/// while supporting non-activating glance viewing, click-to-type Chinese IME, Esc, and Cmd+W dismissal.
final class MenuBarPopoverPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func performClose(_ sender: Any?) {
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Native macOS status bar item + arrowless transient panel with full left-click / right-click separation.
/// Left-click toggles the Control Center panel (with embedded Global Assistant composer);
/// right-click (or Control-click) opens a standard system context menu including Quit.
@MainActor
final class MacMenuBarController: NSObject {
    nonisolated static let panelSize = NSSize(width: 410, height: 560)
    nonisolated static let panelCornerRadius: CGFloat = 16

    private let model: ControlCenterModel
    private let statusItem: NSStatusItem
    private var panel: MenuBarPopoverPanel?
    private var cancellables = Set<AnyCancellable>()
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var workspaceSpaceObserver: NSObjectProtocol?
    private var windowKeyObserver: NSObjectProtocol?

    init(model: ControlCenterModel) {
        self.model = model
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }

        updateStatusButton()
        observeStatusChanges()
    }

    var isShown: Bool {
        panel?.isVisible ?? false
    }

    static func isContextMenuEvent(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        if event.type == .rightMouseUp || event.type == .rightMouseDown {
            return true
        }
        if (event.type == .leftMouseUp || event.type == .leftMouseDown),
           event.modifierFlags.contains(.control) {
            return true
        }
        return false
    }

    static func frameForPanel(
        size: NSSize,
        anchorRectInScreen: NSRect,
        visibleFrame: NSRect,
        verticalGap: CGFloat = 6,
        horizontalMargin: CGFloat = 8
    ) -> NSRect {
        let idealX = anchorRectInScreen.midX - (size.width / 2)
        let minX = visibleFrame.minX + horizontalMargin
        let maxX = max(minX, visibleFrame.maxX - size.width - horizontalMargin)
        let clampedX = min(max(idealX, minX), maxX)
        let topY = min(anchorRectInScreen.minY - verticalGap, visibleFrame.maxY - verticalGap)
        let originY = max(visibleFrame.minY + horizontalMargin, topY - size.height)
        return NSRect(x: round(clampedX), y: round(originY), width: size.width, height: size.height)
    }

    static func makeConfiguredPanel(
        content: ControlCenterView,
        size: NSSize = panelSize,
        cornerRadius: CGFloat = panelCornerRadius,
        onEscape: (() -> Void)? = nil
    ) -> MenuBarPopoverPanel {
        let panel = MenuBarPopoverPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.onEscape = onEscape

        let hosting = NSHostingView(rootView: content)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = cornerRadius
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
        panel.contentView = hosting
        return panel
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let openItem = NSMenuItem(
            title: isShown ? "收起 TermBridge" : "打开 TermBridge",
            action: #selector(menuTogglePopover),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let chatItem = NSMenuItem(
            title: "全局助手对话",
            action: #selector(menuOpenGlobalChat),
            keyEquivalent: ""
        )
        chatItem.target = self
        menu.addItem(chatItem)

        let floatingItem = NSMenuItem(
            title: "独立悬浮窗",
            action: #selector(menuToggleFloatingHUD),
            keyEquivalent: ""
        )
        floatingItem.target = self
        menu.addItem(floatingItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(menuOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateItem = NSMenuItem(
            title: "检查更新…",
            action: #selector(menuCheckForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        updateItem.isEnabled = MacAppUpdater.shared.canCheck
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 TermBridge",
            action: #selector(menuQuitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    func togglePopover() {
        if isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    func showPopover(activateForInput: Bool = false) {
        guard let button = statusItem.button else { return }
        let panel = ensurePopoverPanel()
        positionPanel(panel, relativeTo: button)
        if activateForInput {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        panel.invalidateShadow()
        installDismissalMonitors()
        model.refresh()
    }

    func closePopover() {
        removeDismissalMonitors()
        panel?.orderOut(nil)
    }

    func invalidate() {
        closePopover()
        panel?.close()
        panel = nil
        cancellables.removeAll()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func openPopoverInGlobalChat() {
        model.popoverMode = .globalChat
        model.globalAgent.markRepliesRead()
        showPopover(activateForInput: true)
        model.globalAgentDraft.focusNonce &+= 1
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        if Self.isContextMenuEvent(NSApp.currentEvent) {
            closePopover()
            let menu = buildContextMenu()
            statusItem.menu = menu
            sender.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    @objc private func menuTogglePopover() {
        togglePopover()
    }

    @objc private func menuOpenGlobalChat() {
        openPopoverInGlobalChat()
    }

    @objc private func menuToggleFloatingHUD() {
        closePopover()
        model.toggleGlobalAgent()
    }

    @objc private func menuOpenSettings() {
        closePopover()
        model.openAppWindow("connection-settings")
    }

    @objc private func menuCheckForUpdates() {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)
        MacAppUpdater.shared.check()
    }

    @objc private func menuQuitApp() {
        NSApplication.shared.terminate(nil)
    }

    private func ensurePopoverPanel() -> MenuBarPopoverPanel {
        if let existing = panel {
            return existing
        }
        let root = ControlCenterView(
            model: model,
            usesTranslucentBackdrop: true,
            onClosePopover: { [weak self] in self?.closePopover() }
        )
        let created = Self.makeConfiguredPanel(
            content: root,
            size: Self.panelSize,
            cornerRadius: Self.panelCornerRadius,
            onEscape: { [weak self] in
                guard let self else { return }
                if self.model.popoverMode == .globalChat {
                    self.model.popoverMode = .sessions
                } else {
                    self.closePopover()
                }
            }
        )
        panel = created
        return created
    }

    private func positionPanel(_ panel: NSPanel, relativeTo button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        let buttonRectInWindow = button.convert(button.bounds, to: nil)
        let anchorRectInScreen = buttonWindow.convertToScreen(buttonRectInWindow)
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorRectInScreen) })
            ?? buttonWindow.screen
            ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = Self.frameForPanel(
            size: Self.panelSize,
            anchorRectInScreen: anchorRectInScreen,
            visibleFrame: visibleFrame
        )
        panel.setFrame(frame, display: false)
    }

    private func isPointInsideStatusButton(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem.button, let window = button.window else { return false }
        let rectInWindow = button.convert(button.bounds, to: nil)
        let rectInScreen = window.convertToScreen(rectInWindow)
        return rectInScreen.insetBy(dx: -2, dy: -2).contains(screenPoint)
    }

    private func installDismissalMonitors() {
        removeDismissalMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isShown else { return }
                if self.isPointInsideStatusButton(NSEvent.mouseLocation) { return }
                self.closePopover()
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isShown, let panel = self.panel else { return event }
            if NSApp.modalWindow != nil { return event }
            if self.isPointInsideStatusButton(NSEvent.mouseLocation) { return event }
            if let eventWindow = event.window {
                if eventWindow == panel
                    || eventWindow.parent == panel
                    || eventWindow.sheetParent == panel
                    || eventWindow.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                    return event
                }
            } else if panel.frame.contains(NSEvent.mouseLocation) {
                return event
            }
            self.closePopover()
            return event
        }

        workspaceSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }

        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let becomingKey = notification.object as? NSWindow
            Task { @MainActor [weak self] in
                guard let self, self.isShown, let panel = self.panel, let becomingKey else { return }
                if becomingKey == panel
                    || becomingKey.parent == panel
                    || becomingKey.sheetParent == panel
                    || becomingKey.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                    return
                }
                self.closePopover()
            }
        }
    }

    private func removeDismissalMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let workspaceSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceSpaceObserver)
            self.workspaceSpaceObserver = nil
        }
        if let windowKeyObserver {
            NotificationCenter.default.removeObserver(windowKeyObserver)
            self.windowKeyObserver = nil
        }
    }

    private func observeStatusChanges() {
        model.$agents
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusButton() }
            .store(in: &cancellables)
        model.fleetEvents.$actionableCount
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusButton() }
            .store(in: &cancellables)
        model.globalAgent.drawerSignal.$hasUnreadReply
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusButton() }
            .store(in: &cancellables)
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }
        let symbolName = model.attentionCount > 0
            ? "exclamationmark.circle.fill"
            : "point.3.connected.trianglepath.dotted"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "TermBridge")
        image?.isTemplate = true
        button.image = image
        button.title = " " + model.menuTitle
    }
}
