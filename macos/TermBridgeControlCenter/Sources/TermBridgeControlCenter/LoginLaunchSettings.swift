import AppKit
import ServiceManagement
import SwiftUI

protocol LoginLaunchService: Sendable {
    func status() async -> SMAppService.Status
    func setEnabled(_ enabled: Bool) async throws
}

/// System calls run outside the UI actor. macOS owns the registration and its persisted state.
private actor SystemLoginLaunchService: LoginLaunchService {
    func status() -> SMAppService.Status { SMAppService.mainApp.status }
    func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            if service.status != .enabled && service.status != .requiresApproval { try service.register() }
        } else if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
    }
}

@MainActor final class LoginLaunchSettings: ObservableObject {
    static let shared = LoginLaunchSettings()
    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var loaded = false
    @Published private(set) var updating = false
    @Published private(set) var error: String?
    private let service: any LoginLaunchService
    private var revision = 0

    init(service: any LoginLaunchService = SystemLoginLaunchService()) { self.service = service }
    var requested: Bool { status == .enabled || status == .requiresApproval }
    var description: String {
        if !loaded { return "正在读取系统登录项…" }
        switch status {
        case .enabled: return "已开启，登录 Mac 后自动打开 TermBridge。"
        case .requiresApproval: return "需要在系统设置的「登录项与扩展」中允许 TermBridge。"
        case .notFound: return "尚未登记登录启动，开启后由系统管理。"
        case .notRegistered: return "未开启。"
        @unknown default: return "无法读取登录启动状态，请查看系统设置。"
        }
    }
    func refresh() async {
        guard !updating else { return }
        revision += 1; let current = revision
        let actual = await service.status()
        guard revision == current, !updating else { return }
        if status != actual { error = nil }
        status = actual; loaded = true
    }
    func setEnabled(_ enabled: Bool) async {
        guard !updating else { return }
        revision += 1; updating = true; error = nil
        defer { updating = false }
        do { try await service.setEnabled(enabled) }
        catch { self.error = "无法更改登录启动：\(error.localizedDescription)" }
        status = await service.status(); loaded = true
    }
    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

struct LoginLaunchSettingsView: View {
    @ObservedObject var settings: LoginLaunchSettings = .shared
    var showIcon: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                if showIcon {
                    SettingsIconTile(symbol: "power.circle", highlighted: settings.requested, size: 28, iconSize: 13)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("登录 Mac 后自动启动")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(settings.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("launch-at-login-status")
                }
                Spacer(minLength: 12)
                if settings.updating {
                    ProgressView().controlSize(.small)
                }
                Toggle("", isOn: Binding(
                    get: { settings.requested },
                    set: { enabled in Task { await settings.setEnabled(enabled) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!settings.loaded || settings.updating)
                .accessibilityLabel("登录 Mac 后自动启动")
                .accessibilityIdentifier("launch-at-login")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            if settings.status == .requiresApproval {
                HStack {
                    Spacer()
                    Button("打开系统登录项设置") { settings.openSystemSettings() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
            if let error = settings.error {
                SettingsCallout(text: error, tone: .error)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
        }
        .task { await settings.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await settings.refresh() }
        }
    }
}
