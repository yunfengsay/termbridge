import Combine
import Foundation
import UserNotifications

final class NotificationCoordinator: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
  static let shared = NotificationCoordinator()

  @Published private(set) var pendingRoute: NotificationRoute?

  func configure() {
    UNUserNotificationCenter.current().delegate = self
  }

  func requestAuthorization() {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) {
      _, _ in
    }
  }

  func notifyCompletion(_ session: SessionInfo, profile: ConnectionSettings) {
    let content = UNMutableNotificationContent()
    content.title = "\(session.displayName) 已完成"
    if let preview = session.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
      !preview.isEmpty
    {
      content.body = String(preview.prefix(140))
    } else {
      content.body = "在 \(profile.displayName) 上已完成，点击查看"
    }
    content.sound = .default
    content.threadIdentifier = "termbridge:\(profile.hostID)"

    // One-shot Global worker sessions (`sess-*`) exit upon completion; route directly to Global
    // where their full result is preserved, while live Herdr/PTY sessions open directly into detail.
    let route: NotificationRoute = session.sessionID.hasPrefix("sess-")
      ? .global(hostID: profile.hostID)
      : .session(
        SessionDeepLink(
          hostID: profile.hostID,
          sessionID: session.sessionID,
          displayName: session.displayName,
          source: session.source
        )
      )
    content.userInfo = route.userInfo

    let identifier = "\(profile.hostID):\(session.sessionID):\(Int(session.completedAtMilliseconds ?? 0))"
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
  }

  @MainActor
  func takePendingRoute() -> NotificationRoute? {
    defer { pendingRoute = nil }
    return pendingRoute
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list, .sound])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    DispatchQueue.main.async {
      self.stageRoute(from: userInfo)
      completionHandler()
    }
  }

  @MainActor
  private func stageRoute(from userInfo: [AnyHashable: Any]) {
    guard let route = NotificationRoute(userInfo: userInfo) else { return }
    pendingRoute = route
  }
}
