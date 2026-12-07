import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

/// Appearance mode matching Android `ThemeMode` (System / Light / Dark).
enum ThemePreference: String, CaseIterable, Identifiable, Sendable {
  case system
  case light
  case dark

  static let defaultsKey = "appearance.themePreference"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .system: return "跟随系统"
    case .light: return "浅色"
    case .dark: return "深色"
    }
  }

  static func from(rawValue: String?) -> ThemePreference {
    guard let rawValue, let value = ThemePreference(rawValue: rawValue.lowercased()) else {
      return .system
    }
    return value
  }

  static func load(from defaults: UserDefaults = .standard) -> ThemePreference {
    from(rawValue: defaults.string(forKey: defaultsKey))
  }

  func save(to defaults: UserDefaults = .standard) {
    defaults.set(rawValue, forKey: Self.defaultsKey)
  }

  #if canImport(SwiftUI)
  var colorScheme: ColorScheme? {
    switch self {
    case .system: return nil
    case .light: return .light
    case .dark: return .dark
    }
  }
  #endif
}
