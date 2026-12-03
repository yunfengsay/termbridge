import AppKit
import SwiftUI

struct MacPeerSettingsView: View {
    @ObservedObject var service: MacPeerService
    let profiles: [ConnectionSettings]
    @State private var selection: UUID?
    @State private var copiedDeviceID = false
    @Environment(\.colorScheme) private var colorScheme

    private var eligibleProfiles: [ConnectionSettings] {
        profiles.filter { !$0.hostID.isEmpty }
    }

    private var profile: ConnectionSettings? {
        eligibleProfiles.first { $0.id == selection } ?? eligibleProfiles.first
    }

    var body: some View {
        SettingsPageScaffold(
            title: "Peer 权限",
            subtitle: "按 Host 精细授权远端 Agent 使用这台 Mac 的受控文件与命令工具。"
        ) {
            // Section 1: Local Peer Device Identity
            SettingsCardSection(
                "本机 Peer 身份",
                footer: "App 与 CLI 独立授权；关闭窗口仍保持在线，退出 App 会断开 Peer 并终止其执行中的命令。在远端使用 tb peer list 查询，用 --device 精确指定。"
            ) {
                HStack(alignment: .center, spacing: 12) {
                    SettingsIconTile(symbol: "laptopcomputer.and.iphone", size: 30, iconSize: 13.5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("设备 ID")
                            .font(.system(size: 13, weight: .medium))
                        Text(service.configuration.deviceID)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 12)
                    Button(copiedDeviceID ? "已复制" : "复制 ID") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(service.configuration.deviceID, forType: .string)
                        copiedDeviceID = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedDeviceID = false }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            // Section 2: Authorized Host Selector
            SettingsCardSection("选择授权的 Host") {
                if eligibleProfiles.isEmpty {
                    SettingsFormRow(
                        "尚未发现可授权的远端 Host",
                        subtitle: "请先在「连接与拓扑」添加连接，并等待发现具体 Host。",
                        icon: "desktopcomputer.trianglebadge.exclamationmark"
                    ) {
                        EmptyView()
                    }
                } else {
                    ForEach(Array(eligibleProfiles.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { SettingsRowDivider(leadingInset: 56) }
                        let isSelected = profile?.id == item.id
                        let peerStatus = service.statuses[MacPeerConfiguration.scope(item)] ?? "等待连接"
                        let accent = SettingsPalette.accentInk(colorScheme)

                        Button {
                            selection = item.id
                        } label: {
                            HStack(spacing: 12) {
                                SettingsIconTile(
                                    symbol: "desktopcomputer",
                                    highlighted: isSelected,
                                    size: 28,
                                    iconSize: 13
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(.primary)
                                    Text(peerStatus)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 12)
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 14))
                                        .foregroundStyle(accent)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(isSelected ? SettingsPalette.selectedRowFill(colorScheme) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Section 3: Permissions for Selected Host
            if let profile {
                SettingsCardSection(
                    "本机权限 · 仅限 \(profile.displayName)",
                    footer: "授权关闭时仍可发现设备，但无法读写文件或执行命令。撤销会立即停止正在执行的命令，已写入的文件不会自动撤回。"
                ) {
                    SettingsFormRow(
                        "允许此 Host 使用本机工具",
                        subtitle: "开启后，远端 Agent 可按下方范围调用本机 Peer 能力",
                        icon: "checkmark.shield",
                        highlighted: service.permission(for: profile).enabled
                    ) {
                        Toggle("", isOn: binding(\.enabled, profile))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .accessibilityLabel("允许此 Host 使用本机工具")
                    }

                    SettingsRowDivider(leadingInset: 16)

                    MacPeerRootsEditor(service: service, profile: profile)
                        .id(MacPeerConfiguration.scope(profile))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                    SettingsRowDivider(leadingInset: 16)

                    SettingsFormRow(
                        "文件权限",
                        subtitle: "仅作用于上方已开放的目录列表",
                        icon: "doc.text"
                    ) {
                        SettingsSegmentedPicker(
                            options: [
                                .init(value: MacPeerPermission.FileAccess.off, title: "关闭"),
                                .init(value: MacPeerPermission.FileAccess.ro, title: "只读"),
                                .init(value: MacPeerPermission.FileAccess.rw, title: "读写"),
                            ],
                            selection: binding(\.files, profile)
                        )
                        .frame(width: 190)
                    }

                    SettingsRowDivider(leadingInset: 16)

                    SettingsFormRow(
                        "允许执行命令",
                        subtitle: "使用完整的当前用户权限执行本机命令",
                        icon: "terminal"
                    ) {
                        Toggle("", isOn: binding(\.execute, profile))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .accessibilityLabel("允许执行命令（完整的当前用户权限）")
                    }

                    SettingsCallout(
                        text: "目录限制只约束文件工具，不限制命令执行。开启命令权限后，远端 Agent 可以访问当前用户能访问的其他目录与资源；系统隐私权限仍需在 macOS 中手动授权。",
                        tone: .warning
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)

                    SettingsRowDivider(leadingInset: 0)

                    HStack {
                        Spacer()
                        Button("撤销此 Host 的全部授权", role: .destructive) {
                            service.setPermission(MacPeerPermission(), for: profile)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }

            if let error = service.error {
                SettingsCallout(text: error, tone: .warning)
            }
        }
    }

    private func binding<Value>(_ key: WritableKeyPath<MacPeerPermission, Value>, _ profile: ConnectionSettings) -> Binding<Value> {
        Binding(get: { service.permission(for: profile)[keyPath: key] }, set: { value in
            var next = service.permission(for: profile); next[keyPath: key] = value
            service.setPermission(next, for: profile)
        })
    }
}

private struct MacPeerRootsEditor: View {
    @ObservedObject var service: MacPeerService
    let profile: ConnectionSettings
    @State private var input = ""
    @State private var error: String?
    @Environment(\.colorScheme) private var colorScheme
    private var permission: MacPeerPermission { service.permission(for: profile) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("开放目录")
                    .font(.system(size: 13, weight: .medium))
                SettingsStatusLabel(text: "\(permission.roots.count)/32", tone: .neutral)
                Spacer()
                Button("选择多个目录…", systemImage: "folder.badge.plus") { chooseRoots() }
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("开放目录路径", text: $input, prompt: Text("例如 ~/Projects（无需引号）"))
                    .labelsHidden()
                    .accessibilityLabel("开放目录路径")
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { add([input]) }
                Button("添加", systemImage: "plus") { add([input]) }
                    .disabled(input.isEmpty)
                    .controlSize(.regular)
            }

            if permission.roots.isEmpty {
                Text("尚未开放目录")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(permission.roots, id: \.self) { path in
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(path == permission.root ? SettingsPalette.accentInk(colorScheme) : SettingsPalette.neutralIcon(colorScheme))
                            Text(path)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(2)
                            if path == permission.root {
                                SettingsStatusLabel(text: "默认", tone: .active)
                            } else {
                                Button("设为默认") {
                                    var next = permission
                                    next.roots = [path] + next.roots.filter { $0 != path }
                                    service.setPermission(next, for: profile)
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11.5))
                            }
                            Button(role: .destructive) { remove(path) } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除该目录的授权")
                            .accessibilityLabel("移除 \(path)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(SettingsPalette.subtleFill(colorScheme))
                        )
                    }
                }
            }

            Text("支持手输完整路径、空格与中文，或在选择器中多选。相对路径和命令默认使用第一项；移除最后一项会关闭文件和命令权限。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error {
                SettingsCallout(text: error, tone: .warning)
            }
        }
    }

    private func add(_ paths: [String]) {
        var next = permission
        next.roots.append(contentsOf: paths)
        do {
            next = try next.validated()
            service.setPermission(next, for: profile)
            if service.permission(for: profile) == next { input = ""; error = nil }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ path: String) {
        var next = permission
        next.roots.removeAll { $0 == path }
        if next.roots.isEmpty { next.files = .off; next.execute = false }
        service.setPermission(next, for: profile)
        error = nil
    }

    private func chooseRoots() {
        let panel = NSOpenPanel()
        panel.title = "选择允许 Peer 文件工具访问的目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        add(panel.urls.map(\.path))
    }
}
