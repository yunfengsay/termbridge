import SwiftUI
import AppKit

enum MacBrowserConnection {
    static func command(_ arguments: [String]) throws -> [String] {
        let installation = CLIInstallation(home: FileManager.default.homeDirectoryForCurrentUser)
        guard let node = installation.inspect().runtime?.node else { throw CLIInstallationError(message: "请先在命令行设置中安装 TB 运行环境。") }
        guard let entry = Bundle.main.resourceURL?.appendingPathComponent("Browser/bridge.mjs"), FileManager.default.fileExists(atPath: entry.path) else { throw CLIInstallationError(message: "此 App 缺少 Chrome 连接组件，请安装新版本。") }
        return [node.path, entry.path] + arguments
    }
    static func run(_ arguments: [String]) throws -> [String: Any] {
        let command = try command(arguments)
        let installation = CLIInstallation(home: FileManager.default.homeDirectoryForCurrentUser)
        let output = try CLICommand.run(command[0], Array(command.dropFirst()), environment: installation.environment, timeout: 25)
        guard let data = output.data(using: .utf8), let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CLIInstallationError(message: "Chrome 连接状态无法读取。") }
        return result
    }
    static func prepare() async {
        _ = await Task.detached(priority: .utility) { try? run(["install"]) }.value
    }
}

struct BrowserSettingsView: View {
    @State private var status = "正在检测…"
    @State private var connected = false
    @State private var enabled = false
    @State private var busy = false
    @State private var checked = false
    @Environment(\.colorScheme) private var colorScheme

    private var extensionDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".termbridge/browser/extension")
    }

    var body: some View {
        SettingsPageScaffold(
            title: "Chrome 扩展",
            subtitle: "授权后，已连接的 Agent 可直接读取网页、输入点击及管理标签页；在扩展中随时可关闭。",
            headerTrailing: {
                Button("检测连接") { perform() }
                    .disabled(busy)
            }
        ) {
            SettingsCardSection("连接状态") {
                HStack(alignment: .center, spacing: 12) {
                    SettingsIconTile(
                        symbol: "globe",
                        highlighted: connected && enabled,
                        size: 32,
                        iconSize: 14.5
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Chrome Native Messaging 桥接")
                            .font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 6) {
                            if busy { ProgressView().controlSize(.mini) }
                            Text(status)
                                .font(.system(size: 12))
                                .foregroundStyle(connected && enabled ? SettingsPalette.positive(colorScheme) : .secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 12)
                    Button("安装连接组件") { perform(install: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

            SettingsCardSection(
                "加载未上架扩展",
                footer: "开启后，已连接的 TB Agent 可以读取网页、输入、点击和管理标签页；在插件中关闭即可停止后续操作。"
            ) {
                stepRow("01", title: "打开 Chrome 扩展管理", detail: "点击下方按钮进入 chrome://extensions/，在页面右上角开启「开发者模式」。")
                SettingsRowDivider(leadingInset: 54)
                stepRow("02", title: "加载插件目录", detail: "点击「加载已解压的扩展程序」，选择 TermBridge 插件目录。")
                SettingsRowDivider(leadingInset: 54)
                stepRow("03", title: "启用浏览器协助", detail: "在浏览器右上角打开 TermBridge 扩展图标并开启「浏览器协助」。")

                SettingsRowDivider(leadingInset: 0)

                HStack(spacing: 10) {
                    Button("打开插件目录") { NSWorkspace.shared.open(extensionDirectory) }
                    Button("打开 Chrome 扩展管理", action: openChrome)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .task { if !checked { perform() } }
    }

    private func stepRow(_ number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(SettingsPalette.neutralIcon(colorScheme))
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(SettingsPalette.neutralTileFill(colorScheme))
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func openChrome() {
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let url = URL(string: "chrome://extensions/") else {
            status = "请先安装 Chrome。"
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    private func perform(install: Bool = false) {
        guard !busy else { return }; busy = true; checked = true
        Task {
            do {
                let result = try await Task.detached(priority: .utility) {
                    if install { _ = try MacBrowserConnection.run(["install"]) }
                    return try MacBrowserConnection.run(["status"])
                }.value
                let isConnected = result["connected"] as? Bool == true
                let isEnabled = result["enabled"] as? Bool == true
                let isInstalled = result["installed"] as? Bool == true
                connected = isConnected
                enabled = isEnabled
                status = isConnected
                    ? (isEnabled ? "已连接 · 浏览器协助已开启" : "已连接 · 请在插件中开启协助")
                    : (isInstalled ? "连接组件已安装 · 等待 Chrome 插件连接" : "尚未安装 Chrome 连接组件")
            } catch {
                connected = false
                enabled = false
                status = error.localizedDescription
            }
            busy = false
        }
    }
}
