import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native spatial hardware topology of the relay's authenticated live sockets; never inferred from IP addresses.
struct RelayTopologyView: View {
    let topology: RelayTopology
    var localHostID: String? = nil
    var relayEndpoint: String? = nil
    var onSelectHost: ((String) -> Void)? = nil
    @State private var expanded = false
    @State private var hoveredNodeID: String?
    @Environment(\.colorScheme) private var colorScheme

    private var clients: [RelayTopology.Node] { topology.nodes.filter { $0.role == .client } }
    private var hosts: [RelayTopology.Node] { topology.nodes.filter { $0.role == .host } }
    private var relay: RelayTopology.Node? { topology.nodes.first { $0.role == .relay } }
    private var limit: Int { expanded ? 128 : 6 }

    private var visibleClients: [RelayTopology.Node] { Array(clients.prefix(limit)) }
    private var visibleHosts: [RelayTopology.Node] { Array(hosts.prefix(limit)) }

    private let rowPitch: CGFloat = 96
    private let iconSlotHeight: CGFloat = 54
    private let iconOffsetY: CGFloat = -16

    private var graphHeight: CGFloat {
        let maxRows = max(1, max(visibleClients.count, visibleHosts.count))
        return max(204, CGFloat(maxRows) * rowPitch + 24)
    }

    private func isLocal(_ node: RelayTopology.Node) -> Bool {
        node.id == topology.selfNodeId || (node.role == .host && node.hostId != nil && node.hostId == localHostID)
    }

    private func isSelectedHost(_ node: RelayTopology.Node) -> Bool {
        node.role == .host && node.hostId != nil && node.hostId == topology.selectedHostId
    }

    private func isPath(_ node: RelayTopology.Node) -> Bool {
        isLocal(node) || node.id == topology.relayId || isSelectedHost(node)
    }

    private func rowCenterY(_ index: Int, count: Int, totalHeight: CGFloat) -> CGFloat {
        guard count > 0 else { return totalHeight / 2 }
        let visualCenterY = totalHeight / 2 - 4
        if count == 1 { return visualCenterY }
        let span = CGFloat(count - 1) * rowPitch
        let topY = visualCenterY - span / 2
        return topY + CGFloat(index) * rowPitch
    }

    var body: some View {
        let parsedEndpoint = TopologyRelayEndpoint.parse(relayEndpoint)
        let relayKind = relay.map { TopologyDevicePresentation.kind(for: $0, relayEndpoint: parsedEndpoint) } ?? .relay

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text("\(hosts.count) 台电脑 · \(clients.count) 个客户端")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Capsule()
                        .fill(SettingsPalette.accentInk(colorScheme))
                        .frame(width: 16, height: 2.5)
                    Text("当前连接路径")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 6)

            GeometryReader { geometry in
                let width = max(geometry.size.width, 360)
                let height = graphHeight
                let clientX = max(86, width * 0.19)
                let relayX = width * 0.50
                let hostX = min(width - 86, width * 0.81)
                let relayY = height / 2 - 4
                let relayAnchorY = relayY + iconOffsetY + relayKind.portVerticalOffset
                let relayHalfSpan = relayKind.physicalHalfWidth + 1.5
                let labelWidth = min(184, max(124, width * 0.30))
                let accent = SettingsPalette.accentInk(colorScheme)
                let inactiveStroke = Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.18)
                let studioDot = Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045)
                let hubAura = accent.opacity(colorScheme == .dark ? 0.12 : 0.065)

                ZStack {
                    Canvas { context, size in
                        let step: CGFloat = 20
                        var gx: CGFloat = 14
                        while gx < size.width - 8 {
                            var gy: CGFloat = 10
                            while gy < size.height - 8 {
                                context.fill(
                                    Path(ellipseIn: CGRect(x: gx, y: gy, width: 1.25, height: 1.25)),
                                    with: .color(studioDot)
                                )
                                gy += step
                            }
                            gx += step
                        }

                        // Soft radial studio glow behind central relay node
                        let auraCenter = CGPoint(x: relayX, y: relayAnchorY)
                        let auraRect = CGRect(x: auraCenter.x - 84, y: auraCenter.y - 84, width: 168, height: 168)
                        context.fill(
                            Path(ellipseIn: auraRect),
                            with: .radialGradient(
                                Gradient(colors: [hubAura, .clear]),
                                center: auraCenter,
                                startRadius: 6,
                                endRadius: 84
                            )
                        )

                        struct CableSpec {
                            let start: CGPoint
                            let end: CGPoint
                            let active: Bool
                        }

                        var cables: [CableSpec] = []
                        for (index, node) in visibleClients.enumerated() {
                            let centerY = rowCenterY(index, count: visibleClients.count, totalHeight: height)
                            let kind = TopologyDevicePresentation.kind(for: node, relayEndpoint: parsedEndpoint)
                            let local = isLocal(node)
                            let edgeX = local ? kind.haloHalfWidth : kind.physicalHalfWidth
                            let start = CGPoint(
                                x: clientX + edgeX + 1.5,
                                y: centerY + iconOffsetY + kind.portVerticalOffset
                            )
                            let end = CGPoint(x: relayX - relayHalfSpan, y: relayAnchorY)
                            cables.append(CableSpec(start: start, end: end, active: isPath(node)))
                        }
                        for (index, node) in visibleHosts.enumerated() {
                            let centerY = rowCenterY(index, count: visibleHosts.count, totalHeight: height)
                            let kind = TopologyDevicePresentation.kind(for: node, relayEndpoint: parsedEndpoint)
                            let framed = isLocal(node) || isSelectedHost(node)
                            let edgeX = framed ? kind.haloHalfWidth : kind.physicalHalfWidth
                            let start = CGPoint(x: relayX + relayHalfSpan, y: relayAnchorY)
                            let end = CGPoint(
                                x: hostX - edgeX - 1.5,
                                y: centerY + iconOffsetY + kind.portVerticalOffset
                            )
                            cables.append(CableSpec(start: start, end: end, active: isPath(node)))
                        }

                        for passActive in [false, true] {
                            for cable in cables where cable.active == passActive {
                                let dx = abs(cable.end.x - cable.start.x)
                                let dir: CGFloat = cable.end.x >= cable.start.x ? 1 : -1
                                var path = Path()
                                path.move(to: cable.start)
                                path.addCurve(
                                    to: cable.end,
                                    control1: CGPoint(x: cable.start.x + dir * dx * 0.50, y: cable.start.y),
                                    control2: CGPoint(x: cable.end.x - dir * dx * 0.50, y: cable.end.y)
                                )

                                if cable.active {
                                    context.stroke(
                                        path,
                                        with: .color(accent.opacity(colorScheme == .dark ? 0.24 : 0.13)),
                                        style: StrokeStyle(lineWidth: 6.0, lineCap: .round)
                                    )
                                    context.stroke(
                                        path,
                                        with: .color(accent),
                                        style: StrokeStyle(lineWidth: 2.1, lineCap: .round)
                                    )
                                    let dotRadius: CGFloat = 2.6
                                    let dotFill = SettingsPalette.topologyCanvas(colorScheme)
                                    for pt in [cable.start, cable.end] {
                                        let circle = Path(ellipseIn: CGRect(
                                            x: pt.x - dotRadius,
                                            y: pt.y - dotRadius,
                                            width: dotRadius * 2,
                                            height: dotRadius * 2
                                        ))
                                        context.fill(circle, with: .color(dotFill))
                                        context.stroke(circle, with: .color(accent), lineWidth: 1.5)
                                    }
                                } else {
                                    context.stroke(
                                        path,
                                        with: .color(inactiveStroke),
                                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                                    )
                                    let pinRadius: CGFloat = 1.9
                                    for pt in [cable.start, cable.end] {
                                        context.fill(
                                            Path(ellipseIn: CGRect(
                                                x: pt.x - pinRadius,
                                                y: pt.y - pinRadius,
                                                width: pinRadius * 2,
                                                height: pinRadius * 2
                                            )),
                                            with: .color(inactiveStroke)
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .accessibilityHidden(true)

                    if let relay {
                        nodeItem(relay, labelWidth: min(184, labelWidth + 8), parsedEndpoint: parsedEndpoint)
                            .position(x: relayX, y: relayY)
                    }

                    ForEach(Array(visibleClients.enumerated()), id: \.element.id) { index, node in
                        nodeItem(node, labelWidth: labelWidth, parsedEndpoint: parsedEndpoint)
                            .position(x: clientX, y: rowCenterY(index, count: visibleClients.count, totalHeight: height))
                    }

                    ForEach(Array(visibleHosts.enumerated()), id: \.element.id) { index, node in
                        nodeItem(node, labelWidth: labelWidth, parsedEndpoint: parsedEndpoint)
                            .position(x: hostX, y: rowCenterY(index, count: visibleHosts.count, totalHeight: height))
                    }
                }
            }
            .frame(height: graphHeight)

            if (clients.isEmpty && hosts.isEmpty) || max(clients.count, hosts.count) > 6 || topology.truncated {
                HStack(spacing: 10) {
                    if clients.isEmpty && hosts.isEmpty {
                        Text("中转正在运行，等待电脑或客户端接入。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else if topology.truncated {
                        Text("连接较多，已优先显示本机与当前目标。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if max(clients.count, hosts.count) > 6 {
                        Button(expanded ? "收起设备" : "展开全部 \(max(clients.count, hosts.count)) 台设备") {
                            expanded.toggle()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 12)
            } else {
                Spacer().frame(height: 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.topologyCanvas(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder(colorScheme), lineWidth: 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-topology")
    }

    @ViewBuilder
    private func nodeItem(_ node: RelayTopology.Node, labelWidth: CGFloat, parsedEndpoint: TopologyRelayEndpoint?) -> some View {
        let local = isLocal(node)
        let selected = isSelectedHost(node)
        let hovering = hoveredNodeID == node.id
        let interactive = node.hostId != nil && onSelectHost != nil
        let presentation = TopologyDevicePresentation.describe(
            node: node,
            isLocal: local,
            isSelected: selected,
            isHovering: interactive && hovering,
            relayEndpoint: parsedEndpoint
        )
        let accent = SettingsPalette.accentInk(colorScheme)
        let haloSize = presentation.kind.haloSize

        let bodyContent = VStack(spacing: 6) {
            ZStack {
                if local || selected || (interactive && hovering) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            local
                                ? accent.opacity(colorScheme == .dark ? 0.16 : 0.08)
                                : selected
                                    ? accent.opacity(colorScheme == .dark ? 0.12 : 0.055)
                                    : SettingsPalette.hoverFill(colorScheme)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(
                                    local
                                        ? accent.opacity(colorScheme == .dark ? 0.62 : 0.45)
                                        : selected
                                            ? accent.opacity(colorScheme == .dark ? 0.44 : 0.30)
                                            : SettingsPalette.hairline(colorScheme),
                                    lineWidth: local ? 1.15 : 0.85
                                )
                        )
                        .frame(width: haloSize.width, height: haloSize.height)
                }

                TopologyHardwareGlyph(
                    kind: presentation.kind,
                    isActive: local || selected || node.role == .relay,
                    isLocalDevice: local
                )
            }
            .frame(width: 80, height: iconSlotHeight)
            .scaleEffect(interactive && hovering ? 1.035 : 1.0)
            .animation(.easeOut(duration: 0.14), value: hovering)

            VStack(spacing: 1.5) {
                Text(presentation.title)
                    .font(.system(size: 11.5, weight: local || selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 3) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    Text(presentation.subtitle)
                        .font(.system(size: 10.5, weight: (local || selected) ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle((local || selected) ? accent : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(width: labelWidth)
        }
        .contentShape(Rectangle())
        .onHover { over in
            if interactive {
                hoveredNodeID = over ? node.id : (hoveredNodeID == node.id ? nil : hoveredNodeID)
            }
        }

        if let host = node.hostId, let onSelectHost {
            Button { onSelectHost(host) } label: { bodyContent }
                .buttonStyle(.plain)
                .help(presentation.tooltip)
                .accessibilityLabel("\(local ? "本机，" : "")\(node.name)，电脑")
        } else {
            bodyContent
                .help(presentation.tooltip)
                .accessibilityLabel("\(local ? "本机，" : "")\(node.name)，\(node.role == .relay ? "中转机" : node.role == .host ? "电脑" : "客户端")")
        }
    }
}

// MARK: - Relay Endpoint Parsing

struct TopologyRelayEndpoint: Equatable {
    let rawURL: String
    let host: String
    let port: Int?
    let isTLS: Bool
    let isCloudflare: Bool
    let isPrivateLAN: Bool

    var addressLabel: String {
        guard let port else { return host }
        let isDefaultPort = (isTLS && port == 443) || (!isTLS && port == 80)
        return isDefaultPort ? host : "\(host):\(port)"
    }

    static func parse(_ raw: String?) -> TopologyRelayEndpoint? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let isTLS = scheme == "wss" || scheme == "https"
        let lowerHost = host.lowercased()
        let isCloudflare = lowerHost.hasSuffix(".workers.dev")
            || lowerHost.hasSuffix(".pages.dev")
            || lowerHost.contains("cloudflare")
        let isPrivateLAN = isPrivateOrLocalHost(lowerHost)
        return TopologyRelayEndpoint(
            rawURL: trimmed,
            host: host,
            port: url.port,
            isTLS: isTLS,
            isCloudflare: isCloudflare,
            isPrivateLAN: isPrivateLAN
        )
    }

    private static func isPrivateOrLocalHost(_ lowerHost: String) -> Bool {
        if lowerHost == "localhost" || lowerHost == "::1" || lowerHost.hasSuffix(".local") {
            return true
        }
        if lowerHost.hasPrefix("127.") || lowerHost.hasPrefix("10.") || lowerHost.hasPrefix("192.168.") {
            return true
        }
        let octets = lowerHost.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets[0] == 172, (16...31).contains(octets[1]) {
            return true
        }
        return false
    }
}

// MARK: - Hardware Classification & Clean Labeling

enum TopologyHardwareKind: Equatable {
    case relay
    case linuxServerRelay
    case cloudEdgeRelay
    case macMini
    case macBook
    case macDesktop
    case iphone
    case androidPhone
    case tablet
    case terminalClient

    /// Exact physical silhouette half-width so cables plug directly into the hardware edge.
    var physicalHalfWidth: CGFloat {
        switch self {
        case .relay, .cloudEdgeRelay: return 24
        case .linuxServerRelay: return 28
        case .macMini: return 32
        case .macBook: return 34
        case .macDesktop: return 29
        case .iphone: return 12.5
        case .androidPhone: return 13
        case .tablet: return 22
        case .terminalClient: return 23
        }
    }

    /// Silhouette-hugging focus halo dimensions matching each cropped real hardware image.
    var haloSize: CGSize {
        switch self {
        case .relay, .cloudEdgeRelay: return CGSize(width: 58, height: 58)
        case .linuxServerRelay: return CGSize(width: 68, height: 44)
        case .macMini: return CGSize(width: 76, height: 46)
        case .macBook: return CGSize(width: 78, height: 50)
        case .macDesktop: return CGSize(width: 68, height: 52)
        case .iphone, .androidPhone: return CGSize(width: 40, height: 52)
        case .tablet: return CGSize(width: 58, height: 44)
        case .terminalClient: return CGSize(width: 60, height: 44)
        }
    }

    var haloHalfWidth: CGFloat { haloSize.width / 2 }

    /// Vertical cable port alignment relative to the icon slot center.
    var portVerticalOffset: CGFloat {
        switch self {
        case .macBook: return 11
        case .macDesktop: return -3
        default: return 0
        }
    }
}

struct TopologyDevicePresentation {
    let kind: TopologyHardwareKind
    let title: String
    let subtitle: String
    let tooltip: String

    static func kind(for node: RelayTopology.Node, relayEndpoint: TopologyRelayEndpoint? = nil) -> TopologyHardwareKind {
        if node.role == .relay {
            let lower = node.name.lowercased()
            if lower.contains("cloudflare") || relayEndpoint?.isCloudflare == true {
                return .cloudEdgeRelay
            }
            if lower.hasPrefix("linux")
                || lower.contains("linux")
                || lower.contains("ubuntu")
                || lower.contains("debian")
                || lower.contains("centos")
                || lower.contains("alpine")
                || lower.contains("rocky")
                || lower.contains("windows")
                || lower.contains("ecs")
                || lower.contains("vps") {
                return .linuxServerRelay
            }
            return .relay
        }
        let lower = node.name.lowercased()
        if lower.contains("ipad") || lower.contains("tablet") { return .tablet }
        if lower.contains("iphone") || lower.hasPrefix("ios ") { return .iphone }
        if lower.contains("android")
            || lower.contains("sm-")
            || lower.contains("pixel")
            || lower.contains("xiaomi")
            || lower.contains("huawei")
            || lower.contains("oneplus")
            || lower.contains("phone")
            || lower.contains("mobile") {
            return .androidPhone
        }
        if lower.contains("mac mini") || lower.contains("mac-mini") || lower.contains("macmini") || lower.contains("studio") {
            return .macMini
        }
        if lower.contains("macbook") || lower.contains("mbp") || lower.contains("air") {
            return .macBook
        }
        if node.role == .host {
            return .macDesktop
        }
        if lower.hasPrefix("darwin ") || lower.contains("mac") {
            return .macBook
        }
        return .terminalClient
    }

    static func isUnnamedGenericClient(_ raw: String, role: RelayTopology.Node.Role) -> Bool {
        role == .client && raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "client"
    }

    static func cleanDeviceTitle(_ raw: String, role: RelayTopology.Node.Role) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return role == .relay ? "TermBridge Relay" : "设备" }
        if isUnnamedGenericClient(name, role: role) {
            return "未命名客户端"
        }
        for prefix in ["Darwin ", "Android ", "iOS ", "macOS "] {
            if name.hasPrefix(prefix), name.count > prefix.count {
                name = String(name.dropFirst(prefix.count))
                break
            }
        }
        if name.hasSuffix(".local"), name.count > 6 {
            name = String(name.dropLast(6))
        }
        return name
    }

    /// Splits a structured relay name like `"Linux · ecs-hk-01"` or `"macOS · Mac-mini"` into `(osTag, hostName)`.
    static func parseStructuredRelayName(_ raw: String) -> (osTag: String?, hostName: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, "TermBridge Relay") }
        let prefixes: [(prefix: String, tag: String)] = [
            ("Linux · ", "Linux"),
            ("linux · ", "Linux"),
            ("Linux ", "Linux"),
            ("macOS · ", "macOS"),
            ("Darwin · ", "macOS"),
            ("Darwin ", "macOS"),
            ("Windows · ", "Windows"),
            ("Windows ", "Windows"),
        ]
        for entry in prefixes {
            if trimmed.hasPrefix(entry.prefix) {
                var host = String(trimmed.dropFirst(entry.prefix.count)).trimmingCharacters(in: .whitespaces)
                if host.hasSuffix(".local"), host.count > 6 {
                    host = String(host.dropLast(6))
                }
                if !host.isEmpty {
                    return (entry.tag, host)
                }
            }
        }
        if trimmed == "Linux Relay" { return ("Linux", "Linux 节点") }
        if trimmed == "macOS Relay" { return ("macOS", "macOS 节点") }
        if trimmed == "Windows Relay" { return ("Windows", "Windows 节点") }
        var fallback = trimmed
        if fallback.hasSuffix(".local"), fallback.count > 6 {
            fallback = String(fallback.dropLast(6))
        }
        return (nil, fallback)
    }

    static func describe(
        node: RelayTopology.Node,
        isLocal: Bool,
        isSelected: Bool,
        isHovering: Bool,
        relayEndpoint: TopologyRelayEndpoint? = nil
    ) -> TopologyDevicePresentation {
        let hardware = kind(for: node, relayEndpoint: relayEndpoint)

        if node.role == .relay {
            let parsed = parseStructuredRelayName(node.name)
            let address = relayEndpoint?.addressLabel
            let title = parsed.hostName

            let subtitle: String
            if let osTag = parsed.osTag, let address {
                subtitle = "\(osTag) · \(address)"
            } else if let address {
                subtitle = address
            } else if let osTag = parsed.osTag {
                subtitle = "\(osTag) 中转节点"
            } else if hardware == .cloudEdgeRelay {
                subtitle = "云端中转"
            } else {
                subtitle = "中转枢纽"
            }

            var tooltipLines = ["中转节点：\(node.name)"]
            if let raw = relayEndpoint?.rawURL {
                tooltipLines.append("连接地址：\(raw)")
            }
            if node.name == "TermBridge Relay" {
                tooltipLines.append("提示：升级中转端或设置 TB_RELAY_NAME 可自动显示操作系统与主机名")
            }

            return TopologyDevicePresentation(
                kind: hardware,
                title: title,
                subtitle: subtitle,
                tooltip: tooltipLines.joined(separator: "\n")
            )
        }

        let title = cleanDeviceTitle(node.name, role: node.role)
        let unnamed = isUnnamedGenericClient(node.name, role: node.role)

        let subtitle: String
        switch node.role {
        case .relay:
            subtitle = "中转枢纽"
        case .host:
            if isHovering && !isSelected {
                subtitle = "点击切换至此电脑"
            } else if isLocal && isSelected {
                subtitle = "本机 · 当前目标"
            } else if isSelected {
                subtitle = "当前目标"
            } else if isLocal {
                subtitle = "本机"
            } else if node.connections > 1 {
                subtitle = "\(node.connections) 条连接"
            } else {
                subtitle = "主机"
            }
        case .client:
            if isLocal {
                subtitle = node.connections > 1 ? "本机 · \(node.connections) 条连接" : "本机"
            } else if unnamed {
                subtitle = node.connections > 1 ? "CLI / 旧版 · \(node.connections) 条" : "CLI / 旧版客户端"
            } else if node.connections > 1 {
                subtitle = "\(node.connections) 条连接"
            } else {
                subtitle = "客户端"
            }
        }

        let tooltip: String
        if node.role == .host {
            tooltip = "\(node.name) · 点击查看此电脑会话"
        } else if unnamed {
            tooltip = "Client · 连接握手未上报设备名，通常为 tb 命令行、Peer 或旧版客户端"
        } else {
            tooltip = node.name
        }

        return TopologyDevicePresentation(kind: hardware, title: title, subtitle: subtitle, tooltip: tooltip)
    }
}

// MARK: - Official macOS CoreTypes Photorealistic Hardware Image Cache (Tight-Cropped)

private enum TopologySystemHardwareAssets {
    private static let cache = NSCache<NSString, NSImage>()

    private static let localModelCode: String? = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }()

    static func image(for kind: TopologyHardwareKind, preferLocalModel: Bool = false) -> NSImage? {
        let key: String
        let utTypeIDs: [String]

        if preferLocalModel,
           (kind == .macMini || kind == .macBook || kind == .macDesktop),
           let code = localModelCode,
           let localType = UTType(tag: code, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil) {
            key = "local:\(localType.identifier)"
            utTypeIDs = [localType.identifier] + fallbackIdentifiers(for: kind)
        } else {
            key = "kind:\(kind)"
            utTypeIDs = fallbackIdentifiers(for: kind)
        }

        guard !utTypeIDs.isEmpty else { return nil }
        if let cached = cache.object(forKey: key as NSString) { return cached }

        for id in utTypeIDs {
            if let utType = UTType(id) {
                let raw = NSWorkspace.shared.icon(for: utType)
                if let cropped = renderTightCropped(raw) {
                    cache.setObject(cropped, forKey: key as NSString)
                    return cropped
                }
            }
        }
        return nil
    }

    private static func fallbackIdentifiers(for kind: TopologyHardwareKind) -> [String] {
        switch kind {
        case .macMini:
            return ["com.apple.macmini-2024", "com.apple.macmini-2020", "com.apple.macmini"]
        case .macBook:
            return ["com.apple.macbookpro-14-2021-silver", "com.apple.macbookair-13-2022-silver", "com.apple.macbookpro-13-retina-usbc-silver"]
        case .macDesktop:
            return ["com.apple.studio-display", "com.apple.imac-2021-silver"]
        case .iphone:
            return ["com.apple.iphone-16-pro-1", "com.apple.iphone-15-pro-1", "com.apple.iphone-x-1"]
        case .relay, .linuxServerRelay, .cloudEdgeRelay, .androidPhone, .tablet, .terminalClient:
            return []
        }
    }

    /// Renders an `NSImage` at 256×256 and trims transparent padding so hardware silhouettes align cleanly with cables & labels.
    private static func renderTightCropped(_ source: NSImage) -> NSImage? {
        let canvasSide = 256
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: canvasSide,
            pixelsHigh: canvasSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: canvasSide * 4,
            bitsPerPixel: 32
        ), let bytes = rep.bitmapData else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(x: 0, y: 0, width: canvasSide, height: canvasSide))
        NSGraphicsContext.restoreGraphicsState()

        var minX = canvasSide, maxX = -1, minY = canvasSide, maxY = -1
        let stride = rep.bytesPerRow
        for y in 0..<canvasSide {
            let row = bytes.advanced(by: y * stride)
            for x in 0..<canvasSide {
                let alpha = row[x * 4 + 3]
                if alpha > 24 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY, let cg = rep.cgImage else { return nil }
        let pad = 2
        let cropRect = CGRect(
            x: max(0, minX - pad),
            y: max(0, minY - pad),
            width: min(canvasSide, maxX - minX + 1 + pad * 2),
            height: min(canvasSide, maxY - minY + 1 + pad * 2)
        )
        guard let cropped = cg.cropping(to: cropRect) else { return nil }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }
}

// MARK: - Photorealistic System Hardware + Refined Server/Relay Glyphs

struct TopologyHardwareGlyph: View {
    let kind: TopologyHardwareKind
    let isActive: Bool
    var isLocalDevice: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch kind {
        case .relay:
            relayHubGlyph(symbol: "point.3.connected.trianglepath.dotted")
        case .cloudEdgeRelay:
            relayHubGlyph(symbol: "cloud.fill")
        case .linuxServerRelay:
            linuxServerRackGlyph
        case .macMini:
            if let img = TopologySystemHardwareAssets.image(for: .macMini, preferLocalModel: isLocalDevice) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 64, height: 38)
            } else {
                fallbackSquareMacMiniGlyph
            }
        case .macBook:
            if let img = TopologySystemHardwareAssets.image(for: .macBook, preferLocalModel: isLocalDevice) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 68, height: 42)
            } else {
                fallbackMacBookGlyph
            }
        case .macDesktop:
            if let img = TopologySystemHardwareAssets.image(for: .macDesktop, preferLocalModel: isLocalDevice) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 58, height: 46)
            } else {
                fallbackMacDesktopGlyph
            }
        case .iphone:
            if let img = TopologySystemHardwareAssets.image(for: .iphone) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 26, height: 46)
            } else {
                androidPhoneGlyph(isIPhone: true)
            }
        case .androidPhone:
            androidPhoneGlyph(isIPhone: false)
        case .tablet:
            tabletGlyph
        case .terminalClient:
            terminalGlyph
        }
    }

    private var screenWallpaper: LinearGradient {
        LinearGradient(
            colors: colorScheme == .dark
                ? [Color(red: 0.14, green: 0.24, blue: 0.40), Color(red: 0.24, green: 0.37, blue: 0.56)]
                : [Color(red: 0.18, green: 0.32, blue: 0.52), Color(red: 0.34, green: 0.52, blue: 0.72)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var aluminumGradient: LinearGradient {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [Color(white: 0.54), Color(white: 0.38), Color(white: 0.28)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [Color(white: 0.96), Color(white: 0.87), Color(white: 0.78)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func relayHubGlyph(symbol: String) -> some View {
        let accent = SettingsPalette.accentInk(colorScheme)
        return ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(white: 0.25), Color(white: 0.16)]
                            : [Color.white, Color(white: 0.94)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 48, height: 48)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.12), radius: 8, x: 0, y: 4)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isActive ? accent.opacity(0.45) : SettingsPalette.cardBorder(colorScheme),
                            lineWidth: 1
                        )
                )

            Circle()
                .strokeBorder(accent.opacity(colorScheme == .dark ? 0.26 : 0.16), lineWidth: 0.75)
                .frame(width: 36, height: 36)

            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? accent : .secondary)
        }
    }

    /// Tactile dual-unit brushed-slate Linux / cloud server chassis glyph.
    private var linuxServerRackGlyph: some View {
        let accent = SettingsPalette.accentInk(colorScheme)
        return VStack(spacing: 3) {
            serverBladeUnit(ledColor: isActive ? accent : .secondary.opacity(0.45), active: true)
            serverBladeUnit(ledColor: Color.white.opacity(0.32), active: false)
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.48 : 0.18), radius: 7, x: 0, y: 4)
    }

    private func serverBladeUnit(ledColor: Color, active: Bool) -> some View {
        HStack(spacing: 0) {
            // Subtle rack vent slots
            HStack(spacing: 2.5) {
                ForEach(0..<4, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 0.75)
                        .fill(Color.white.opacity(colorScheme == .dark ? 0.20 : 0.18))
                        .frame(width: 2.2, height: 6.5)
                }
            }
            .padding(.leading, 7)

            Spacer(minLength: 4)

            // Drive bay hairline
            RoundedRectangle(cornerRadius: 0.75)
                .fill(Color.white.opacity(0.14))
                .frame(width: 12, height: 2)
                .padding(.trailing, 6)

            // Status LED
            Circle()
                .fill(ledColor)
                .frame(width: active ? 4 : 3, height: active ? 4 : 3)
                .padding(.trailing, 7)
        }
        .frame(width: 56, height: 15)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(red: 0.28, green: 0.31, blue: 0.36), Color(red: 0.19, green: 0.21, blue: 0.26)]
                            : [Color(red: 0.25, green: 0.28, blue: 0.33), Color(red: 0.17, green: 0.19, blue: 0.24)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    active && isActive
                        ? SettingsPalette.accentInk(colorScheme).opacity(0.45)
                        : Color.white.opacity(colorScheme == .dark ? 0.18 : 0.24),
                    lineWidth: 0.75
                )
        )
    }

    private var fallbackSquareMacMiniGlyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(aluminumGradient)
                .frame(width: 40, height: 40)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.22 : 0.75), lineWidth: 0.85)
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: 6, x: 0, y: 3.5)

            Image(systemName: "apple.logo")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.black.opacity(colorScheme == .dark ? 0.55 : 0.42))
        }
    }

    private var fallbackMacBookGlyph: some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(Color(white: 0.11))
                .frame(width: 48, height: 31)
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(screenWallpaper)
                        .padding(2.4)
                )
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .fill(aluminumGradient)
                .frame(width: 60, height: 4.5)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 5, x: 0, y: 3)
        }
    }

    private var fallbackMacDesktopGlyph: some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color(white: 0.11))
                .frame(width: 52, height: 33)
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(screenWallpaper)
                        .padding(2.6)
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 6, x: 0, y: 3)
            Rectangle().fill(aluminumGradient).frame(width: 10, height: 6)
            RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(aluminumGradient).frame(width: 24, height: 2.5)
        }
    }

    private func androidPhoneGlyph(isIPhone: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: isIPhone ? 6.5 : 5.0, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(red: 0.28, green: 0.31, blue: 0.38), Color(red: 0.18, green: 0.20, blue: 0.26)]
                            : [Color(red: 0.24, green: 0.27, blue: 0.33), Color(red: 0.14, green: 0.16, blue: 0.21)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 25, height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: isIPhone ? 4.8 : 3.4, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.20, green: 0.34, blue: 0.56).opacity(0.88),
                                    Color(red: 0.14, green: 0.21, blue: 0.34).opacity(0.95)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .padding(1.8)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: isIPhone ? 4.8 : 3.4, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.18), Color.clear],
                                startPoint: .topLeading,
                                endPoint: .center
                            )
                        )
                        .padding(1.8)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: isIPhone ? 6.5 : 5.0, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.22),
                            lineWidth: 0.9
                        )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.50 : 0.20), radius: 6, x: 0, y: 3.5)

            VStack {
                if isIPhone {
                    Capsule()
                        .fill(Color.black.opacity(0.7))
                        .frame(width: 7.5, height: 2.2)
                        .padding(.top, 4.5)
                } else {
                    Circle()
                        .fill(Color.black.opacity(0.75))
                        .frame(width: 2.6, height: 2.6)
                        .padding(.top, 4)
                }
                Spacer()
                Capsule()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 9, height: 1.4)
                    .padding(.bottom, 4)
            }
            .frame(width: 25, height: 44)
        }
    }

    private var tabletGlyph: some View {
        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
            .fill(Color(white: 0.14))
            .frame(width: 44, height: 32)
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(screenWallpaper)
                    .padding(2.6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 6, x: 0, y: 3)
    }

    private var terminalGlyph: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                UnevenRoundedRectangle(
                    topLeadingRadius: 5.5,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 5.5,
                    style: .continuous
                )
                .fill(colorScheme == .dark ? Color(white: 0.30) : Color(white: 0.88))
                .frame(width: 46, height: 8)

                HStack(spacing: 2.5) {
                    Circle().fill(Color.secondary.opacity(0.55)).frame(width: 2.5, height: 2.5)
                    Circle().fill(Color.secondary.opacity(0.55)).frame(width: 2.5, height: 2.5)
                    Circle().fill(Color.secondary.opacity(0.55)).frame(width: 2.5, height: 2.5)
                }
                .padding(.leading, 5)
            }

            ZStack {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 5.5,
                    bottomTrailingRadius: 5.5,
                    topTrailingRadius: 0,
                    style: .continuous
                )
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.21, green: 0.24, blue: 0.29),
                            Color(red: 0.16, green: 0.18, blue: 0.23)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 46, height: 24)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .offset(x: -8)

                RoundedRectangle(cornerRadius: 0.8)
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 11, height: 1.8)
                    .offset(x: 4, y: 2.5)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.14),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.40 : 0.13), radius: 5, x: 0, y: 3)
    }
}
