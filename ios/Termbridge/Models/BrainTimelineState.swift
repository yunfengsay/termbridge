import Foundation

struct BrainExecutionToolStep: Identifiable, Hashable, Sendable {
  let callID: String
  let name: String
  let phase: String
  let summary: String

  var id: String { callID }
  var isCompleted: Bool { phase == "tool_completed" }
  var isFailed: Bool { phase == "tool_failed" }
}

struct BrainExecutionTrace: Identifiable, Hashable, Sendable {
  static let terminalPhases: Set<String> = ["fork_completed", "fork_failed", "fork_cancelled"]

  let forkID: String
  let requestID: String
  let model: String
  let workflow: String?
  let phase: String
  let startedAtMilliseconds: Double
  let tools: [BrainExecutionToolStep]

  var id: String { forkID }
  var isActive: Bool { !Self.terminalPhases.contains(phase) }
  var isFailed: Bool { phase == "fork_failed" }
  var isCancelled: Bool { phase == "fork_cancelled" }

  var statusLabel: String {
    if isActive { return "执行中" }
    if isFailed { return "失败" }
    if isCancelled { return "已取消" }
    return "已完成"
  }

  static func build(from events: [ExecutionForkEventInfo]) -> [BrainExecutionTrace] {
    Dictionary(grouping: events, by: \.forkID)
      .values
      .compactMap { forkEvents -> BrainExecutionTrace? in
        let ordered = forkEvents.sorted { lhs, rhs in
          if lhs.createdAtMilliseconds != rhs.createdAtMilliseconds {
            return lhs.createdAtMilliseconds < rhs.createdAtMilliseconds
          }
          return lhs.eventID < rhs.eventID
        }
        guard let first = ordered.first, let latest = ordered.last else { return nil }
        var stepOrder: [String] = []
        var latestByCallID: [String: ExecutionForkEventInfo] = [:]
        for event in ordered {
          guard let callID = event.callID, let toolName = event.toolName, !callID.isEmpty, !toolName.isEmpty else {
            continue
          }
          if latestByCallID[callID] == nil { stepOrder.append(callID) }
          latestByCallID[callID] = event
        }
        let tools = stepOrder.compactMap { callID -> BrainExecutionToolStep? in
          guard let event = latestByCallID[callID], let name = event.toolName else { return nil }
          return BrainExecutionToolStep(
            callID: callID,
            name: name,
            phase: event.phase,
            summary: event.summary ?? name
          )
        }
        let terminalPhase = ordered.last(where: { Self.terminalPhases.contains($0.phase) })?.phase
        return BrainExecutionTrace(
          forkID: first.forkID,
          requestID: first.requestID,
          model: ordered.compactMap(\.model).last ?? "deepseek-v4.1-flash",
          workflow: ordered.compactMap(\.workflow).last,
          phase: terminalPhase ?? latest.phase,
          startedAtMilliseconds: first.createdAtMilliseconds,
          tools: tools
        )
      }
      .sorted { lhs, rhs in
        if lhs.startedAtMilliseconds != rhs.startedAtMilliseconds {
          return lhs.startedAtMilliseconds < rhs.startedAtMilliseconds
        }
        return lhs.forkID < rhs.forkID
      }
  }
}

enum BrainTimelineItem: Identifiable, Hashable {
  case message(BrainMessageInfo)
  case task(BrainTaskInfo)
  case toolResult(BrainToolResultInfo)
  case deliverable(BrainDeliverableInfo)
  case execution(BrainExecutionTrace)

  var stableID: String {
    switch self {
    case .message(let value): return "message:\(value.id)"
    case .task(let value): return "task:\(value.taskID)"
    case .toolResult(let value): return "tool:\(value.id)"
    case .deliverable(let value): return "deliverable:\(value.id)"
    case .execution(let value): return "execution:\(value.forkID)"
    }
  }

  var id: String { stableID }

  var sortAtMilliseconds: Double {
    switch self {
    case .message(let value): return value.createdAtMilliseconds
    case .task(let value): return value.createdAtMilliseconds
    case .toolResult(let value): return value.createdAtMilliseconds
    case .deliverable(let value): return value.createdAtMilliseconds
    case .execution(let value): return value.startedAtMilliseconds
    }
  }

  var typeRank: Int {
    switch self {
    case .message: return 0
    case .toolResult: return 1
    case .execution: return 1
    case .deliverable: return 2
    case .task: return 3
    }
  }
}

/// Owns Global Brain timeline snapshot data, transient streaming drafts, and chronological
/// coalescing, aligned with Android `BrainTimelineState` + `BrainTimelineAdapter`.
struct BrainTimelineState: Equatable {
  static let maxCollapsedToolRows = 3

  private(set) var allMessages: [BrainMessageInfo] = []
  private(set) var tasks: [BrainTaskInfo] = []
  private(set) var toolResults: [BrainToolResultInfo] = []
  private(set) var deliverables: [BrainDeliverableInfo] = []
  private(set) var executionEvents: [ExecutionForkEventInfo] = []
  private(set) var history: [BrainConversationSummaryInfo] = []
  private var streamingDrafts: [String: BrainMessageInfo] = [:]

  mutating func applySnapshot(
    messages: [BrainMessageInfo],
    tasks: [BrainTaskInfo],
    toolResults: [BrainToolResultInfo],
    deliverables: [BrainDeliverableInfo],
    executionEvents: [ExecutionForkEventInfo],
    history: [BrainConversationSummaryInfo]
  ) {
    allMessages = messages
    self.tasks = tasks
    self.toolResults = toolResults
    self.deliverables = deliverables
    self.executionEvents = Array(
      executionEvents.sorted { $0.createdAtMilliseconds < $1.createdAtMilliseconds }.suffix(300))
    self.history = history

    let persistedIDs = Set(messages.map(\.id))
    for requestID in Array(streamingDrafts.keys) where persistedIDs.contains("\(requestID)-brain") {
      streamingDrafts.removeValue(forKey: requestID)
    }
    if messages.isEmpty && tasks.isEmpty && executionEvents.isEmpty {
      streamingDrafts.removeAll()
    }
  }

  mutating func applyExecutionEvent(_ event: ExecutionForkEventInfo) {
    executionEvents.removeAll { $0.eventID == event.eventID }
    executionEvents.append(event)
    executionEvents = Array(
      executionEvents.sorted { $0.createdAtMilliseconds < $1.createdAtMilliseconds }.suffix(300))
    if event.phase == "fork_failed" || event.phase == "fork_cancelled" {
      streamingDrafts.removeValue(forKey: event.requestID)
    }
  }

  mutating func applyToolResult(_ result: BrainToolResultInfo) {
    toolResults.removeAll { $0.id == result.id }
    toolResults.append(result)
    toolResults = Array(
      toolResults.sorted { $0.createdAtMilliseconds < $1.createdAtMilliseconds }.suffix(100))
  }

  @discardableResult
  mutating func applyTextDelta(
    requestID: String,
    text: String,
    isFinal: Bool,
    nowMilliseconds: Double = Date().timeIntervalSince1970 * 1_000
  ) -> Bool {
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !requestID.isEmpty, !clean.isEmpty else { return false }
    let messageID = "\(requestID)-brain"
    if allMessages.contains(where: { $0.id == messageID }) {
      streamingDrafts.removeValue(forKey: requestID)
      return false
    }
    let existing = streamingDrafts[requestID]
    let maxPersisted = allMessages.map(\.createdAtMilliseconds).max() ?? 0
    let createdAt = existing?.createdAtMilliseconds ?? max(nowMilliseconds, maxPersisted + 1)
    streamingDrafts[requestID] = BrainMessageInfo(
      id: messageID,
      role: "brain",
      text: clean,
      createdAtMilliseconds: createdAt,
      modality: "text",
      voiceStatus: isFinal ? "completed" : "streaming"
    )
    return true
  }

  mutating func clearStreamingDraft(requestID: String) {
    streamingDrafts.removeValue(forKey: requestID)
  }

  mutating func clearStreamingDrafts() {
    streamingDrafts.removeAll()
  }

  func mergedMessages() -> [BrainMessageInfo] {
    guard !streamingDrafts.isEmpty else { return allMessages }
    let persistedIDs = Set(allMessages.map(\.id))
    let activeDrafts = streamingDrafts.values
      .filter { !persistedIDs.contains($0.id) }
      .sorted { $0.createdAtMilliseconds < $1.createdAtMilliseconds }
    return activeDrafts.isEmpty ? allMessages : allMessages + activeDrafts
  }

  var hasActiveStreamingDraft: Bool {
    streamingDrafts.values.contains { $0.voiceStatus == "streaming" }
  }

  var hasActiveWork: Bool {
    hasActiveStreamingDraft
      || tasks.contains { $0.status == "queued" || $0.status == "dispatched" }
      || BrainExecutionTrace.build(from: executionEvents).contains(where: \.isActive)
  }

  func activeSilentRequestID(pendingRequestID: String?, pendingWorkflow: BrainWorkflow) -> String? {
    if let pendingRequestID, pendingWorkflow == .silent {
      return pendingRequestID
    }
    let grouped = Dictionary(grouping: executionEvents, by: \.requestID)
    let active = grouped.values.filter { events in
      events.contains(where: { $0.workflow == BrainWorkflow.silent.rawValue })
        && !events.contains(where: { BrainExecutionTrace.terminalPhases.contains($0.phase) })
    }
    return active.max { lhs, rhs in
      (lhs.map(\.createdAtMilliseconds).max() ?? 0) < (rhs.map(\.createdAtMilliseconds).max() ?? 0)
    }?.first?.requestID
  }

  func snapshotCompletes(requestID: String) -> Bool {
    allMessages.contains(where: { $0.id == "\(requestID)-brain" })
      || tasks.contains(where: { $0.requestID == requestID })
  }

  func buildTimelineItems() -> [BrainTimelineItem] {
    Self.buildTimelineItems(
      messages: mergedMessages(),
      tasks: tasks,
      toolResults: toolResults,
      deliverables: deliverables,
      executionEvents: executionEvents
    )
  }

  static func buildTimelineItems(
    messages: [BrainMessageInfo],
    tasks: [BrainTaskInfo],
    toolResults: [BrainToolResultInfo],
    deliverables: [BrainDeliverableInfo] = [],
    executionEvents: [ExecutionForkEventInfo] = []
  ) -> [BrainTimelineItem] {
    var items: [BrainTimelineItem] = []
    items.reserveCapacity(messages.count + tasks.count + toolResults.count + deliverables.count + 8)
    for message in messages { items.append(.message(message)) }
    for task in tasks { items.append(.task(task)) }
    for result in toolResults { items.append(.toolResult(result)) }
    for deliverable in deliverables { items.append(.deliverable(deliverable)) }
    for trace in BrainExecutionTrace.build(from: executionEvents) { items.append(.execution(trace)) }

    items.sort { lhs, rhs in
      if lhs.sortAtMilliseconds != rhs.sortAtMilliseconds {
        return lhs.sortAtMilliseconds < rhs.sortAtMilliseconds
      }
      if lhs.typeRank != rhs.typeRank {
        return lhs.typeRank < rhs.typeRank
      }
      return lhs.stableID < rhs.stableID
    }
    return coalesceConsecutiveToolResults(items)
  }

  static func coalesceConsecutiveToolResults(_ items: [BrainTimelineItem]) -> [BrainTimelineItem] {
    guard items.count > 1 else { return items }
    var output: [BrainTimelineItem] = []
    output.reserveCapacity(items.count)
    var run: [BrainToolResultInfo] = []

    func flushRun() {
      guard !run.isEmpty else { return }
      if run.count == 1 {
        output.append(.toolResult(run[0]))
      } else {
        output.append(.toolResult(mergeToolResultRun(run)))
      }
      run.removeAll(keepingCapacity: true)
    }

    for item in items {
      if case .toolResult(let value) = item {
        run.append(value)
      } else {
        flushRun()
        output.append(item)
      }
    }
    flushRun()
    return output
  }

  private struct ToolRowDedupeKey: Hashable {
    let sessionID: String
    let title: String
    let detail: String
    let subtitle: String
    let status: String
  }

  private static func mergeToolResultRun(_ run: [BrainToolResultInfo]) -> BrainToolResultInfo {
    let first = run[0]
    let last = run[run.count - 1]
    var counts: [ToolRowDedupeKey: Int] = [:]
    var latestByKey: [ToolRowDedupeKey: VoiceToolViewItemInfo] = [:]
    var orderedKeys: [ToolRowDedupeKey] = []

    for entry in run {
      for row in entry.view.items {
        let key = ToolRowDedupeKey(
          sessionID: row.sessionID ?? "",
          title: row.title,
          detail: row.detail ?? "",
          subtitle: row.subtitle ?? "",
          status: row.status ?? ""
        )
        counts[key, default: 0] += 1
        orderedKeys.removeAll { $0 == key }
        orderedKeys.append(key)
        latestByKey[key] = row
      }
    }

    let mergedItems: [VoiceToolViewItemInfo] = orderedKeys.compactMap { key in
      guard let row = latestByKey[key] else { return nil }
      let repeatCount = counts[key] ?? 1
      guard repeatCount > 1 else { return row }
      return VoiceToolViewItemInfo(
        id: row.id,
        title: "\(row.title) ×\(repeatCount)",
        subtitle: row.subtitle,
        detail: row.detail,
        status: row.status,
        timestampMilliseconds: row.timestampMilliseconds,
        sessionID: row.sessionID,
        source: row.source
      )
    }

    var distinctTitles: [String] = []
    for entry in run {
      let trimmed = entry.view.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty && !distinctTitles.contains(trimmed) {
        distinctTitles.append(trimmed)
      }
    }

    let mergedTitle: String
    switch distinctTitles.count {
    case 0: mergedTitle = last.view.title
    case 1: mergedTitle = distinctTitles[0]
    case 2: mergedTitle = "\(distinctTitles[0]) · \(distinctTitles[1])"
    default: mergedTitle = "\(distinctTitles[distinctTitles.count - 1]) 等 \(distinctTitles.count) 项"
    }

    return BrainToolResultInfo(
      id: "\(first.id)..\(last.id)",
      requestID: last.requestID,
      callID: last.callID,
      toolName: last.toolName,
      createdAtMilliseconds: last.createdAtMilliseconds,
      view: VoiceToolViewInfo(kind: last.view.kind, title: mergedTitle, items: mergedItems)
    )
  }

  static func visibleToolRows(
    for view: VoiceToolViewInfo,
    expanded: Bool
  ) -> (rows: [VoiceToolViewItemInfo], hiddenCount: Int) {
    guard !expanded, view.items.count > maxCollapsedToolRows else {
      return (view.items, 0)
    }
    let slice: [VoiceToolViewItemInfo]
    if ["agent_list", "completion_list", "task_list"].contains(view.kind) {
      slice = Array(view.items.prefix(maxCollapsedToolRows))
    } else {
      slice = Array(view.items.suffix(maxCollapsedToolRows))
    }
    return (slice, view.items.count - slice.count)
  }

  static func shouldFollowLatestTimelineItem(
    firstRender: Bool,
    wasAtBottom: Bool,
    previousLastID: String?,
    nextLastID: String?
  ) -> Bool {
    firstRender || (wasAtBottom && previousLastID != nextLastID)
  }

  static func reconnectDelaySeconds(attempt: Int) -> Double {
    min(60.0, 3.0 * pow(2.0, Double(min(max(0, attempt), 5))))
  }
}
