import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Terminal theme presets synchronized with macOS Control Center (`MacTerminalThemePreset`).
enum TerminalThemePreset: String, CaseIterable, Identifiable, Sendable {
  case auto
  case frostedLight
  case paperWarm
  case mistDark
  case obsidian

  static let defaultsKey = "terminal.themePreset"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .auto: return "跟随系统"
    case .frostedLight: return "明亮磨砂"
    case .paperWarm: return "纸墨护眼"
    case .mistDark: return "深灰玻璃"
    case .obsidian: return "深邃纯黑"
    }
  }

  var swatchHex: String {
    switch self {
    case .auto: return "#7A8699"
    case .frostedLight: return "#F7F9FC"
    case .paperWarm: return "#F7F3EB"
    case .mistDark: return "#1E222A"
    case .obsidian: return "#101216"
    }
  }

  #if canImport(SwiftUI)
  var preferredColorScheme: ColorScheme? {
    switch self {
    case .auto: return nil
    case .frostedLight, .paperWarm: return .light
    case .mistDark, .obsidian: return .dark
    }
  }

  var accentColor: Color {
    switch self {
    case .auto: return Color.accentColor
    case .frostedLight: return TerminalRGB(hex: 0x1D6BE0).color
    case .paperWarm: return TerminalRGB(hex: 0xA8571F).color
    case .mistDark: return TerminalRGB(hex: 0x6EB4FF).color
    case .obsidian: return TerminalRGB(hex: 0x5ED487).color
    }
  }
  #endif

  static func from(rawValue: String?) -> TerminalThemePreset {
    guard let rawValue, let preset = TerminalThemePreset(rawValue: rawValue) else {
      return .auto
    }
    return preset
  }

  static func load(from defaults: UserDefaults = .standard) -> TerminalThemePreset {
    from(rawValue: defaults.string(forKey: defaultsKey))
  }

  func save(to defaults: UserDefaults = .standard) {
    defaults.set(rawValue, forKey: Self.defaultsKey)
  }

  func resolve(isSystemDark: Bool) -> ResolvedTerminalTheme {
    let effective: TerminalThemePreset = self == .auto
      ? (isSystemDark ? .mistDark : .frostedLight)
      : self
    return ResolvedTerminalTheme.make(preset: effective, requested: self)
  }

  #if canImport(SwiftUI)
  func resolve(for colorScheme: ColorScheme) -> ResolvedTerminalTheme {
    resolve(isSystemDark: colorScheme == .dark)
  }
  #endif
}

struct TerminalRGB: Equatable, Sendable {
  let r: Double
  let g: Double
  let b: Double

  init(hex: UInt32) {
    self.r = Double((hex >> 16) & 0xff) / 255.0
    self.g = Double((hex >> 8) & 0xff) / 255.0
    self.b = Double(hex & 0xff) / 255.0
  }

  var hexString: String {
    let ri = Int((r * 255.0).rounded())
    let gi = Int((g * 255.0).rounded())
    let bi = Int((b * 255.0).rounded())
    return String(format: "#%02X%02X%02X", ri, gi, bi)
  }

  #if canImport(SwiftUI)
  var color: Color { Color(red: r, green: g, blue: b) }
  #endif

  #if canImport(UIKit)
  var uiColor: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1.0) }
  #endif
}

struct ResolvedTerminalTheme: Equatable, Sendable {
  let preset: TerminalThemePreset
  let requested: TerminalThemePreset
  let isDark: Bool
  let background: TerminalRGB
  let foreground: TerminalRGB
  let chrome: TerminalRGB
  let appBackgroundRGB: TerminalRGB
  let appSurfaceRGB: TerminalRGB
  let appChromeRGB: TerminalRGB
  let cursor: TerminalRGB
  let scrollbarHex: String
  let selectionRGBA: String
  let selectionHex: String
  let selectionInactiveHex: String
  let surfaceTintRGBA: String
  let mutedInkHex: String
  let chatSurfaceRGBA: String
  let chatBorderRGBA: String
  let chatUserBubbleRGBA: String
  let chatUserBorderRGBA: String
  let chatCodeBgRGBA: String
  let ansi16Hex: [String]

  /// Calibrated high-contrast ANSI 16-color palette matching macOS Light Mode.
  static let lightAnsiHex: [String] = [
    "#1E232B", "#C92A2A", "#127A48", "#9A5B00",
    "#185ADB", "#862E9C", "#0B7285", "#5A6472",
    "#6B7280", "#E03131", "#1B8E56", "#B86B00",
    "#2563EB", "#9C36B5", "#0E8499", "#111827",
  ]

  /// Calibrated luminous ANSI 16-color palette matching macOS Dark Mode.
  static let darkAnsiHex: [String] = [
    "#2B303B", "#F07178", "#7BD88F", "#F5C97B",
    "#6EB4FF", "#C792EA", "#72D6D1", "#DDE3EC",
    "#7A8699", "#FF8B92", "#9CE5AC", "#FFDF9E",
    "#91C8FF", "#DCAEF7", "#9BEAE5", "#F7FAFF",
  ]

  static func make(preset: TerminalThemePreset, requested: TerminalThemePreset) -> ResolvedTerminalTheme {
    switch preset {
    case .frostedLight, .auto:
      return ResolvedTerminalTheme(
        preset: .frostedLight,
        requested: requested,
        isDark: false,
        background: TerminalRGB(hex: 0xF7F9FC),
        foreground: TerminalRGB(hex: 0x1C212B),
        chrome: TerminalRGB(hex: 0xEEF2F8),
        appBackgroundRGB: TerminalRGB(hex: 0xF5F7FB),
        appSurfaceRGB: TerminalRGB(hex: 0xFFFFFF),
        appChromeRGB: TerminalRGB(hex: 0xEEF2F8),
        cursor: TerminalRGB(hex: 0x1D6BE0),
        scrollbarHex: "#A6B0C2",
        selectionRGBA: "rgba(29, 107, 224, 0.22)",
        selectionHex: "#1D6BE038",
        selectionInactiveHex: "#1D6BE020",
        surfaceTintRGBA: "rgba(20, 28, 42, 0.08)",
        mutedInkHex: "#5A6472",
        chatSurfaceRGBA: "rgba(255, 255, 255, 0.88)",
        chatBorderRGBA: "rgba(15, 23, 42, 0.09)",
        chatUserBubbleRGBA: "rgba(29, 107, 224, 0.11)",
        chatUserBorderRGBA: "rgba(29, 107, 224, 0.20)",
        chatCodeBgRGBA: "rgba(15, 23, 42, 0.055)",
        ansi16Hex: Self.lightAnsiHex
      )
    case .paperWarm:
      return ResolvedTerminalTheme(
        preset: .paperWarm,
        requested: requested,
        isDark: false,
        background: TerminalRGB(hex: 0xF7F3EB),
        foreground: TerminalRGB(hex: 0x25211C),
        chrome: TerminalRGB(hex: 0xEFE9DC),
        appBackgroundRGB: TerminalRGB(hex: 0xF5EFE4),
        appSurfaceRGB: TerminalRGB(hex: 0xFAF6EE),
        appChromeRGB: TerminalRGB(hex: 0xEFE8DA),
        cursor: TerminalRGB(hex: 0xA8571F),
        scrollbarHex: "#B5A894",
        selectionRGBA: "rgba(168, 87, 31, 0.20)",
        selectionHex: "#A8571F33",
        selectionInactiveHex: "#A8571F1D",
        surfaceTintRGBA: "rgba(60, 44, 24, 0.08)",
        mutedInkHex: "#6B5D4D",
        chatSurfaceRGBA: "rgba(250, 246, 238, 0.92)",
        chatBorderRGBA: "rgba(60, 44, 24, 0.11)",
        chatUserBubbleRGBA: "rgba(168, 87, 31, 0.11)",
        chatUserBorderRGBA: "rgba(168, 87, 31, 0.22)",
        chatCodeBgRGBA: "rgba(60, 44, 24, 0.06)",
        ansi16Hex: Self.lightAnsiHex
      )
    case .mistDark:
      return ResolvedTerminalTheme(
        preset: .mistDark,
        requested: requested,
        isDark: true,
        background: TerminalRGB(hex: 0x1E222A),
        foreground: TerminalRGB(hex: 0xE8EDF5),
        chrome: TerminalRGB(hex: 0x232832),
        appBackgroundRGB: TerminalRGB(hex: 0x1B1F27),
        appSurfaceRGB: TerminalRGB(hex: 0x242A35),
        appChromeRGB: TerminalRGB(hex: 0x202530),
        cursor: TerminalRGB(hex: 0x6EB4FF),
        scrollbarHex: "#525C6E",
        selectionRGBA: "rgba(110, 180, 255, 0.30)",
        selectionHex: "#6EB4FF4D",
        selectionInactiveHex: "#6EB4FF2E",
        surfaceTintRGBA: "rgba(255, 255, 255, 0.08)",
        mutedInkHex: "#94A0B4",
        chatSurfaceRGBA: "rgba(36, 42, 53, 0.84)",
        chatBorderRGBA: "rgba(255, 255, 255, 0.10)",
        chatUserBubbleRGBA: "rgba(110, 180, 255, 0.18)",
        chatUserBorderRGBA: "rgba(110, 180, 255, 0.28)",
        chatCodeBgRGBA: "rgba(255, 255, 255, 0.075)",
        ansi16Hex: Self.darkAnsiHex
      )
    case .obsidian:
      return ResolvedTerminalTheme(
        preset: .obsidian,
        requested: requested,
        isDark: true,
        background: TerminalRGB(hex: 0x101216),
        foreground: TerminalRGB(hex: 0xE4E9F1),
        chrome: TerminalRGB(hex: 0x17191F),
        appBackgroundRGB: TerminalRGB(hex: 0x0B0D11),
        appSurfaceRGB: TerminalRGB(hex: 0x14171E),
        appChromeRGB: TerminalRGB(hex: 0x12151B),
        cursor: TerminalRGB(hex: 0x5ED487),
        scrollbarHex: "#444A57",
        selectionRGBA: "rgba(94, 212, 135, 0.28)",
        selectionHex: "#5ED48747",
        selectionInactiveHex: "#5ED48729",
        surfaceTintRGBA: "rgba(255, 255, 255, 0.07)",
        mutedInkHex: "#828A99",
        chatSurfaceRGBA: "rgba(20, 23, 30, 0.90)",
        chatBorderRGBA: "rgba(255, 255, 255, 0.09)",
        chatUserBubbleRGBA: "rgba(94, 212, 135, 0.16)",
        chatUserBorderRGBA: "rgba(94, 212, 135, 0.26)",
        chatCodeBgRGBA: "rgba(255, 255, 255, 0.07)",
        ansi16Hex: Self.darkAnsiHex
      )
    }
  }

  /// JSON dictionary passed to `window.Termbridge.setTheme(...)`.
  func webPayload() -> [String: Any] {
    let xterm: [String: String] = [
      "background": background.hexString,
      "foreground": foreground.hexString,
      "cursor": cursor.hexString,
      "cursorAccent": background.hexString,
      "selectionBackground": selectionHex,
      "selectionInactiveBackground": selectionInactiveHex,
      "black": ansi16Hex[0],
      "red": ansi16Hex[1],
      "green": ansi16Hex[2],
      "yellow": ansi16Hex[3],
      "blue": ansi16Hex[4],
      "magenta": ansi16Hex[5],
      "cyan": ansi16Hex[6],
      "white": ansi16Hex[7],
      "brightBlack": ansi16Hex[8],
      "brightRed": ansi16Hex[9],
      "brightGreen": ansi16Hex[10],
      "brightYellow": ansi16Hex[11],
      "brightBlue": ansi16Hex[12],
      "brightMagenta": ansi16Hex[13],
      "brightCyan": ansi16Hex[14],
      "brightWhite": ansi16Hex[15],
    ]
    return [
      "isDark": isDark,
      "background": background.hexString,
      "foreground": foreground.hexString,
      "scrollbar": scrollbarHex,
      "selection": selectionRGBA,
      "surfaceTint": surfaceTintRGBA,
      "mutedInk": mutedInkHex,
      "xterm": xterm,
    ]
  }

  func jsonString() -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: webPayload()) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Codex-inspired neutral AgentChat palette: respects light/dark & warm paper
  /// while eliminating cold blue-slate user boxes and noisy borders.
  var agentChatBackgroundRGB: TerminalRGB {
    switch preset {
    case .paperWarm: return appBackgroundRGB
    case .frostedLight, .auto: return isDark ? TerminalRGB(hex: 0x171718) : TerminalRGB(hex: 0xFFFFFF)
    case .mistDark: return TerminalRGB(hex: 0x171718)
    case .obsidian: return TerminalRGB(hex: 0x111113)
    }
  }

  /// CSS custom-property dictionary applied directly onto `AgentChatWebView`'s `:root`.
  func agentChatCSSVariables() -> [String: String] {
    let bgHex = agentChatBackgroundRGB.hexString
    switch preset {
    case .paperWarm:
      return [
        "--tb-bg": bgHex,
        "--tb-surface": "#EFE8DA",
        "--tb-surface-hover": "rgba(28, 25, 23, 0.05)",
        "--tb-surface-subtle": "#EFE8DA",
        "--tb-border": "rgba(28, 25, 23, 0.10)",
        "--tb-text": "#1C1917",
        "--tb-muted": "rgba(28, 25, 23, 0.56)",
        "--tb-muted-soft": "rgba(28, 25, 23, 0.40)",
        "--tb-user": "#EAE2D3",
        "--tb-code-bg": "rgba(28, 25, 23, 0.06)",
        "--tb-code-block": "#EFE8DA",
        "--tb-accent": "#1C1917",
        "--tb-link": "#1D5FD6",
      ]
    case .frostedLight, .auto where !isDark:
      return [
        "--tb-bg": bgHex,
        "--tb-surface": "#F7F7F8",
        "--tb-surface-hover": "rgba(0, 0, 0, 0.045)",
        "--tb-surface-subtle": "#F7F7F8",
        "--tb-border": "rgba(0, 0, 0, 0.08)",
        "--tb-text": "#171717",
        "--tb-muted": "rgba(23, 23, 23, 0.56)",
        "--tb-muted-soft": "rgba(23, 23, 23, 0.40)",
        "--tb-user": "#F3F3F3",
        "--tb-code-bg": "rgba(0, 0, 0, 0.05)",
        "--tb-code-block": "#F7F7F8",
        "--tb-accent": "#171717",
        "--tb-link": "#1D5FD6",
      ]
    default:
      return [
        "--tb-bg": bgHex,
        "--tb-surface": "#202022",
        "--tb-surface-hover": "rgba(255, 255, 255, 0.055)",
        "--tb-surface-subtle": "rgba(255, 255, 255, 0.032)",
        "--tb-border": "rgba(255, 255, 255, 0.085)",
        "--tb-text": "#ECECEF",
        "--tb-muted": "rgba(236, 236, 239, 0.52)",
        "--tb-muted-soft": "rgba(236, 236, 239, 0.36)",
        "--tb-user": "#262628",
        "--tb-code-bg": "rgba(255, 255, 255, 0.07)",
        "--tb-code-block": "#1E1E20",
        "--tb-accent": "#ECECEF",
        "--tb-link": "#7AB3FF",
      ]
    }
  }

  func agentChatCSSVariablesJSON() -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: agentChatCSSVariables()) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  #if canImport(SwiftUI)
  var colorScheme: ColorScheme { isDark ? .dark : .light }
  var terminalColor: Color { background.color }
  var chromeColor: Color { chrome.color }
  var appBackground: Color { appBackgroundRGB.color }
  var agentChatBackground: Color { agentChatBackgroundRGB.color }
  var appSurface: Color { appSurfaceRGB.color }
  var appChrome: Color { appChromeRGB.color }
  var appAccent: Color { cursor.color }
  var appDivider: Color {
    isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
  }
  var attentionRowBackground: Color {
    isDark ? Color.red.opacity(0.11) : Color.red.opacity(0.06)
  }
  var primaryInk: Color { foreground.color }
  var iconInk: Color { isDark ? Color.white.opacity(0.74) : foreground.color.opacity(0.68) }
  var composerFill: Color {
    switch preset {
    case .frostedLight, .auto: return Color.white.opacity(0.92)
    case .paperWarm: return Color(red: 0.992, green: 0.984, blue: 0.966)
    case .mistDark: return Color.white.opacity(0.085)
    case .obsidian: return Color.white.opacity(0.09)
    }
  }
  var composerBorder: Color {
    isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.13)
  }
  var keyForeground: Color {
    isDark ? Color.white.opacity(0.88) : foreground.color.opacity(0.86)
  }
  var keyHighlightedForeground: Color {
    isDark ? Color.white.opacity(0.96) : foreground.color
  }
  var keyFill: Color {
    isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.055)
  }
  var keyHighlightedFill: Color {
    isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.11)
  }
  var keyBorder: Color {
    isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.10)
  }
  var keyHighlightedBorder: Color {
    isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
  }
  var toggleActiveFill: Color {
    cursor.color.opacity(isDark ? 0.24 : 0.16)
  }
  var toggleActiveBorder: Color {
    cursor.color.opacity(isDark ? 0.68 : 0.60)
  }
  var toggleActiveForeground: Color {
    cursor.color
  }
  var sendDisabledForeground: Color {
    isDark ? Color.white.opacity(0.38) : foreground.color.opacity(0.34)
  }
  var sendDisabledFill: Color {
    isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
  }
  var statusPillForeground: Color {
    isDark ? Color.white.opacity(0.86) : foreground.color.opacity(0.86)
  }
  var statusPillBorder: Color {
    isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
  }
  #endif

  #if canImport(UIKit)
  var uiBackgroundColor: UIColor { background.uiColor }
  var uiAppBackgroundColor: UIColor { appBackgroundRGB.uiColor }
  var uiAgentChatBackgroundColor: UIColor { agentChatBackgroundRGB.uiColor }
  var uiTextColor: UIColor { foreground.uiColor }
  var uiPlaceholderColor: UIColor {
    foreground.uiColor.withAlphaComponent(isDark ? 0.45 : 0.44)
  }
  var uiTintColor: UIColor { cursor.uiColor }
  var keyboardAppearance: UIKeyboardAppearance { isDark ? .dark : .light }
  #endif
}
