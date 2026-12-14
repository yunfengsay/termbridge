import AppKit
import SwiftTerm
import SwiftUI

/// Terminal appearance presets for macOS Control Center (Session Navigator & standalone windows).
enum MacTerminalThemePreset: String, CaseIterable, Identifiable {
    case auto
    case frostedLight
    case paperWarm
    case mistDark
    case obsidian

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "跟随系统"
        case .frostedLight: return "明亮磨砂"
        case .paperWarm: return "纸墨护眼"
        case .mistDark: return "深灰玻璃"
        case .obsidian: return "深邃纯黑"
        }
    }

    /// Fixed window appearance when a light/dark preset is chosen; `nil` follows macOS system appearance.
    var windowAppearance: NSAppearance? {
        switch self {
        case .auto: return nil
        case .frostedLight, .paperWarm: return NSAppearance(named: .aqua)
        case .mistDark, .obsidian: return NSAppearance(named: .darkAqua)
        }
    }
}

enum MacTerminalOpacityLevel: Double, CaseIterable, Identifiable {
    case airy = 0.68
    case balanced = 0.78
    case calm = 0.88
    case solid = 1.0

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .airy: return "通透 (68%)"
        case .balanced: return "均衡 (78%)"
        case .calm: return "沉稳 (88%)"
        case .solid: return "不透明 (100%)"
        }
    }
}

struct MacTerminalAppearanceSettings: Equatable {
    static let presetDefaultsKey = "terminal.themePreset"
    static let translucentDefaultsKey = "terminal.liquidGlass"
    static let opacityDefaultsKey = "terminal.backgroundOpacity"
    static let changedNotification = Notification.Name("termbridgeTerminalThemeChanged")

    var preset: MacTerminalThemePreset
    var translucent: Bool
    var opacity: Double

    var effectiveOpacity: CGFloat {
        guard translucent else { return 1.0 }
        return CGFloat(min(max(opacity, 0.55), 0.96))
    }

    var isTranslucent: Bool { effectiveOpacity < 0.999 }

    static func load(from defaults: UserDefaults = .standard) -> MacTerminalAppearanceSettings {
        let preset = defaults.string(forKey: presetDefaultsKey)
            .flatMap(MacTerminalThemePreset.init(rawValue:)) ?? .auto
        let translucent = defaults.object(forKey: translucentDefaultsKey) as? Bool ?? true
        let rawOpacity = defaults.object(forKey: opacityDefaultsKey) as? Double ?? MacTerminalOpacityLevel.balanced.rawValue
        let clampedOpacity = min(max(rawOpacity, 0.55), 1.0)
        return MacTerminalAppearanceSettings(preset: preset, translucent: translucent, opacity: clampedOpacity)
    }

    static func save(_ settings: MacTerminalAppearanceSettings, to defaults: UserDefaults = .standard) {
        defaults.set(settings.preset.rawValue, forKey: presetDefaultsKey)
        defaults.set(settings.translucent, forKey: translucentDefaultsKey)
        defaults.set(settings.opacity, forKey: opacityDefaultsKey)
        NotificationCenter.default.post(name: changedNotification, object: nil)
    }

    func resolved(for systemAppearance: NSAppearance?) -> ResolvedMacTerminalTheme {
        let systemDark = (systemAppearance ?? NSApp?.effectiveAppearance)?
            .bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let effectivePreset: MacTerminalThemePreset
        switch preset {
        case .auto: effectivePreset = systemDark ? .mistDark : .frostedLight
        default: effectivePreset = preset
        }
        let opacity = effectiveOpacity
        let translucent = opacity < 0.999

        switch effectivePreset {
        case .frostedLight, .auto:
            return ResolvedMacTerminalTheme(
                preset: effectivePreset,
                requestedPreset: preset,
                isDark: false,
                isTranslucent: translucent,
                backgroundOpacity: opacity,
                surfaceAppearance: NSAppearance(named: .aqua),
                windowAppearance: preset.windowAppearance,
                backgroundBase: NSColor(srgbRed: 0.972, green: 0.978, blue: 0.990, alpha: 1.0),
                foregroundColor: NSColor(srgbRed: 0.110, green: 0.129, blue: 0.169, alpha: 1.0),
                caretColor: NSColor(srgbRed: 0.114, green: 0.420, blue: 0.878, alpha: 1.0),
                footerTint: NSColor(srgbRed: 0.955, green: 0.963, blue: 0.978, alpha: translucent ? 0.62 : 1.0),
                dividerColor: NSColor.black.withAlphaComponent(0.08),
                composerFill: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: translucent ? 0.86 : 0.98),
                composerBorder: NSColor.black.withAlphaComponent(0.13),
                composerPlaceholder: NSColor(srgbRed: 0.110, green: 0.129, blue: 0.169, alpha: 0.45),
                ansi16: Self.lightAnsiPalette
            )
        case .paperWarm:
            return ResolvedMacTerminalTheme(
                preset: .paperWarm,
                requestedPreset: preset,
                isDark: false,
                isTranslucent: translucent,
                backgroundOpacity: opacity,
                surfaceAppearance: NSAppearance(named: .aqua),
                windowAppearance: preset.windowAppearance,
                backgroundBase: NSColor(srgbRed: 0.968, green: 0.952, blue: 0.920, alpha: 1.0),
                foregroundColor: NSColor(srgbRed: 0.145, green: 0.128, blue: 0.110, alpha: 1.0),
                caretColor: NSColor(srgbRed: 0.660, green: 0.340, blue: 0.120, alpha: 1.0),
                footerTint: NSColor(srgbRed: 0.945, green: 0.927, blue: 0.892, alpha: translucent ? 0.68 : 1.0),
                dividerColor: NSColor(srgbRed: 0.25, green: 0.20, blue: 0.14, alpha: 0.10),
                composerFill: NSColor(srgbRed: 0.992, green: 0.984, blue: 0.966, alpha: translucent ? 0.82 : 0.98),
                composerBorder: NSColor(srgbRed: 0.25, green: 0.20, blue: 0.14, alpha: 0.14),
                composerPlaceholder: NSColor(srgbRed: 0.145, green: 0.128, blue: 0.110, alpha: 0.46),
                ansi16: Self.lightAnsiPalette
            )
        case .mistDark:
            return ResolvedMacTerminalTheme(
                preset: .mistDark,
                requestedPreset: preset,
                isDark: true,
                isTranslucent: translucent,
                backgroundOpacity: opacity,
                surfaceAppearance: NSAppearance(named: .darkAqua),
                windowAppearance: preset.windowAppearance,
                backgroundBase: NSColor(srgbRed: 0.118, green: 0.132, blue: 0.165, alpha: 1.0),
                foregroundColor: NSColor(srgbRed: 0.910, green: 0.929, blue: 0.960, alpha: 1.0),
                caretColor: NSColor(srgbRed: 0.431, green: 0.706, blue: 1.000, alpha: 1.0),
                footerTint: NSColor(srgbRed: 0.135, green: 0.150, blue: 0.185, alpha: translucent ? 0.62 : 1.0),
                dividerColor: NSColor.white.withAlphaComponent(0.09),
                composerFill: NSColor(srgbRed: 0.068, green: 0.080, blue: 0.104, alpha: translucent ? 0.72 : 0.95),
                composerBorder: NSColor.white.withAlphaComponent(0.16),
                composerPlaceholder: NSColor(srgbRed: 0.910, green: 0.929, blue: 0.960, alpha: 0.44),
                ansi16: Self.darkAnsiPalette
            )
        case .obsidian:
            return ResolvedMacTerminalTheme(
                preset: .obsidian,
                requestedPreset: preset,
                isDark: true,
                isTranslucent: translucent,
                backgroundOpacity: opacity,
                surfaceAppearance: NSAppearance(named: .darkAqua),
                windowAppearance: preset.windowAppearance,
                backgroundBase: NSColor(srgbRed: 0.065, green: 0.070, blue: 0.086, alpha: 1.0),
                foregroundColor: NSColor(srgbRed: 0.895, green: 0.914, blue: 0.945, alpha: 1.0),
                caretColor: NSColor.systemGreen,
                footerTint: NSColor(srgbRed: 0.095, green: 0.102, blue: 0.120, alpha: translucent ? 0.70 : 1.0),
                dividerColor: NSColor.white.withAlphaComponent(0.08),
                composerFill: NSColor(srgbRed: 0.110, green: 0.118, blue: 0.142, alpha: translucent ? 0.78 : 0.96),
                composerBorder: NSColor.white.withAlphaComponent(0.14),
                composerPlaceholder: NSColor(srgbRed: 0.895, green: 0.914, blue: 0.945, alpha: 0.44),
                ansi16: Self.darkAnsiPalette
            )
        }
    }

    private static func termColor(_ hex: UInt32) -> SwiftTerm.Color {
        let r = UInt16((hex >> 16) & 0xff) * 257
        let g = UInt16((hex >> 8) & 0xff) * 257
        let b = UInt16(hex & 0xff) * 257
        return SwiftTerm.Color(red: r, green: g, blue: b)
    }

    /// High-contrast calibrated ANSI 16-color palette for Light Mode surfaces.
    static let lightAnsiPalette: [SwiftTerm.Color] = [
        termColor(0x1E232B), // 0 black
        termColor(0xC92A2A), // 1 red
        termColor(0x127A48), // 2 green
        termColor(0x9A5B00), // 3 yellow/amber
        termColor(0x185ADB), // 4 blue (crisp cobalt)
        termColor(0x862E9C), // 5 magenta
        termColor(0x0B7285), // 6 cyan
        termColor(0x5A6472), // 7 white (readable mid-gray on light canvas)
        termColor(0x6B7280), // 8 bright black
        termColor(0xE03131), // 9 bright red
        termColor(0x1B8E56), // 10 bright green
        termColor(0xB86B00), // 11 bright yellow
        termColor(0x2563EB), // 12 bright blue
        termColor(0x9C36B5), // 13 bright magenta
        termColor(0x0E8499), // 14 bright cyan
        termColor(0x111827), // 15 bright white (deep ink on light canvas)
    ]

    /// Luminous calibrated ANSI 16-color palette for Dark Mode surfaces (fixes low-contrast ANSI blue).
    static let darkAnsiPalette: [SwiftTerm.Color] = [
        termColor(0x2B303B), // 0 black
        termColor(0xF07178), // 1 red
        termColor(0x7BD88F), // 2 green
        termColor(0xF5C97B), // 3 yellow
        termColor(0x6EB4FF), // 4 blue (luminous sky blue — clear on dark glass)
        termColor(0xC792EA), // 5 magenta
        termColor(0x72D6D1), // 6 cyan
        termColor(0xDDE3EC), // 7 white
        termColor(0x7A8699), // 8 bright black
        termColor(0xFF8B92), // 9 bright red
        termColor(0x9CE5AC), // 10 bright green
        termColor(0xFFDF9E), // 11 bright yellow
        termColor(0x91C8FF), // 12 bright blue
        termColor(0xDCAEF7), // 13 bright magenta
        termColor(0x9BEAE5), // 14 bright cyan
        termColor(0xF7FAFF), // 15 bright white
    ]
}

struct ResolvedMacTerminalTheme {
    let preset: MacTerminalThemePreset
    let requestedPreset: MacTerminalThemePreset
    let isDark: Bool
    let isTranslucent: Bool
    let backgroundOpacity: CGFloat
    let surfaceAppearance: NSAppearance?
    let windowAppearance: NSAppearance?
    let backgroundBase: NSColor
    let foregroundColor: NSColor
    let caretColor: NSColor
    let footerTint: NSColor
    let dividerColor: NSColor
    let composerFill: NSColor
    let composerBorder: NSColor
    let composerPlaceholder: NSColor
    let ansi16: [SwiftTerm.Color]

    var effectiveBackgroundColor: NSColor {
        backgroundBase.withAlphaComponent(backgroundOpacity)
    }
}

/// Behind-window frosted liquid glass backdrop for macOS terminal panes.
/// Renders a single uniform tint layer across margins, cell grid, and sub-row gap
/// while `AttachmentTerminalView.suppressLayerBackground` keeps default cells transparent.
@MainActor
final class MacTerminalGlassBackdropView: NSView {
    private let vibrancy = NSVisualEffectView()
    private let tintView = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        vibrancy.blendingMode = .behindWindow
        vibrancy.state = .active
        vibrancy.translatesAutoresizingMaskIntoConstraints = false
        tintView.wantsLayer = true
        tintView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vibrancy)
        addSubview(tintView)
        NSLayoutConstraint.activate([
            vibrancy.topAnchor.constraint(equalTo: topAnchor),
            vibrancy.leadingAnchor.constraint(equalTo: leadingAnchor),
            vibrancy.trailingAnchor.constraint(equalTo: trailingAnchor),
            vibrancy.bottomAnchor.constraint(equalTo: bottomAnchor),
            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ theme: ResolvedMacTerminalTheme) {
        vibrancy.isHidden = !theme.isTranslucent
        vibrancy.appearance = theme.surfaceAppearance
        vibrancy.material = theme.isDark ? .hudWindow : .underWindowBackground
        vibrancy.state = .active
        tintView.layer?.backgroundColor = theme.isTranslucent
            ? theme.effectiveBackgroundColor.cgColor
            : theme.backgroundBase.cgColor
        layer?.backgroundColor = theme.isTranslucent ? NSColor.clear.cgColor : theme.backgroundBase.cgColor
    }
}

/// Hosts `AttachmentTerminalView` at an exact integer multiple of its cell row height.
/// Eliminating sub-row remainder height ensures SwiftTerm's bottom gap filler draws 0px,
/// preventing double-compositing seams over `MacTerminalGlassBackdropView` while keeping
/// AppKit's native `_NSViewBackingLayer` text rendering untouched.
@MainActor
final class TerminalViewportHostView: NSView {
    let terminal: AttachmentTerminalView

    init(terminal: AttachmentTerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        terminal.translatesAutoresizingMaskIntoConstraints = true
        terminal.autoresizingMask = []
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = bounds.width
        let availableHeight = bounds.height
        guard width > 0, availableHeight > 0 else { return }
        let cellHeight = terminal.measuredCellHeight()
        let snappedHeight: CGFloat
        if cellHeight > 0 {
            let rows = max(1, floor(availableHeight / cellHeight))
            snappedHeight = min(availableHeight, rows * cellHeight)
        } else {
            snappedHeight = availableHeight
        }
        let targetFrame = NSRect(
            x: 0,
            y: availableHeight - snappedHeight,
            width: width,
            height: snappedHeight
        )
        if terminal.frame != targetFrame {
            terminal.frame = targetFrame
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(terminal)
        super.mouseDown(with: event)
    }
}

/// Native AppKit menu builder for in-place terminal theme & liquid glass switching.
@MainActor
final class MacTerminalThemeMenuHandler: NSObject {
    static let shared = MacTerminalThemeMenuHandler()

    func makeMenu() -> NSMenu {
        let current = MacTerminalAppearanceSettings.load()
        let menu = NSMenu(title: "终端主题")

        for preset in MacTerminalThemePreset.allCases {
            let item = NSMenuItem(title: preset.label, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = current.preset == preset ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let glassItem = NSMenuItem(title: "液态半透明玻璃", action: #selector(toggleTranslucent(_:)), keyEquivalent: "")
        glassItem.target = self
        glassItem.state = current.translucent ? .on : .off
        menu.addItem(glassItem)

        if current.translucent {
            for level in MacTerminalOpacityLevel.allCases where level != .solid {
                let item = NSMenuItem(title: "  \(level.label)", action: #selector(selectOpacity(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = level.rawValue
                item.state = abs(current.opacity - level.rawValue) < 0.03 ? .on : .off
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = MacTerminalThemePreset(rawValue: raw) else { return }
        var next = MacTerminalAppearanceSettings.load()
        next.preset = preset
        MacTerminalAppearanceSettings.save(next)
    }

    @objc private func toggleTranslucent(_ sender: NSMenuItem) {
        var next = MacTerminalAppearanceSettings.load()
        next.translucent.toggle()
        MacTerminalAppearanceSettings.save(next)
    }

    @objc private func selectOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        var next = MacTerminalAppearanceSettings.load()
        next.translucent = true
        next.opacity = value
        MacTerminalAppearanceSettings.save(next)
    }
}

/// Compact borderless SwiftUI menu button matching Session Navigator's sidebar footer icons.
struct MacTerminalThemeMenuButton: View {
    @AppStorage(MacTerminalAppearanceSettings.presetDefaultsKey)
    private var presetRaw = MacTerminalThemePreset.auto.rawValue
    @AppStorage(MacTerminalAppearanceSettings.translucentDefaultsKey)
    private var translucent = true
    @AppStorage(MacTerminalAppearanceSettings.opacityDefaultsKey)
    private var opacity = MacTerminalOpacityLevel.balanced.rawValue

    var body: some View {
        Menu {
            ForEach(MacTerminalThemePreset.allCases) { preset in
                Button {
                    apply(preset: preset, translucent: translucent, opacity: opacity)
                } label: {
                    if presetRaw == preset.rawValue {
                        Label(preset.label, systemImage: "checkmark")
                    } else {
                        Text(preset.label)
                    }
                }
            }
            Divider()
            Button {
                apply(
                    preset: MacTerminalThemePreset(rawValue: presetRaw) ?? .auto,
                    translucent: !translucent,
                    opacity: opacity
                )
            } label: {
                if translucent {
                    Label("液态半透明玻璃", systemImage: "checkmark")
                } else {
                    Text("液态半透明玻璃")
                }
            }
            if translucent {
                ForEach(MacTerminalOpacityLevel.allCases.filter { $0 != .solid }) { level in
                    Button {
                        apply(
                            preset: MacTerminalThemePreset(rawValue: presetRaw) ?? .auto,
                            translucent: true,
                            opacity: level.rawValue
                        )
                    } label: {
                        if abs(opacity - level.rawValue) < 0.03 {
                            Label(level.label, systemImage: "checkmark")
                        } else {
                            Text(level.label)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "paintbrush")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换终端主题与液态半透明效果")
        .accessibilityLabel("切换终端主题")
    }

    private func apply(preset: MacTerminalThemePreset, translucent: Bool, opacity: Double) {
        let next = MacTerminalAppearanceSettings(preset: preset, translucent: translucent, opacity: opacity)
        MacTerminalAppearanceSettings.save(next)
    }
}
