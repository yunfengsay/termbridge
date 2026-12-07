import SwiftUI

@main
struct TermbridgeApp: App {
  @AppStorage(ThemePreference.defaultsKey) private var themeRawValue = ThemePreference.system.rawValue

  init() {
    _ = SettingsStore.applyDebugEnvironment()
    NotificationCoordinator.shared.configure()
  }

  var body: some Scene {
    WindowGroup {
      SessionListView()
        .preferredColorScheme(ThemePreference.from(rawValue: themeRawValue).colorScheme)
        .tint(Color(uiColor: .systemBlue))
    }
  }
}
