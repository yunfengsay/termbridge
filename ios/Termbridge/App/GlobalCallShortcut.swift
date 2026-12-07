import AppIntents
import Foundation

struct OpenGlobalCallIntent: AppIntent {
  static var title: LocalizedStringResource = "打开 Global 语音通话"
  static var description = IntentDescription("打开 Termbridge 的 Global 语音通话界面；进入后需手动点击开始通话才会启用麦克风。")
  static var openAppWhenRun = true

  @MainActor
  func perform() async throws -> some IntentResult {
    GlobalCallIntentRoute.request()
    return .result()
  }
}

@MainActor
enum GlobalCallIntentRoute {
  static let notification = Notification.Name("termbridge.open.global-call")
  private static var pending = false

  static func request() {
    pending = true
    NotificationCenter.default.post(name: notification, object: nil)
  }

  static func take() -> Bool {
    defer { pending = false }
    return pending
  }
}

struct TermbridgeShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: OpenGlobalCallIntent(),
      phrases: ["Open Global Call in \(.applicationName)"],
      shortTitle: "Global Call",
      systemImageName: "phone"
    )
  }
}
