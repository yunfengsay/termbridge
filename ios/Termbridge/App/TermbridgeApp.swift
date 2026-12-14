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
        .onOpenURL { url in
          PendingNavigationStore.shared.stage(.url(url))
        }
    }
  }
}
