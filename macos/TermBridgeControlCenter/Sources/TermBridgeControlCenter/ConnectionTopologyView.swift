import SwiftUI

struct ConnectionTopologyView: View {
    @ObservedObject var model: ControlCenterModel
    @State private var error: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let topology = model.topology {
                ScrollView {
                    RelayTopologyView(topology: topology, localHostID: model.localHostID, relayEndpoint: model.activeProfile?.relayURL) { host in
                        guard let profile = model.activeProfile else { return }
                        do {
                            try model.connectTopologyHost(host, using: profile, topology: topology)
                            error = nil
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
                .frame(maxHeight: 460)
            } else if model.activeProfile == nil {
                localOnlyCanvas
            } else {
                connectingCanvas
            }

            if let error {
                SettingsCallout(text: error, tone: .error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var localOnlyCanvas: some View {
        let hostName = TopologyDevicePresentation.cleanDeviceTitle(
            MachineIdentity.computerName,
            role: .host
        )
        let kind: TopologyHardwareKind = hostName.lowercased().contains("mini") ? .macMini : .macBook
        let accent = SettingsPalette.accentInk(colorScheme)
        let haloSize = kind.haloSize

        return HStack(spacing: 20) {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(accent.opacity(colorScheme == .dark ? 0.16 : 0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(accent.opacity(0.42), lineWidth: 1.1)
                        )
                        .frame(width: haloSize.width, height: haloSize.height)
                    TopologyHardwareGlyph(kind: kind, isActive: true, isLocalDevice: true)
                }
                .frame(width: 80, height: 54)
                Text(hostName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("本机模式")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(accent)
            }
            .frame(width: 132)

            VStack(alignment: .leading, spacing: 6) {
                Text("当前仅使用本机会话")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("在下方添加远端连接，或在「内网服务」开启共享与中转后，这里会实时展示本机与所有已连接设备的网络拓扑。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.topologyCanvas(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder(colorScheme), lineWidth: 0.75)
        )
    }

    private var connectingCanvas: some View {
        let localName = TopologyDevicePresentation.cleanDeviceTitle(
            ProcessInfo.processInfo.hostName,
            role: .host
        )
        let localKind: TopologyHardwareKind = localName.lowercased().contains("mini") ? .macMini : .macBook
        let remoteProfile = model.activeProfile
        let remoteName = remoteProfile.map {
            TopologyDevicePresentation.cleanDeviceTitle($0.displayName, role: .host)
        } ?? "远端主机"
        let remoteKind: TopologyHardwareKind = {
            if let remoteProfile, !remoteProfile.isDirectConnection { return .relay }
            return remoteName.lowercased().contains("mini") ? .macMini : .macDesktop
        }()

        return VStack(spacing: 12) {
            HStack(spacing: 24) {
                VStack(spacing: 5) {
                    TopologyHardwareGlyph(kind: localKind, isActive: true, isLocalDevice: true)
                        .frame(width: 78, height: 50)
                    Text(localName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Text("本机")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.accentInk(colorScheme))
                }
                .frame(width: 126)

                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        Capsule()
                            .fill(SettingsPalette.hairline(colorScheme))
                            .frame(width: 42, height: 1.5)
                        Image(systemName: "network")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                        Capsule()
                            .fill(SettingsPalette.hairline(colorScheme))
                            .frame(width: 42, height: 1.5)
                    }
                    Text(model.phoneHubStatus)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(model.phoneHubOnline ? SettingsPalette.accentInk(colorScheme) : .secondary)
                        .lineLimit(1)
                }

                VStack(spacing: 5) {
                    TopologyHardwareGlyph(kind: remoteKind, isActive: model.phoneHubOnline)
                        .frame(width: 78, height: 50)
                    Text(remoteName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Text(remoteKind == .relay ? "中转服务" : "远端目标")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 126)
            }

            Text("尚未收到拓扑快照。连接断开时会清除旧图；旧版中转需要升级才能提供拓扑。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.topologyCanvas(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder(colorScheme), lineWidth: 0.75)
        )
    }
}
