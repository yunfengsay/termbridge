import AppKit
import SwiftUI

/// Shared visual language for TermBridge macOS Settings:
/// strict monochrome studio neutrals + ONE unified semantic accent (Cobalt) reserved strictly for active/highlighted states.
enum SettingsPalette {
    static func sidebarBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.118, green: 0.122, blue: 0.133, alpha: 1))
            : Color(nsColor: NSColor(calibratedRed: 0.953, green: 0.957, blue: 0.965, alpha: 1))
    }

    static func canvasBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.094, green: 0.098, blue: 0.106, alpha: 1))
            : Color(nsColor: NSColor(calibratedRed: 0.980, green: 0.982, blue: 0.988, alpha: 1))
    }

    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.137, green: 0.141, blue: 0.157, alpha: 1))
            : Color.white
    }

    static func subtleFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.055)
            : Color.black.opacity(0.038)
    }

    static func hoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.065)
            : Color.black.opacity(0.042)
    }

    static func selectedRowFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.accentColor.opacity(0.20)
            : Color.accentColor.opacity(0.10)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.09)
            : Color.black.opacity(0.075)
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.07)
    }

    static func topologyCanvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.114, green: 0.118, blue: 0.130, alpha: 1))
            : Color(nsColor: NSColor(calibratedRed: 0.965, green: 0.968, blue: 0.976, alpha: 1))
    }

    static func neutralIcon(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.72)
            : Color.black.opacity(0.62)
    }

    static func neutralTileFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.075)
            : Color.black.opacity(0.048)
    }

    static func accentInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.36, green: 0.67, blue: 1.0, alpha: 1))
            : Color.accentColor
    }

    /// Unified positive highlight maps cleanly to the single accent palette (no rainbow green/teal sprawl).
    static func positive(_ scheme: ColorScheme) -> Color {
        accentInk(scheme)
    }

    static func warning(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(nsColor: NSColor(calibratedRed: 0.95, green: 0.72, blue: 0.32, alpha: 1))
            : Color(nsColor: NSColor(calibratedRed: 0.72, green: 0.44, blue: 0.06, alpha: 1))
    }
}

/// Resolves real TermBridge app identity safely (never leaking xctest's Xcode version or generic folder icon).
enum SettingsAppIdentity {
    static var isPackagedTermBridgeApp: Bool {
        Bundle.main.bundleIdentifier == "dev.termbridge.controlcenter"
            && Bundle.main.bundleURL.pathExtension == "app"
    }

    static var shortVersion: String {
        guard isPackagedTermBridgeApp,
              let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !short.isEmpty else {
            return "开发版"
        }
        return short
    }

    static var fullVersion: String {
        guard isPackagedTermBridgeApp else { return "开发版" }
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "开发版"
        let build = info["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }
}

/// Renders the packaged TermBridge AppIcon when running inside TermBridge.app,
/// or a crisp bespoke TermBridge brand squircle in development/test environments (never a generic folder icon).
struct SettingsAppIconBadge: View {
    var size: CGFloat = 28

    var body: some View {
        if SettingsAppIdentity.isPackagedTermBridgeApp,
           let appIcon = NSApp?.applicationIconImage,
           appIcon.size.width > 0 {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.14, green: 0.42, blue: 0.94),
                                Color(red: 0.08, green: 0.26, blue: 0.68)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.14), radius: 3, x: 0, y: 1.5)

                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: size, height: size)
        }
    }
}

/// Unified monochrome icon tile: calm neutral graphite by default; lights up in the single accent color ONLY when highlighted.
struct SettingsIconTile: View {
    let symbol: String
    var highlighted: Bool = false
    var size: CGFloat = 28
    var iconSize: CGFloat = 13
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = SettingsPalette.accentInk(colorScheme)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(
                    highlighted
                        ? accent.opacity(colorScheme == .dark ? 0.22 : 0.12)
                        : SettingsPalette.neutralTileFill(colorScheme)
                )
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: highlighted ? .semibold : .medium))
                .foregroundStyle(highlighted ? accent : SettingsPalette.neutralIcon(colorScheme))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Crisp elevated segmented pill control with consistent active surface in both key and non-key windows.
struct SettingsSegmentedPicker<SelectionValue: Hashable>: View {
    struct Option: Identifiable {
        let value: SelectionValue
        let title: String
        var id: SelectionValue { value }
    }

    let options: [Option]
    @Binding var selection: SelectionValue
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = selection == option.value
                Button {
                    selection = option.value
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4.5)
                        .padding(.horizontal, 8)
                        .background(
                            Group {
                                if selected {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(
                                            colorScheme == .dark
                                                ? Color.white.opacity(0.16)
                                                : Color.white
                                        )
                                        .shadow(
                                            color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.10),
                                            radius: 1.8,
                                            x: 0,
                                            y: 0.8
                                        )
                                }
                            }
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.052))
        )
    }
}

/// Consistent scrollable detail page container with a crisp editorial header.
struct SettingsPageScaffold<HeaderTrailing: View, Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    init(
        title: String,
        subtitle: String,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 20, weight: .semibold))
                            .tracking(-0.3)
                            .foregroundStyle(.primary)
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    headerTrailing()
                }
                .padding(.bottom, 2)

                content()
            }
            .padding(.horizontal, 26)
            .padding(.top, 22)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(SettingsPalette.canvasBackground(colorScheme))
    }
}

/// Single-level grouped container card with crisp hairline border and subtle elevation (no card-in-card nesting).
/// Inner content is clipped cleanly to `12pt` continuous corners so full-bleed selected rows never bleed square corners.
struct SettingsCardSection<HeaderTrailing: View, Content: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    init(
        _ title: String? = nil,
        footer: String? = nil,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || HeaderTrailing.self != EmptyView.self {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let title {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    headerTrailing()
                }
                .padding(.horizontal, 2)
            }

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(SettingsPalette.cardBackground(colorScheme))
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.035),
                        radius: colorScheme == .dark ? 6 : 8,
                        x: 0,
                        y: 2
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder(colorScheme), lineWidth: 0.75)
            )

            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 1)
            }
        }
    }
}

/// Hairline horizontal rule inside a `SettingsCardSection`.
struct SettingsRowDivider: View {
    var leadingInset: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(SettingsPalette.hairline(colorScheme))
            .frame(height: 0.75)
            .padding(.leading, leadingInset)
    }
}

/// Clean labeled row inside a `SettingsCardSection`.
struct SettingsFormRow<Accessory: View>: View {
    let title: String
    let subtitle: String?
    let icon: String?
    let highlighted: Bool
    @ViewBuilder let accessory: () -> Accessory

    init(
        _ title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        highlighted: Bool = false,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.highlighted = highlighted
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon {
                SettingsIconTile(symbol: icon, highlighted: highlighted, size: 28, iconSize: 13)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 16)
            accessory()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

/// Subtle inline callout strip for validation, test feedback, warnings, or success notes.
struct SettingsCallout: View {
    enum Tone { case neutral, positive, warning, error }
    let text: String
    var tone: Tone = .neutral
    var icon: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        switch tone {
        case .neutral: return .secondary
        case .positive: return SettingsPalette.accentInk(colorScheme)
        case .warning: return SettingsPalette.warning(colorScheme)
        case .error: return .red
        }
    }

    private var resolvedIcon: String {
        if let icon { return icon }
        switch tone {
        case .neutral: return "info.circle"
        case .positive: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: resolvedIcon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
                .padding(.top, 1.5)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(tone == .neutral ? Color.secondary : tint)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tone == .neutral ? SettingsPalette.subtleFill(colorScheme) : tint.opacity(colorScheme == .dark ? 0.14 : 0.08))
        )
    }
}

/// Clean tabular status label without decorative dots or heavy pill backgrounds.
struct SettingsStatusLabel: View {
    enum Tone { case neutral, active, positive, warning }
    let text: String
    var tone: Tone = .neutral
    @Environment(\.colorScheme) private var colorScheme

    private var color: Color {
        switch tone {
        case .neutral: return .secondary
        case .active, .positive: return SettingsPalette.accentInk(colorScheme)
        case .warning: return SettingsPalette.warning(colorScheme)
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: tone == .neutral ? .regular : .medium))
            .monospacedDigit()
            .foregroundStyle(color)
            .lineLimit(1)
    }
}
