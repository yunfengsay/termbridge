import Foundation
import Combine
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Manages the single TermBridge iOS Dynamic Island & Lock Screen Live Activity.
/// Low-power by design: only calls `Activity.update` when session counts, status,
/// headline tip, or completion transitions actually change.
@MainActor
final class AgentLiveActivityManager: ObservableObject {
  static let shared = AgentLiveActivityManager()

  @Published private(set) var mode: AgentLiveActivityMode
  @Published private(set) var isActive = false
  @Published private(set) var systemActivitiesEnabled = true
  @Published private(set) var lastError: String?

  var isEnabled: Bool { mode != .off }

  private var lastProfile: ConnectionSettings?
  private var lastSessions: [SessionInfo] = []
  private var lastSnapshot: AgentLiveActivitySnapshot?
  private var workingStartedAt: Date?

  private init() {
    mode = AgentLiveActivityPreference.mode()
    refreshAuthorizationStatus()
  }

  func refreshAuthorizationStatus() {
    #if canImport(ActivityKit) && os(iOS)
    if #available(iOS 16.2, *) {
      systemActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
      isActive = !Activity<AgentLiveActivityAttributes>.activities.isEmpty
    } else {
      systemActivitiesEnabled = false
      isActive = false
    }
    #else
    systemActivitiesEnabled = false
    isActive = false
    #endif
  }

  func setMode(_ nextMode: AgentLiveActivityMode) {
    mode = nextMode
    AgentLiveActivityPreference.setMode(nextMode)
    lastError = nil
    if nextMode == .off {
      lastSnapshot = nil
      workingStartedAt = nil
      Task { await endAllActivities() }
      return
    }
    refreshAuthorizationStatus()
    if let profile = lastProfile, !lastSessions.isEmpty {
      sync(profile: profile, sessions: lastSessions, newlyCompleted: [], force: true)
    } else {
      Task { await endAllActivities() }
    }
  }

  func setEnabled(_ enabled: Bool) {
    setMode(enabled ? .changesOnly : .off)
  }

  func sync(
    profile: ConnectionSettings,
    sessions: [SessionInfo],
    newlyCompleted: [SessionInfo] = [],
    force: Bool = false
  ) {
    lastProfile = profile
    lastSessions = sessions

    guard mode != .off else {
      Task { await endAllActivities() }
      return
    }

    let hasWorking = sessions.contains(where: \.isWorking)
    if hasWorking {
      if workingStartedAt == nil { workingStartedAt = Date() }
    } else {
      workingStartedAt = nil
    }

    guard let snapshot = AgentLiveActivitySnapshot.build(
      hostName: profile.displayName,
      sessions: sessions,
      newlyCompleted: newlyCompleted,
      mode: mode,
      previousStartedAt: workingStartedAt
    ) else {
      lastSnapshot = nil
      Task { await endAllActivities() }
      return
    }

    let hasNewCompletion = !newlyCompleted.isEmpty
    let isTransientCompletion = snapshot.phase == .completed
      && (mode == .changesOnly || (snapshot.workingCount == 0 && snapshot.attentionCount == 0))

    if !force, !hasNewCompletion, let previous = lastSnapshot,
      previous.isEquivalentContent(to: snapshot)
    {
      return
    }
    lastSnapshot = snapshot

    let hostID = profile.hostID
    let completionAlertTitle = newlyCompleted.first.map { "\($0.primaryTitle) 已完成" }
    let completionAlertBody = snapshot.headlineTip.isEmpty
      ? "\(profile.displayName) · 已完成 \(snapshot.completedCount) 个任务"
      : snapshot.headlineTip
    let autoDismissAt: Date? = isTransientCompletion
      ? Date().addingTimeInterval(2 * 60)
      : nil

    Task { [weak self] in
      await self?.applyActivityUpdate(
        hostID: hostID,
        snapshot: snapshot,
        alertTitle: completionAlertTitle,
        alertBody: completionAlertBody,
        autoDismissAt: autoDismissAt
      )
    }
  }

  func endAll() {
    lastSnapshot = nil
    workingStartedAt = nil
    Task { await endAllActivities() }
  }

  private func applyActivityUpdate(
    hostID: String,
    snapshot: AgentLiveActivitySnapshot,
    alertTitle: String?,
    alertBody: String,
    autoDismissAt: Date?
  ) async {
    #if canImport(ActivityKit) && os(iOS)
    guard #available(iOS 16.2, *) else { return }
    let authInfo = ActivityAuthorizationInfo()
    systemActivitiesEnabled = authInfo.areActivitiesEnabled
    guard authInfo.areActivitiesEnabled else {
      isActive = false
      return
    }

    let content = ActivityContent(
      state: snapshot,
      staleDate: autoDismissAt ?? Date().addingTimeInterval(15 * 60)
    )

    let existing = Activity<AgentLiveActivityAttributes>.activities
    // Keep at most one Live Activity matching the active host; retire stale/duplicate ones.
    var reusable: Activity<AgentLiveActivityAttributes>?
    for activity in existing {
      if activity.attributes.hostID == hostID && reusable == nil {
        reusable = activity
      } else {
        await activity.end(nil, dismissalPolicy: .immediate)
      }
    }

    if let current = reusable {
      if let alertTitle {
        let alert = AlertConfiguration(
          title: LocalizedStringResource(stringLiteral: alertTitle),
          body: LocalizedStringResource(stringLiteral: alertBody),
          sound: .default
        )
        await current.update(content, alertConfiguration: alert)
      } else {
        await current.update(content)
      }
      if let autoDismissAt {
        // Let iOS automatically tear down the completed summary after 3 minutes with zero app CPU.
        await current.end(content, dismissalPolicy: .after(autoDismissAt))
      }
      isActive = !Activity<AgentLiveActivityAttributes>.activities.isEmpty
      lastError = nil
      return
    }

    do {
      let created = try Activity.request(
        attributes: AgentLiveActivityAttributes(hostID: hostID),
        content: content,
        pushType: nil
      )
      if let autoDismissAt {
        await created.end(content, dismissalPolicy: .after(autoDismissAt))
      }
      isActive = !Activity<AgentLiveActivityAttributes>.activities.isEmpty
      lastError = nil
    } catch {
      lastError = error.localizedDescription
      isActive = !Activity<AgentLiveActivityAttributes>.activities.isEmpty
    }
    #endif
  }

  private func endAllActivities() async {
    #if canImport(ActivityKit) && os(iOS)
    guard #available(iOS 16.2, *) else { return }
    for activity in Activity<AgentLiveActivityAttributes>.activities {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
    #endif
    isActive = false
  }
}
