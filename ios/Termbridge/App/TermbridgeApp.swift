import SwiftUI
import UIKit

final class TermbridgeAppDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    NotificationCoordinator.shared.configure()
    return true
  }
}

@main
struct TermbridgeApp: App {
  @UIApplicationDelegateAdaptor(TermbridgeAppDelegate.self) private var appDelegate
  @AppStorage(TerminalThemePreset.defaultsKey) private var terminalThemeRaw = TerminalThemePreset.auto.rawValue
  @AppStorage(ThemePreference.defaultsKey) private var legacyThemeRaw = ThemePreference.system.rawValue

  private var activePreset: TerminalThemePreset {
    let preset = TerminalThemePreset.from(rawValue: terminalThemeRaw)
    if preset == .auto {
      switch ThemePreference.from(rawValue: legacyThemeRaw) {
      case .light: return .frostedLight
      case .dark: return .mistDark
      case .system: return .auto
      }
    }
    return preset
  }

  init() {
    _ = SettingsStore.applyDebugEnvironment()
    NotificationCoordinator.shared.configure()
  }

  var body: some Scene {
    WindowGroup {
      SessionListView()
        .preferredColorScheme(activePreset.preferredColorScheme)
        .tint(activePreset == .auto ? Color(uiColor: .systemBlue) : activePreset.accentColor)
        .onOpenURL { url in
          PendingNavigationStore.shared.stage(.url(url))
        }
    }
  }
}
