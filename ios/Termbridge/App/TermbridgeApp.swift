import SwiftUI
import UIKit

final class TermbridgeAppDelegate: NSObject, UIApplicationDelegate {
  static var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    NotificationCoordinator.shared.configure()
    return true
  }

  func application(
    _ application: UIApplication,
    supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    Self.orientationMask
  }
}

@MainActor
enum AppOrientationController {
  static func requestLandscape() {
    apply(mask: .landscape, target: .landscapeRight)
  }

  static func requestPortraitAndUnlock() {
    apply(mask: .portrait, target: .portrait)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      TermbridgeAppDelegate.orientationMask = .allButUpsideDown
      notifySupportedOrientationsChanged()
    }
  }

  static func unlockAll() {
    TermbridgeAppDelegate.orientationMask = .allButUpsideDown
    notifySupportedOrientationsChanged()
  }

  private static func apply(mask: UIInterfaceOrientationMask, target: UIInterfaceOrientationMask) {
    TermbridgeAppDelegate.orientationMask = mask
    notifySupportedOrientationsChanged()
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
    }
  }

  private static func notifySupportedOrientationsChanged() {
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for window in windowScene.windows {
        var vc = window.rootViewController
        while let current = vc {
          current.setNeedsUpdateOfSupportedInterfaceOrientations()
          vc = current.presentedViewController
        }
      }
    }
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
