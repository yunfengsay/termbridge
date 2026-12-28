import Compression
import Foundation

/// Relay-authored, bounded online topology. Device labels are display hints, not credentials.
struct RelayTopology: Codable, Equatable {
  struct Node: Codable, Equatable, Identifiable {
    enum Role: String, Codable { case relay, host, client }
    let id: String
    let role: Role
    let name: String
    let hostId: String?
    let connections: Int
  }
  struct Edge: Codable, Equatable { let from: String; let to: String }
  let relayId: String
  let selfNodeId: String
  let selectedHostId: String?
  let generatedAt: Int64
  let nodes: [Node]
  let edges: [Edge]
  let truncated: Bool
  var isValid: Bool {
    let ids = Set(nodes.map(\.id))
    return (1...128).contains(nodes.count) && ids.count == nodes.count && ids.contains(selfNodeId)
      && nodes.filter({ $0.role == .relay }).map(\.id) == [relayId]
      && generatedAt >= 0 && (selectedHostId?.count ?? 0) <= 128
      && nodes.allSatisfy { !$0.id.isEmpty && $0.id.count <= 256 && $0.name.count <= 96
        && ($0.hostId?.count ?? 0) <= 128 && (1...1_000_000).contains($0.connections) }
      && edges.count == nodes.count - 1 && Set(edges.map(\.from)).count == edges.count
      && edges.allSatisfy { $0.to == relayId && $0.from != relayId && ids.contains($0.from) }
  }
  static func decode(json: Any) -> RelayTopology? {
    guard JSONSerialization.isValidJSONObject(json),
      let data = try? JSONSerialization.data(withJSONObject: json), data.count <= 262_144,
      let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return nil }
    return value
  }
  static func decode(message: ControlMessage) -> RelayTopology? {
    guard message.type == "relay_topology" else { return nil }
    func json(_ value: MessagePackValue) -> Any {
      switch value {
      case .string(let s): return s
      case .bool(let b): return b
      case .int(let n): return n
      case .uint(let n): return n
      case .double(let n): return n
      case .array(let values): return values.map(json)
      case .map(let values): return values.mapValues(json)
      default: return NSNull()
      }
    }
    return decode(json: message.fields.mapValues(json))
  }
}

/// Native code forwards authenticated encrypted envelopes; the bundled viewer owns the keys.
enum RemoteDesktopProtocol {
  static let subscribe = "desktop_subscribe"
  static let attention = "desktop_attention"
  static let open = "desktop_open"
  static let ready = "desktop_ready"
  static let data = "desktop_data"
  static let closed = "desktop_closed"
  static let maxPacketBase64 = 87408
}

/// Multiplexed TCP proxy tunnel over Control frames for the built-in remote browser.
enum ProxyTunnelProtocol {
  static let type = "proxy_tunnel"
  static let kindOpen = "open"
  static let kindOpened = "opened"
  static let kindData = "data"
  static let kindAck = "ack"
  static let kindClose = "close"
  static let maxChunkBytes = 48 * 1024
  static let ackBatchBytes = 64 * 1024
}

/// Authenticated user confirmation; model tools cannot approve terminal handoffs.
struct BrainCompletionAction: Encodable {
    let t = "brain_completion_action"
    let requestId: String
    let id: String // completion- followed by 32 lowercase hex characters
    let action: Action
    enum Action: String, Encodable { case approve, dismiss }
}

struct BrainCompletionResult: Decodable {
    let requestId: String
    let ok: Bool
    let error: String?
}

// peer_register also carries CLI/Mac App peers (peer.desktop/peer.exec/peer.fs), not iOS
// capabilities. Generic tool envelopes are unchanged; no shell is exposed here.

// Optional brain_send fields. Omitted workflow preserves the legacy text route.
enum BrainWorkflow: String, Codable { case standard, silent }
enum BrainModelTier: String, Codable { case advanced, deep }
enum GlobalBrainBackend: String, CaseIterable, Identifiable, Codable {
  case cloud = "cloud"
  case localAgy = "local_agy"

  static let defaultsKey = "brain.backend"
  static let localModelDefaultsKey = "brain.localModel"

  var id: String { rawValue }
  var title: String {
    switch self {
    case .cloud: return "云端 Brain（默认）"
    case .localAgy: return "本机 Agy（本地 Agent）"
    }
  }

  static func from(rawValue: String?) -> GlobalBrainBackend {
    guard let rawValue, let value = GlobalBrainBackend(rawValue: rawValue) else { return .cloud }
    return value
  }
}

struct LocalBrainModelOption: Identifiable, Hashable, Sendable {
  let id: String
  let label: String

  static let autoFollowMac = LocalBrainModelOption(id: "auto", label: "跟随 Mac 当前模型")
  static let curatedDefaults: [LocalBrainModelOption] = [
    .autoFollowMac,
    LocalBrainModelOption(id: "gemini-4-neon-high", label: "Gemini 4 Neon (High)"),
    LocalBrainModelOption(id: "gemini-4-neon-xhigh", label: "Gemini 4 Neon (XHigh)"),
    LocalBrainModelOption(id: "claude-sonnet-5-5-medium", label: "Claude Sonnet 5.5 (Med)"),
    LocalBrainModelOption(id: "claude-opus-5-5-high", label: "Claude Opus 5.5 (High)"),
    LocalBrainModelOption(id: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen (High)"),
  ]
}

struct LocalBrainCapabilityInfo: Equatable, Sendable {
  let available: Bool
  let engine: String
  let defaultModel: String?
  let models: [LocalBrainModelOption]

  init?(map: [String: MessagePackValue]) {
    guard let engine = map["engine"]?.stringValue?.trimmedNonEmpty else { return nil }
    self.available = map["available"]?.boolValue == true
    self.engine = engine
    self.defaultModel = map["defaultModel"]?.stringValue?.trimmedNonEmpty
    let parsed: [LocalBrainModelOption] = (map["models"]?.arrayValue ?? []).compactMap { entry in
      guard let item = entry.mapValue,
        let id = item["id"]?.stringValue?.trimmedNonEmpty,
        let label = item["label"]?.stringValue?.trimmedNonEmpty
      else { return nil }
      return LocalBrainModelOption(id: id, label: label)
    }
    self.models = parsed
  }
}
enum DictationProtocol {
  static let silentCallCapability = "silentCall"
  static let callWorkflow = "workflow"
  static let callModelTier = "modelTier"
  static let start = "brain_transcribe_start"
  static let cancel = "brain_transcribe_cancel"
  static let result = "brain_transcribe_result"
  static let finished = "finished"
  static let hints = "hints"
}

enum BrainSilentProtocol {
  static let cancel = "brain_cancel"
  static let cancelResult = "brain_cancel_result"
  static let textResult = "brain_text_result"
  static let textDelta = "brain_text_delta"
  static let openSession = "brain_open_session"
}

struct BrainSessionNavigation: Equatable, Identifiable, Sendable {
  let id: String
  let requestID: String
  let sessionID: String
  let name: String
  let source: String

  init?(message: ControlMessage) {
    guard message.type == BrainSilentProtocol.openSession,
      let requestID = message.string("requestId")?.trimmedNonEmpty,
      let sessionID = message.string("sessionId")?.trimmedNonEmpty
    else { return nil }
    self.requestID = requestID
    self.sessionID = sessionID
    self.name = message.string("name")?.trimmedNonEmpty ?? sessionID
    self.source = message.string("source")?.trimmedNonEmpty
      ?? (sessionID.hasPrefix("herdr:") ? "herdr" : sessionID.hasPrefix("rex:") ? "rex" : "pty")
    self.id = "\(requestID):\(sessionID)"
  }
}

/// Optional protocol extension; iOS keeps legacy behavior unless explicitly requested.
enum ClientStreamPolicy {
  static let request = "client_stream_policy"
  static let result = "client_stream_policy_result"
  static func message(background: Bool, notifications: Bool) -> [String: Any] {
    ["t": request, "background": background, "notifications": notifications]
  }
}

enum WatchCompanionMessageType: UInt8 {
  case activitySnapshot = 0x30
  case navigationCue = 0x31
  case dailySnapshot = 0x32
  case workSnapshot = 0x33
  case activityCommand = 0x34
  case phoneAction = 0x35
}

struct WatchCompanionRoute: Equatable, Sendable {
  static let activityVersion = 2
  static let actionVersion = 1
  static let elevationOffsetDecimeters = 100_000

  let hostID: String
  let sessionID: String
}

struct WatchActivitySnapshotPayload: Equatable, Sendable {
  let active: Bool
  let paused: Bool
  let elapsedSeconds: UInt32
  let speedCentiKPH: UInt32
  let distanceMeters: UInt32
  let elevationDecimeters: Int32
  let gpsAccuracyDecimeters: UInt32
  let heartRate: UInt16
  let cadence: UInt16
  let label: String
}

struct WatchWorkSnapshotPayload: Equatable, Sendable {
  let route: WatchCompanionRoute
  let title: String
  let summary: String
  let status: String
  let priority: UInt8
  let updatedAtMilliseconds: UInt64
}

struct WatchActionPayload: Equatable, Sendable {
  let action: String
  let route: WatchCompanionRoute?
}

struct WatchNavigationCuePayload: Equatable, Sendable {
  enum Kind: String, Sendable { case navigation, timer }
  let distanceMeters: UInt32
  let instruction: String
  let kind: Kind
}

struct SessionInfo: Identifiable, Hashable {
  let sessionID: String
  let command: String
  let cols: Int
  let rows: Int
  let createdAtMilliseconds: Double
  let viewers: Int
  let source: String
  let name: String?
  let workspace: String?
  let paneID: String?
  let agent: String?
  let status: String?
  let statusKind: String?
  let progress: Int?
  let statusTitle: String?
  let statusApp: String?
  let cwd: String?
  let completedAtMilliseconds: Double?
  let preview: String?

  var id: String { sessionID }
  var isActive: Bool { viewers > 0 }
  var isHerdr: Bool { source == "herdr" || source == "rex" }
  var isRex: Bool { source == "rex" }
  var isWorking: Bool {
    let normalized = status?.lowercased() ?? ""
    return Self.workingStatuses.contains(normalized)
  }
  var isDone: Bool { status?.lowercased() == "done" }
  var needsAttention: Bool {
    let normalized = status?.lowercased() ?? ""
    return Self.attentionStatuses.contains(normalized)
  }
  var isActiveOrAttention: Bool { needsAttention || isWorking }
  var createdAt: Date { Date(timeIntervalSince1970: createdAtMilliseconds / 1_000) }
  var completedAt: Date? { completedAtMilliseconds.map { Date(timeIntervalSince1970: $0 / 1_000) } }
  var displayName: String { name?.nonEmpty ?? workspace?.nonEmpty ?? agent?.nonEmpty ?? command }

  /// Blocked-state title takeover (OSC 7501): surface the concrete prompt directly as the primary title.
  var blockedActionTitle: String? {
    guard needsAttention else { return nil }
    return statusTitle?.trimmedNonEmpty
  }

  /// Semantic attention tag aligned with macOS 0.3.62 (`审批` / `提问` / `鉴权` / `出错`).
  var blockedKindLabel: String? {
    guard needsAttention else { return nil }
    switch statusKind?.lowercased() {
    case "permission": return "审批"
    case "question": return "提问"
    case "auth": return "鉴权"
    default:
      let normalized = status?.lowercased() ?? ""
      if normalized == "waiting_approval" || normalized == "approval" { return "审批" }
      if normalized == "error" || normalized == "failed" { return "出错" }
      return "等待"
    }
  }

  /// Validated 0...100 progress percentage from OSC 7501 / OSC 9;4.
  var clampedProgress: Int? {
    guard let progress, (0...100).contains(progress) else { return nil }
    return progress
  }

  /// Compact remote Mac/Linux working directory path (`~/...`).
  var compactPath: String? {
    guard let raw = cwd?.trimmedNonEmpty else { return nil }
    for prefix in ["/Users/", "/home/"] {
      if raw.hasPrefix(prefix) {
        let rest = raw.dropFirst(prefix.count)
        if let slash = rest.firstIndex(of: "/") {
          return "~" + rest[slash...]
        }
        return "~"
      }
    }
    return raw
  }

  var primaryTitle: String { blockedActionTitle ?? displayName }

  var statusTag: String {
    if let label = blockedKindLabel { return label }
    switch status?.lowercased() ?? "" {
    case "working", "running", "active": return "工作中"
    case "done": return "已完成"
    case "idle", "unknown": return "空闲"
    case "ready", "": return "就绪"
    default: return (status ?? "").uppercased()
    }
  }

  var secondarySummary: String? {
    let livePreview = preview?.trimmedNonEmpty
    if let blockedTitle = blockedActionTitle {
      if let livePreview, livePreview != blockedTitle {
        return "\(displayName) · \(livePreview)"
      }
      if let path = compactPath {
        return "\(displayName) · \(path)"
      }
      return displayName
    }
    return livePreview ?? statusTitle?.trimmedNonEmpty ?? compactPath
  }

  var statusPriority: Int {
    if needsAttention { return 0 }
    if isWorking { return 1 }
    if isDone { return 2 }
    return 3
  }

  static func prioritized(_ sessions: [SessionInfo]) -> [SessionInfo] {
    sessions.sorted { lhs, rhs in
      if lhs.statusPriority != rhs.statusPriority {
        return lhs.statusPriority < rhs.statusPriority
      }
      let lhsBlank = lhs.workspace?.trimmedNonEmpty == nil
      let rhsBlank = rhs.workspace?.trimmedNonEmpty == nil
      if lhsBlank != rhsBlank { return !lhsBlank }
      let wsCmp = (lhs.workspace ?? "").localizedStandardCompare(rhs.workspace ?? "")
      if wsCmp != .orderedSame { return wsCmp == .orderedAscending }
      if lhs.isHerdr != rhs.isHerdr { return lhs.isHerdr }
      if lhs.createdAtMilliseconds != rhs.createdAtMilliseconds {
        return lhs.createdAtMilliseconds > rhs.createdAtMilliseconds
      }
      return lhs.sessionID.localizedStandardCompare(rhs.sessionID) == .orderedAscending
    }
  }

  private static let attentionStatuses: Set<String> = [
    "waiting", "waiting_approval", "approval", "blocked", "failed", "error",
  ]
  private static let workingStatuses: Set<String> = ["working", "running", "active"]

  init?(map: [String: MessagePackValue]) {
    guard let sessionID = map["sessionId"]?.stringValue else { return nil }
    self.sessionID = sessionID
    command = map["command"]?.stringValue?.nonEmpty ?? sessionID
    cols = map["cols"]?.intValue ?? 80
    rows = map["rows"]?.intValue ?? 24
    createdAtMilliseconds = map["createdAt"]?.doubleValue ?? 0
    viewers = map["viewers"]?.intValue ?? 0
    source = map["source"]?.stringValue ?? "pty"
    name = map["name"]?.stringValue
    workspace = map["workspace"]?.stringValue
    paneID = map["paneId"]?.stringValue
    agent = map["agent"]?.stringValue
    status = map["status"]?.stringValue
    statusKind = map["statusKind"]?.stringValue
    progress = map["progress"]?.intValue
    statusTitle = map["statusTitle"]?.stringValue
    statusApp = map["statusApp"]?.stringValue
    cwd = map["cwd"]?.stringValue
    completedAtMilliseconds = map["completedAt"]?.doubleValue
    preview = map["preview"]?.stringValue
  }

  init(
    sessionID: String, command: String, cols: Int, rows: Int,
    createdAtMilliseconds: Double, viewers: Int, source: String = "pty",
    name: String? = nil, workspace: String? = nil, paneID: String? = nil, agent: String? = nil,
    status: String? = nil, statusKind: String? = nil, progress: Int? = nil,
    statusTitle: String? = nil, statusApp: String? = nil, cwd: String? = nil,
    completedAtMilliseconds: Double? = nil,
    preview: String? = nil
  ) {
    self.sessionID = sessionID
    self.command = command
    self.cols = cols
    self.rows = rows
    self.createdAtMilliseconds = createdAtMilliseconds
    self.viewers = viewers
    self.source = source
    self.name = name
    self.workspace = workspace
    self.paneID = paneID
    self.agent = agent
    self.status = status
    self.statusKind = statusKind
    self.progress = progress
    self.statusTitle = statusTitle
    self.statusApp = statusApp
    self.cwd = cwd
    self.completedAtMilliseconds = completedAtMilliseconds
    self.preview = preview
  }
}

// MARK: - Graphical Agent conversation (agent_chat_*)
//
// A second VIEW of one already-running Agent, never a second Agent. What follows
// decodes what the Host read out of that session's own structured records; iOS
// never parses a terminal screen and never infers a tool outcome from one.
// The native conversation screen consumes this contract through its own subscription.

enum AgentChatProtocol {
  static let list = "agent_chat_list"
  static let listResult = "agent_chat_list_result"
  static let subscribe = "agent_chat_subscribe"
  static let unsubscribe = "agent_chat_unsubscribe"
  static let snapshot = "agent_chat_snapshot"
  static let append = "agent_chat_append"
  static let earlier = "agent_chat_earlier"
  static let earlierResult = "agent_chat_earlier_result"
  static let send = "agent_chat_send"
  static let delivery = "agent_chat_delivery"
  /// A control key for the conversation's own pane.
  ///
  /// The client names a key from the protocol's closed set and the Host decides
  /// the bytes, so nothing a client sends can become an arbitrary escape
  /// sequence or a chat message. Authorized by the live subscription and its
  /// generation; the result echoes both back. Not yet surfaced in the iOS shell.
  static let key = "agent_chat_key"
  static let keyResult = "agent_chat_key_result"
  /// Carried on subscribe, earlier and every answer to them. The client owns this
  /// counter; the Host echoes it unchanged, so an event produced for a conversation
  /// view the user has left is discarded instead of applied.
  static let generation = "generation"
}

/// One page of older history. `generation` must match the live subscription.
struct AgentChatEarlierPage: Equatable, Sendable {
  let requestID: String
  let conversationID: String
  let generation: Int
  let messages: [AgentChatMessage]
  let cursor: Int?
  let atHead: Bool
  let error: String?

  init?(map: [String: MessagePackValue]) {
    guard let requestID = map["requestId"]?.stringValue,
          let conversationID = map["conversationId"]?.stringValue,
          let generation = map["generation"]?.intValue else { return nil }
    self.requestID = requestID
    self.conversationID = conversationID
    self.generation = generation
    messages = (map["messages"]?.arrayValue ?? []).compactMap {
      $0.mapValue.flatMap(AgentChatMessage.init(map:))
    }
    cursor = map["cursor"]?.intValue
    atHead = map["atHead"]?.boolValue ?? false
    error = map["error"]?.stringValue
  }
}

/// What the bound adapter can really do. A false flag disables its control.
struct AgentChatCapabilities: Equatable, Sendable {
  let history: Bool
  let send: Bool
  let stop: Bool
  let attachments: Bool
  let fileAttachments: Bool
  let approvals: Bool
  let questions: Bool
  let terminal: Bool
  let degraded: String?

  init(map: [String: MessagePackValue]?) {
    history = map?["history"]?.boolValue ?? false
    send = map?["send"]?.boolValue ?? false
    stop = map?["stop"]?.boolValue ?? false
    attachments = map?["attachments"]?.boolValue ?? false
    fileAttachments = map?["fileAttachments"]?.boolValue ?? false
    approvals = map?["approvals"]?.boolValue ?? false
    questions = map?["questions"]?.boolValue ?? false
    terminal = map?["terminal"]?.boolValue ?? true
    degraded = map?["degraded"]?.stringValue
  }
}

/// One block of a message. An unknown block type is dropped, never guessed at.
enum AgentChatBlock: Equatable, Sendable {
  case text(String)
  case toolCall(name: String, input: String, callID: String?, truncated: Bool)
  case toolResult(output: String, isError: Bool, callID: String?, truncated: Bool)
  case imageRef(url: String?, name: String?, alt: String?)

  init?(map: [String: MessagePackValue]) {
    switch map["type"]?.stringValue {
    case "text":
      guard let text = map["text"]?.stringValue else { return nil }
      self = .text(text)
    case "tool-call":
      guard let name = map["name"]?.stringValue else { return nil }
      self = .toolCall(
        name: name,
        input: map["input"]?.stringValue ?? "",
        callID: map["callId"]?.stringValue,
        truncated: map["truncated"]?.boolValue ?? false)
    case "tool-result":
      self = .toolResult(
        output: map["output"]?.stringValue ?? "",
        isError: map["isError"]?.boolValue ?? false,
        callID: map["callId"]?.stringValue,
        truncated: map["truncated"]?.boolValue ?? false)
    case "image-ref":
      self = .imageRef(
        url: map["url"]?.stringValue,
        name: map["name"]?.stringValue,
        alt: map["alt"]?.stringValue)
    default:
      return nil
    }
  }
}

struct AgentChatMessage: Identifiable, Equatable, Sendable {
  let id: String
  let role: String
  let blocks: [AgentChatBlock]
  let timestampMilliseconds: Double?
  let source: String
  let seq: Int
  let turnID: String?

  var timestamp: Date? { timestampMilliseconds.map { Date(timeIntervalSince1970: $0 / 1_000) } }

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue else { return nil }
    self.id = id
    role = map["role"]?.stringValue ?? "assistant"
    blocks = (map["blocks"]?.arrayValue ?? []).compactMap {
      $0.mapValue.flatMap(AgentChatBlock.init(map:))
    }
    timestampMilliseconds = map["timestamp"]?.doubleValue
    source = map["source"]?.stringValue ?? "transcript"
    seq = map["seq"]?.intValue ?? 0
    turnID = map["turnId"]?.stringValue
  }
}

/// One row of agent_chat_list_result. `chat` false means offer the terminal.
struct AgentChatConversation: Identifiable, Equatable, Sendable {
  let conversationID: String
  let paneID: String
  let provider: String?
  let title: String?
  let workspace: String?
  let status: String
  let chat: Bool
  let reason: String?

  var id: String { conversationID }

  init?(map: [String: MessagePackValue]) {
    guard let conversationID = map["conversationId"]?.stringValue else { return nil }
    self.conversationID = conversationID
    paneID = map["paneId"]?.stringValue ?? ""
    provider = map["provider"]?.stringValue
    title = map["title"]?.stringValue
    workspace = map["workspace"]?.stringValue
    status = map["status"]?.stringValue ?? "unknown"
    chat = map["chat"]?.boolValue ?? false
    reason = map["reason"]?.stringValue
  }
}

/// Send receipts. `delivered` means the Agent's input channel took the bytes;
/// only `observed` means the Agent's own record contains the prompt.
/// `uncertain` is an unknown write outcome — the client must not resend it.
enum AgentChatDeliveryState: String, Sendable {
  case accepted, delivered, observed, uncertain, failed

  /// Only an outright rejection is safe to send again.
  var mayResend: Bool { self == .failed }
}

struct AgentChatDelivery: Equatable, Sendable {
  let requestID: String
  let conversationID: String
  let generation: Int
  let state: AgentChatDeliveryState
  let atMilliseconds: Double
  let messageID: String?
  let error: String?

  init?(map: [String: MessagePackValue]) {
    guard let requestID = map["requestId"]?.stringValue,
          let conversationID = map["conversationId"]?.stringValue,
          let generation = map["generation"]?.intValue, generation >= 0,
          let rawState = map["state"]?.stringValue,
          let state = AgentChatDeliveryState(rawValue: rawState) else { return nil }
    self.requestID = requestID
    self.conversationID = conversationID
    self.generation = generation
    self.state = state
    atMilliseconds = map["at"]?.doubleValue ?? 0
    messageID = map["messageId"]?.stringValue
    error = map["error"]?.stringValue
  }
}

struct HostInfo: Identifiable, Hashable {
  let hostID: String
  let name: String
  var id: String { hostID }

  init?(map: [String: MessagePackValue]) {
    guard let hostID = map["hostId"]?.stringValue else { return nil }
    self.hostID = hostID
    name = map["name"]?.stringValue?.nonEmpty ?? hostID
  }

  init(hostID: String, name: String) { self.hostID = hostID; self.name = name }
}

struct ReviewLineInfo: Hashable {
  let kind: String
  let oldLine: Int?
  let newLine: Int?
  let text: String

  init?(map: [String: MessagePackValue]) {
    guard let kind = map["kind"]?.stringValue,
      ["context", "add", "delete"].contains(kind),
      let text = map["text"]?.stringValue else { return nil }
    self.kind = kind
    oldLine = map["oldLine"]?.intValue
    newLine = map["newLine"]?.intValue
    self.text = String(text.prefix(1_000))
  }
}

struct ReviewHunkInfo: Hashable {
  let header: String
  let oldStart: Int
  let oldLines: Int
  let newStart: Int
  let newLines: Int
  let lines: [ReviewLineInfo]

  init?(map: [String: MessagePackValue]) {
    guard let header = map["header"]?.stringValue else { return nil }
    self.header = String(header.prefix(500))
    oldStart = max(0, map["oldStart"]?.intValue ?? 0)
    oldLines = max(0, map["oldLines"]?.intValue ?? 0)
    newStart = max(0, map["newStart"]?.intValue ?? 0)
    newLines = max(0, map["newLines"]?.intValue ?? 0)
    lines = map["lines"]?.arrayValue?.prefix(20_000).compactMap { value in
      value.mapValue.flatMap(ReviewLineInfo.init(map:))
    } ?? []
  }
}

struct ReviewFileInfo: Hashable {
  let path: String
  let oldPath: String?
  let status: String
  let additions: Int
  let deletions: Int
  let binary: Bool
  let truncated: Bool
  /// An environment file, key or credential: listed, its contents withheld by the Host.
  let isPrivate: Bool
  let hunks: [ReviewHunkInfo]

  init?(map: [String: MessagePackValue]) {
    guard let path = map["path"]?.stringValue?.bounded(1_024),
      let status = map["status"]?.stringValue,
      ["added", "deleted", "modified", "renamed", "untracked", "unchanged"].contains(status)
    else { return nil }
    self.path = path
    oldPath = map["oldPath"]?.stringValue?.bounded(1_024)
    self.status = status
    additions = max(0, map["additions"]?.intValue ?? 0)
    deletions = max(0, map["deletions"]?.intValue ?? 0)
    binary = map["binary"]?.boolValue ?? false
    truncated = map["truncated"]?.boolValue ?? false
    isPrivate = map["private"]?.boolValue ?? false
    hunks = map["hunks"]?.arrayValue?.prefix(800).compactMap { value in
      value.mapValue.flatMap(ReviewHunkInfo.init(map:))
    } ?? []
  }
}

struct ReviewSnapshotInfo: Hashable {
  let repository: String
  let repositoryPath: String
  let branch: String
  let detached: Bool
  let mode: String
  let baseBranch: String?
  let dirty: Bool
  let canSwitchBranch: Bool
  let branches: [String]
  let files: [ReviewFileInfo]
  let changedFileCount: Int
  let additions: Int
  let deletions: Int
  let truncated: Bool

  init?(map: [String: MessagePackValue]) {
    guard let repository = map["repository"]?.stringValue?.bounded(256),
      let repositoryPath = map["repositoryPath"]?.stringValue?.bounded(2_048),
      let branch = map["branch"]?.stringValue?.bounded(256),
      let mode = map["mode"]?.stringValue,
      ["working", "branch", "files"].contains(mode)
    else { return nil }
    self.repository = repository
    self.repositoryPath = repositoryPath
    self.branch = branch
    detached = map["detached"]?.boolValue ?? false
    self.mode = mode
    baseBranch = map["baseBranch"]?.stringValue?.bounded(256)
    dirty = map["dirty"]?.boolValue ?? false
    canSwitchBranch = map["canSwitchBranch"]?.boolValue ?? false
    branches = map["branches"]?.arrayValue?.prefix(100).compactMap { $0.stringValue?.bounded(256) } ?? []
    let fileLimit = mode == "files" ? 20_000 : 80
    files = map["files"]?.arrayValue?.prefix(fileLimit).compactMap { value in
      value.mapValue.flatMap(ReviewFileInfo.init(map:))
    } ?? []
    changedFileCount = max(0, map["changedFileCount"]?.intValue ?? files.count)
    additions = max(0, map["additions"]?.intValue ?? 0)
    deletions = max(0, map["deletions"]?.intValue ?? 0)
    truncated = map["truncated"]?.boolValue ?? false
  }
}

enum ReviewProtocol {
  static let repositories = "review_repositories"
  static let repositoriesResult = "review_repositories_result"
  /// `revision` for `session_file_read`: the committed file instead of the working copy.
  static let headRevision = "HEAD"
}

/// One repository a conversation is associated with, from `review_repositories_result`:
/// the session's own (`current`), or one holding a file its Agent changed according to
/// the Agent's own record (`touched`, repository-relative). `files` are the repository's
/// current uncommitted changes, listed without hunks.
struct ReviewRepositoryInfo: Hashable, Identifiable {
  let repository: String
  let repositoryPath: String
  let branch: String
  let detached: Bool
  let current: Bool
  let files: [ReviewFileInfo]
  let changedFileCount: Int
  let additions: Int
  let deletions: Int
  let truncated: Bool
  let touched: [String]
  let touchedTruncated: Bool
  let error: String?
  var id: String { repositoryPath }

  init?(map: [String: MessagePackValue]) {
    guard let repository = map["repository"]?.stringValue?.bounded(256),
      let repositoryPath = map["repositoryPath"]?.stringValue?.bounded(2_048),
      let branch = map["branch"]?.stringValue?.bounded(256)
    else { return nil }
    self.repository = repository
    self.repositoryPath = repositoryPath
    self.branch = branch
    detached = map["detached"]?.boolValue ?? false
    current = map["current"]?.boolValue ?? false
    files = map["files"]?.arrayValue?.prefix(200).compactMap { value in
      value.mapValue.flatMap(ReviewFileInfo.init(map:))
    } ?? []
    changedFileCount = max(0, map["changedFileCount"]?.intValue ?? files.count)
    additions = max(0, map["additions"]?.intValue ?? 0)
    deletions = max(0, map["deletions"]?.intValue ?? 0)
    truncated = map["truncated"]?.boolValue ?? false
    touched = map["touched"]?.arrayValue?.prefix(500).compactMap { value in
      value.stringValue.flatMap { $0.isEmpty || $0.utf8.count > 1_024 ? nil : $0 }
    } ?? []
    touchedTruncated = map["touchedTruncated"]?.boolValue ?? false
    error = map["error"]?.stringValue?.bounded(1_000)
  }

  /// Every valid repository in a `review_repositories_result`, current first as sent.
  static func list(_ fields: [String: MessagePackValue]) -> [ReviewRepositoryInfo] {
    fields["repositories"]?.arrayValue?.prefix(12).compactMap { value in
      value.mapValue.flatMap(ReviewRepositoryInfo.init(map:))
    } ?? []
  }
}

// Memberwise construction for tests and previews. Declaring `init?(map:)` above
// suppresses the implicit memberwise initializer; the wire decoder stays the only
// path that validates Host input.
extension ReviewRepositoryInfo {
  init(
    repository: String, repositoryPath: String, branch: String, detached: Bool = false, current: Bool,
    files: [ReviewFileInfo], changedFileCount: Int, additions: Int, deletions: Int, truncated: Bool = false,
    touched: [String] = [], touchedTruncated: Bool = false, error: String? = nil
  ) {
    self.repository = repository
    self.repositoryPath = repositoryPath
    self.branch = branch
    self.detached = detached
    self.current = current
    self.files = files
    self.changedFileCount = changedFileCount
    self.additions = additions
    self.deletions = deletions
    self.truncated = truncated
    self.touched = touched
    self.touchedTruncated = touchedTruncated
    self.error = error
  }
}

extension ReviewLineInfo {
  init(kind: String, oldLine: Int? = nil, newLine: Int? = nil, text: String) {
    self.kind = kind
    self.oldLine = oldLine
    self.newLine = newLine
    self.text = text
  }
}

extension ReviewHunkInfo {
  init(
    header: String, oldStart: Int = 0, oldLines: Int = 0, newStart: Int = 0, newLines: Int = 0,
    lines: [ReviewLineInfo] = []
  ) {
    self.header = header
    self.oldStart = oldStart
    self.oldLines = oldLines
    self.newStart = newStart
    self.newLines = newLines
    self.lines = lines
  }
}

extension ReviewFileInfo {
  init(
    path: String, oldPath: String? = nil, status: String = "modified", additions: Int = 0,
    deletions: Int = 0, binary: Bool = false, truncated: Bool = false, isPrivate: Bool = false,
    hunks: [ReviewHunkInfo] = []
  ) {
    self.path = path
    self.oldPath = oldPath
    self.status = status
    self.additions = additions
    self.deletions = deletions
    self.binary = binary
    self.truncated = truncated
    self.isPrivate = isPrivate
    self.hunks = hunks
  }
}

extension ReviewSnapshotInfo {
  init(
    repository: String, repositoryPath: String, branch: String, detached: Bool = false,
    mode: String = "working", baseBranch: String? = nil, dirty: Bool = false,
    canSwitchBranch: Bool = false, branches: [String] = [], files: [ReviewFileInfo] = [],
    changedFileCount: Int = 0, additions: Int = 0, deletions: Int = 0, truncated: Bool = false
  ) {
    self.repository = repository
    self.repositoryPath = repositoryPath
    self.branch = branch
    self.detached = detached
    self.mode = mode
    self.baseBranch = baseBranch
    self.dirty = dirty
    self.canSwitchBranch = canSwitchBranch
    self.branches = branches
    self.files = files
    self.changedFileCount = changedFileCount
    self.additions = additions
    self.deletions = deletions
    self.truncated = truncated
  }
}

struct BrainMessageInfo: Identifiable, Hashable {
  // `systemReminders` is separate model-context history, not a chat row.
  // Android publishes brain_voice_presentation {requestId, presentation: foreground|overlay}.
  // phone_action screen.capture requires an Android Peer; iOS does not capture implicitly.
  let id: String
  let role: String
  let text: String
  let createdAtMilliseconds: Double
  let taskID: String?
  let modality: String?
  let voiceStatus: String?

  init(
    id: String,
    role: String,
    text: String,
    createdAtMilliseconds: Double,
    taskID: String? = nil,
    modality: String? = nil,
    voiceStatus: String? = nil
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.createdAtMilliseconds = createdAtMilliseconds
    self.taskID = taskID
    self.modality = modality
    self.voiceStatus = voiceStatus
  }

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue, let role = map["role"]?.stringValue,
      let text = map["text"]?.stringValue else { return nil }
    self.id = id
    self.role = role
    self.text = text
    createdAtMilliseconds = map["createdAt"]?.doubleValue ?? 0
    taskID = map["taskId"]?.stringValue
    modality = map["modality"]?.stringValue
    voiceStatus = map["voiceStatus"]?.stringValue
  }
}

struct BrainTaskInfo: Identifiable, Hashable {
  let taskID: String
  let requestID: String
  let text: String
  let agent: String
  let status: String
  let createdAtMilliseconds: Double
  let updatedAtMilliseconds: Double
  let sessionID: String?
  let error: String?

  var id: String { taskID }
  var updatedAt: Date { Date(timeIntervalSince1970: updatedAtMilliseconds / 1_000) }

  init?(map: [String: MessagePackValue]) {
    guard let taskID = map["taskId"]?.stringValue,
      let requestID = map["requestId"]?.stringValue,
      let text = map["text"]?.stringValue,
      let agent = map["agent"]?.stringValue,
      let status = map["status"]?.stringValue else { return nil }
    self.taskID = taskID
    self.requestID = requestID
    self.text = text
    self.agent = agent
    self.status = status
    createdAtMilliseconds = map["createdAt"]?.doubleValue ?? 0
    updatedAtMilliseconds = map["updatedAt"]?.doubleValue ?? 0
    sessionID = map["sessionId"]?.stringValue
    error = map["error"]?.stringValue
  }
}

struct AgentDescriptorInfo: Identifiable, Hashable {
  let agentID: String
  let name: String
  let runtime: String
  let purpose: String
  let capabilities: [String]
  let defaultWorkspace: String?

  var id: String { agentID }

  init?(map: [String: MessagePackValue]) {
    guard let agentID = map["agentId"]?.stringValue?.bounded(128),
      let name = map["name"]?.stringValue?.bounded(160),
      let runtime = map["runtime"]?.stringValue,
      ["codex", "claude", "shell", "custom"].contains(runtime),
      let purpose = map["purpose"]?.stringValue?.bounded(500)
    else { return nil }
    self.agentID = agentID
    self.name = name
    self.runtime = runtime
    self.purpose = purpose
    capabilities = Array((map["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []).prefix(8))
    defaultWorkspace = map["defaultWorkspace"]?.stringValue?.bounded(1_024)
  }
}

struct BrainRouteDecisionInfo: Identifiable, Hashable {
  let id: String
  let requestID: String
  let action: String
  let outcome: String
  let createdAtMilliseconds: Double
  let targetAgentID: String?
  let targetSessionID: String?
  let reason: String?
  let confidence: Double?

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue?.bounded(128),
      let requestID = map["requestId"]?.stringValue?.bounded(128),
      let action = map["action"]?.stringValue,
      ["answer", "continue_agent", "dispatch_agent"].contains(action),
      let outcome = map["outcome"]?.stringValue,
      ["accepted", "rejected"].contains(outcome)
    else { return nil }
    self.id = id
    self.requestID = requestID
    self.action = action
    self.outcome = outcome
    createdAtMilliseconds = max(0, map["createdAt"]?.doubleValue ?? 0)
    targetAgentID = map["targetAgentId"]?.stringValue?.bounded(128)
    targetSessionID = map["targetSessionId"]?.stringValue?.bounded(256)
    reason = map["reason"]?.stringValue?.bounded(500)
    let rawConfidence = map["confidence"]?.doubleValue
    confidence = rawConfidence.flatMap { (0...1).contains($0) ? $0 : nil }
  }
}

struct BrainRunEventInfo: Identifiable, Hashable {
  let eventID: String
  let runID: String
  let requestID: String
  let type: String
  let createdAtMilliseconds: Double
  let agentID: String
  let sessionID: String?
  let summary: String?

  var id: String { eventID }

  init?(map: [String: MessagePackValue]) {
    guard let eventID = map["eventId"]?.stringValue?.bounded(160),
      let runID = map["runId"]?.stringValue?.bounded(128),
      let requestID = map["requestId"]?.stringValue?.bounded(128),
      let type = map["type"]?.stringValue,
      ["queued", "dispatched", "completed", "failed"].contains(type),
      let agentID = map["agentId"]?.stringValue?.bounded(128)
    else { return nil }
    self.eventID = eventID
    self.runID = runID
    self.requestID = requestID
    self.type = type
    createdAtMilliseconds = max(0, map["createdAt"]?.doubleValue ?? 0)
    self.agentID = agentID
    sessionID = map["sessionId"]?.stringValue?.bounded(256)
    summary = map["summary"]?.stringValue?.bounded(1_000)
  }
}

struct BrainToolDescriptorInfo: Identifiable, Hashable {
  let name: String
  let label: String
  let description: String
  let category: String
  let execution: String
  let approval: String

  var id: String { name }

  init?(map: [String: MessagePackValue]) {
    guard let name = map["name"]?.stringValue?.bounded(128),
      let label = map["label"]?.stringValue?.bounded(160),
      let description = map["description"]?.stringValue?.bounded(1_000),
      let category = map["category"]?.stringValue,
      ["context", "web", "files", "device", "agent"].contains(category),
      let execution = map["execution"]?.stringValue,
      ["direct", "worker"].contains(execution),
      let approval = map["approval"]?.stringValue,
      ["none", "device"].contains(approval)
    else { return nil }
    self.name = name; self.label = label; self.description = description
    self.category = category; self.execution = execution; self.approval = approval
  }
}

struct ExecutionForkEventInfo: Identifiable, Hashable {
  let eventID: String
  let forkID: String
  let requestID: String
  let phase: String
  let createdAtMilliseconds: Double
  let model: String?
  let workflow: String?
  let turn: Int?
  let callID: String?
  let toolName: String?
  let summary: String?

  var id: String { eventID }

  init?(map: [String: MessagePackValue]) {
    guard let eventID = map["eventId"]?.stringValue?.bounded(160),
      let forkID = map["forkId"]?.stringValue?.bounded(128),
      let requestID = map["requestId"]?.stringValue?.bounded(128),
      let phase = map["phase"]?.stringValue,
      ["fork_started", "model_started", "model_completed", "tool_started",
       "tool_completed", "tool_failed", "fork_completed", "fork_failed", "fork_cancelled"].contains(phase)
    else { return nil }
    self.eventID = eventID; self.forkID = forkID; self.requestID = requestID; self.phase = phase
    createdAtMilliseconds = max(0, map["createdAt"]?.doubleValue ?? 0)
    model = map["model"]?.stringValue?.bounded(128)
    workflow = map["workflow"]?.stringValue.flatMap { ["standard", "silent"].contains($0) ? $0 : nil }
    turn = map["turn"]?.intValue
    callID = map["callId"]?.stringValue?.bounded(128)
    toolName = map["toolName"]?.stringValue?.bounded(128)
    summary = map["summary"]?.stringValue?.bounded(512)
  }
}

struct BrainDeliverableInfo: Identifiable, Hashable {
  let id: String
  let runID: String
  let kind: String
  let title: String
  let createdAtMilliseconds: Double
  let sessionID: String?
  let url: URL?
  let path: String?

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue?.bounded(160),
      let runID = map["runId"]?.stringValue?.bounded(128),
      let kind = map["kind"]?.stringValue,
      ["preview", "report", "canvas", "diff", "file", "link"].contains(kind),
      let title = map["title"]?.stringValue?.bounded(200)
    else { return nil }
    let url = map["url"]?.stringValue.flatMap(URL.init(string:))
    let safeURL = url?.scheme == "https" ? url : nil
    let path = map["path"]?.stringValue?.bounded(1_024)
    guard safeURL != nil || path != nil else { return nil }
    self.id = id
    self.runID = runID
    self.kind = kind
    self.title = title
    createdAtMilliseconds = max(0, map["createdAt"]?.doubleValue ?? 0)
    sessionID = map["sessionId"]?.stringValue?.bounded(256)
    self.url = safeURL
    self.path = path
  }
}

struct BrainConversationSummaryInfo: Identifiable, Hashable {
  let id: String
  let title: String
  let createdAtMilliseconds: Double
  let updatedAtMilliseconds: Double
  let messageCount: Int

  var updatedAt: Date { Date(timeIntervalSince1970: updatedAtMilliseconds / 1_000) }

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue?.bounded(128),
      let title = map["title"]?.stringValue?.bounded(160)
    else { return nil }
    self.id = id
    self.title = title
    createdAtMilliseconds = max(0, map["createdAt"]?.doubleValue ?? 0)
    updatedAtMilliseconds = max(0, map["updatedAt"]?.doubleValue ?? 0)
    messageCount = max(0, map["messageCount"]?.intValue ?? 0)
  }
}

struct BrainConversationHistoryInfo: Identifiable, Hashable {
  let summary: BrainConversationSummaryInfo
  let messages: [BrainMessageInfo]
  let tasks: [BrainTaskInfo]
  let routeDecisions: [BrainRouteDecisionInfo]
  let runEvents: [BrainRunEventInfo]
  let deliverables: [BrainDeliverableInfo]
  let executionEvents: [ExecutionForkEventInfo]

  var id: String { summary.id }

  init?(map: [String: MessagePackValue]) {
    guard let summary = BrainConversationSummaryInfo(map: map) else { return nil }
    self.summary = summary
    messages = map["messages"]?.arrayValue?.suffix(200).compactMap {
      $0.mapValue.flatMap(BrainMessageInfo.init(map:))
    } ?? []
    tasks = map["tasks"]?.arrayValue?.suffix(100).compactMap {
      $0.mapValue.flatMap(BrainTaskInfo.init(map:))
    } ?? []
    routeDecisions = map["routeDecisions"]?.arrayValue?.suffix(100).compactMap {
      $0.mapValue.flatMap(BrainRouteDecisionInfo.init(map:))
    } ?? []
    runEvents = map["runEvents"]?.arrayValue?.suffix(300).compactMap {
      $0.mapValue.flatMap(BrainRunEventInfo.init(map:))
    } ?? []
    deliverables = map["deliverables"]?.arrayValue?.suffix(100).compactMap {
      $0.mapValue.flatMap(BrainDeliverableInfo.init(map:))
    } ?? []
    executionEvents = map["executionEvents"]?.arrayValue?.suffix(300).compactMap {
      $0.mapValue.flatMap(ExecutionForkEventInfo.init(map:))
    } ?? []
  }
}

struct VoiceToolViewItemInfo: Identifiable, Hashable, Sendable {
  let id: String
  let title: String
  let subtitle: String?
  let detail: String?
  let status: String?
  let timestampMilliseconds: Double?
  let sessionID: String?
  let source: String?

  var isOpenable: Bool { sessionID?.trimmedNonEmpty != nil }

  init(
    id: String,
    title: String,
    subtitle: String? = nil,
    detail: String? = nil,
    status: String? = nil,
    timestampMilliseconds: Double? = nil,
    sessionID: String? = nil,
    source: String? = nil
  ) {
    self.id = id
    self.title = title
    self.subtitle = subtitle
    self.detail = detail
    self.status = status
    self.timestampMilliseconds = timestampMilliseconds
    self.sessionID = sessionID
    self.source = source
  }

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue?.bounded(128),
      let title = map["title"]?.stringValue?.bounded(160)
    else { return nil }
    let rawSource = map["source"]?.stringValue?.bounded(16)
    let validSource = (rawSource == "pty" || rawSource == "herdr" || rawSource == "rex") ? rawSource : nil
    let rawTimestamp = map["timestamp"]?.doubleValue
    self.id = id
    self.title = title
    subtitle = map["subtitle"]?.stringValue?.bounded(256)
    detail = map["detail"]?.stringValue?.bounded(600)
    status = map["status"]?.stringValue?.bounded(64)
    timestampMilliseconds = rawTimestamp.flatMap { $0 >= 0 ? $0 : nil }
    sessionID = map["sessionId"]?.stringValue?.bounded(128)
    source = validSource
  }
}

struct VoiceToolViewInfo: Hashable, Sendable {
  static let supportedKinds: Set<String> = [
    "agent_list", "completion_list", "task_list", "agent", "receipt",
  ]
  let kind: String
  let title: String
  let items: [VoiceToolViewItemInfo]

  init(kind: String, title: String, items: [VoiceToolViewItemInfo]) {
    self.kind = kind
    self.title = title
    self.items = items
  }

  init?(map: [String: MessagePackValue]) {
    guard let kind = map["kind"]?.stringValue?.bounded(32),
      Self.supportedKinds.contains(kind),
      let title = map["title"]?.stringValue?.bounded(160)
    else { return nil }
    self.kind = kind
    self.title = title
    items = Array(
      (map["items"]?.arrayValue ?? []).prefix(8).compactMap {
        $0.mapValue.flatMap(VoiceToolViewItemInfo.init(map:))
      })
  }
}

struct BrainToolResultInfo: Identifiable, Hashable, Sendable {
  let id: String
  let requestID: String
  let callID: String
  let toolName: String
  let createdAtMilliseconds: Double
  let view: VoiceToolViewInfo

  init(
    id: String,
    requestID: String,
    callID: String,
    toolName: String,
    createdAtMilliseconds: Double,
    view: VoiceToolViewInfo
  ) {
    self.id = id
    self.requestID = requestID
    self.callID = callID
    self.toolName = toolName
    self.createdAtMilliseconds = createdAtMilliseconds
    self.view = view
  }

  init?(map: [String: MessagePackValue]) {
    guard let viewMap = map["view"]?.mapValue,
      let view = VoiceToolViewInfo(map: viewMap),
      let id = map["id"]?.stringValue?.bounded(128),
      let requestID = map["requestId"]?.stringValue?.bounded(128),
      let callID = map["callId"]?.stringValue?.bounded(128),
      let toolName = map["toolName"]?.stringValue?.bounded(128),
      let createdAt = map["createdAt"]?.doubleValue, createdAt >= 0
    else { return nil }
    self.id = id
    self.requestID = requestID
    self.callID = callID
    self.toolName = toolName
    createdAtMilliseconds = createdAt
    self.view = view
  }
}

struct BrainImageAssetInfo: Equatable, Codable, Identifiable, Sendable {
  let assetID: String
  let name: String
  let mime: String
  let size: Int
  let sha256: String

  var id: String { assetID }

  var messagePackValue: MessagePackValue {
    .map([
      "assetId": .string(assetID),
      "name": .string(name),
      "mime": .string(mime),
      "size": .int(Int64(size)),
      "sha256": .string(sha256),
    ])
  }
}

struct BrainImageAttachmentInfo: Equatable, Codable, Sendable {
  let actionID: String
  let deviceID: String
  let assets: [BrainImageAssetInfo]

  var messagePackValue: MessagePackValue {
    .map([
      "actionId": .string(actionID),
      "deviceId": .string(deviceID),
      "assets": .array(assets.map(\.messagePackValue)),
    ])
  }
}

extension String {
  fileprivate var nonEmpty: String? { isEmpty ? nil : self }
  fileprivate var trimmedNonEmpty: String? {
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
  fileprivate func bounded(_ maxLength: Int) -> String? {
    guard !isEmpty, count <= maxLength else { return nil }
    return self
  }
}

struct VoiceLearningReceipt {
  let requestId: String
  let revision: Int
  let status: String
  let model: [String: MessagePackValue]?
  let assist: [String: MessagePackValue]?
}

enum VoiceTurnControl: String { case provider, adaptive }
enum VoiceTurnWaitReason: String { case incomplete, unavailable }

// hello.replaceExisting is Host-only. False preserves an existing registration;
// hostInstanceId is a process UUID allowing the same Host to recover its stale socket.
// Omitted policy retains legacy replacement. Clients omit both; generic values preserve them.
struct ControlMessage {
  // A peer_call_result is a receipt, never a phone-side execution request.
  func peerCallResult() -> [String: MessagePackValue]? {
    guard type == "peer_call_result", let id = string("id"), !id.isEmpty, bool("ok") != nil else { return nil }
    return fields
  }
  /// Negotiated on attach_ok; older Hosts cannot scroll compatible snapshots.
  var historyScroll: Bool { bool("historyScroll") == true }
    // session_upload: optional fileName (<=255 chars), with image MIME or
    // application/octet-stream. The generic fields retain this additive wire
    // extension; existing iOS image uploads need no behavioral change.
    // capabilities.fileAttachments is optional; absence means unsupported.
  let fields: [String: MessagePackValue]

  // attach/attach_ok negotiate this flag for desktop terminal streams.
  // Mobile clients leave it unset and retain the mobile presentation contract.
  var nativeTerminal: Bool { bool("nativeTerminal") == true }
  // iOS advertises no UI yet; these additive control frames must be safely readable.
  var supportsVoiceLearning: Bool { (int("voiceLearning") ?? 0) >= 1 }
  var voiceTurnWaitReason: VoiceTurnWaitReason? { string("turnWaitReason").flatMap(VoiceTurnWaitReason.init(rawValue:)) }
  func voiceLearningResult() -> VoiceLearningReceipt? {
    guard type == "voice_learning_result", let requestId = string("requestId"),
      let revision = int("revision"), revision >= 0, revision <= 9_007_199_254_740_991,
      let status = string("status"), ["completed", "revoked", "stale", "failed"].contains(status)
    else { return nil }
    let model = fields["model"]?.mapValue
    if let model {
      guard model["schema"]?.intValue == 1, model["mode"]?.stringValue == "shadow",
        let count = model["samples"]?.intValue, (0...500).contains(count),
        model["version"]?.stringValue?.isEmpty == false else { return nil }
      for key in ["addressed", "finished"] {
        guard let weights = model[key]?.arrayValue, weights.count == 7,
          weights.allSatisfy({ value in
            guard let x = value.doubleValue else { return false }
            return x.isFinite && (-4...4).contains(x)
          }) else { return nil }
      }
    }
    let assist = fields["assist"]?.mapValue
    if let assist {
      guard assist["schema"]?.intValue == 2,
        ["context-assist", "off"].contains(assist["mode"]?.stringValue ?? ""),
        let count = assist["examples"]?.intValue, (0...500).contains(count) else { return nil }
    }
    return VoiceLearningReceipt(requestId: requestId, revision: revision, status: status, model: model, assist: assist)
  }

  var type: String { fields["t"]?.stringValue ?? "" }
  func string(_ name: String) -> String? { fields[name]?.stringValue }
  func int(_ name: String) -> Int? { fields[name]?.intValue }
  func bool(_ name: String) -> Bool? { fields[name]?.boolValue }
  func data(_ name: String) -> Data? {
    guard let field = fields[name], case .binary(let value) = field else { return nil }
    return value
  }
  func strings(_ name: String) -> [String] {
    fields[name]?.arrayValue?.compactMap(\.stringValue) ?? []
  }
  func hostNetworkPolicy() -> HostNetworkPolicyInfo? {
    guard type == "network_policy_result",
      let raw = string("policy"), let policy = HostNetworkPolicy(rawValue: raw)
    else { return nil }
    return HostNetworkPolicyInfo(
      policy: policy, changed: bool("changed") ?? false,
      proxyDetected: bool("proxyDetected") ?? false)
  }
  func sessions() -> [SessionInfo] { mappedArray("sessions", SessionInfo.init(map:)) }
  func sessionSearchCorpus() -> [String: String] {
    guard let entries = fields["entries"]?.arrayValue else { return [:] }
    var result: [String: String] = [:]
    result.reserveCapacity(entries.count)
    for item in entries {
      guard let map = item.mapValue,
        let sessionID = map["sessionId"]?.stringValue, !sessionID.isEmpty,
        let content = map["content"]?.stringValue
      else { continue }
      result[sessionID] = content
    }
    return result
  }
  func hosts() -> [HostInfo] { mappedArray("hosts", HostInfo.init(map:)) }
  func brainMessages() -> [BrainMessageInfo] {
    mappedArray("messages", BrainMessageInfo.init(map:))
  }
  func brainTasks() -> [BrainTaskInfo] { mappedArray("tasks", BrainTaskInfo.init(map:)) }
  func brainToolResults() -> [BrainToolResultInfo] {
    Array(mappedArray("toolResults", BrainToolResultInfo.init(map:)).suffix(100))
  }
  func brainVoiceToolResult() -> BrainToolResultInfo? {
    guard type == "brain_voice_tool_result",
      let viewMap = fields["view"]?.mapValue,
      let view = VoiceToolViewInfo(map: viewMap),
      let requestID = string("requestId")?.bounded(128),
      let callID = string("callId")?.bounded(128),
      let toolName = string("toolName")?.bounded(128)
    else { return nil }
    let createdAt = fields["createdAt"]?.doubleValue ?? (Date().timeIntervalSince1970 * 1_000)
    return BrainToolResultInfo(
      id: string("id")?.bounded(128) ?? "\(requestID):\(callID)",
      requestID: requestID,
      callID: callID,
      toolName: toolName,
      createdAtMilliseconds: max(0, createdAt),
      view: view
    )
  }
  var supportsSilentWorkflow: Bool { strings("workflows").contains(BrainWorkflow.silent.rawValue) }
  var supportsDictation: Bool { bool("dictation") == true }
  var supportsSilentCall: Bool { bool(DictationProtocol.silentCallCapability) == true }
  func localBrainCapability() -> LocalBrainCapabilityInfo? {
    fields["localBrain"]?.mapValue.flatMap(LocalBrainCapabilityInfo.init(map:))
  }
  func agentRegistry() -> [AgentDescriptorInfo] {
    mappedArray("agentRegistry", AgentDescriptorInfo.init(map:))
  }
  func brainRouteDecisions() -> [BrainRouteDecisionInfo] {
    mappedArray("routeDecisions", BrainRouteDecisionInfo.init(map:))
  }
  func brainRunEvents() -> [BrainRunEventInfo] {
    mappedArray("runEvents", BrainRunEventInfo.init(map:))
  }
  func brainDeliverables() -> [BrainDeliverableInfo] {
    mappedArray("deliverables", BrainDeliverableInfo.init(map:))
  }
  func brainToolCatalog() -> [BrainToolDescriptorInfo] {
    Array(mappedArray("toolCatalog", BrainToolDescriptorInfo.init(map:)).prefix(32))
  }
  func brainExecutionEvents() -> [ExecutionForkEventInfo] {
    Array(mappedArray("executionEvents", ExecutionForkEventInfo.init(map:)).suffix(300))
  }
  func brainExecutionEvent() -> ExecutionForkEventInfo? {
    fields["event"]?.mapValue.flatMap(ExecutionForkEventInfo.init(map:))
  }
  func brainHistory() -> [BrainConversationSummaryInfo] {
    mappedArray("history", BrainConversationSummaryInfo.init(map:))
  }
  func brainHistoryConversation() -> BrainConversationHistoryInfo? {
    fields["conversation"]?.mapValue.flatMap(BrainConversationHistoryInfo.init(map:))
  }
  func reviewSnapshot() -> ReviewSnapshotInfo? {
    fields["snapshot"]?.mapValue.flatMap(ReviewSnapshotInfo.init(map:))
  }

  private func mappedArray<T>(
    _ name: String, _ transform: ([String: MessagePackValue]) -> T?
  ) -> [T] {
    fields[name]?.arrayValue?.compactMap { value in
      guard let map = value.mapValue else { return nil }
      return transform(map)
    } ?? []
  }
}

enum HostNetworkPolicy: String, Equatable {
  case system
  case direct
}

struct HostNetworkPolicyInfo: Equatable {
  let policy: HostNetworkPolicy
  let changed: Bool
  let proxyDetected: Bool
}

/// Decodes RFC 1952 gzip payloads using Apple's native Compression framework with strict output bounds.
enum GzipCodec {
  static func decompress(_ gzipData: Data, expectedLength: Int? = nil, maxLength: Int) -> Data? {
    let bytes = [UInt8](gzipData)
    // Minimum valid gzip stream: 10-byte header + 8-byte trailer.
    guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 0x08 else { return nil }
    let flags = bytes[3]
    // Reserved flag bits must be zero per RFC 1952.
    guard (flags & 0xe0) == 0 else { return nil }
    var pos = 10
    if (flags & 0x04) != 0 { // FEXTRA
      guard pos + 2 <= bytes.count - 8 else { return nil }
      let xlen = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8)
      pos += 2 + xlen
    }
    if (flags & 0x08) != 0 { // FNAME
      while pos < bytes.count - 8 && bytes[pos] != 0 { pos += 1 }
      guard pos < bytes.count - 8 else { return nil }
      pos += 1
    }
    if (flags & 0x10) != 0 { // FCOMMENT
      while pos < bytes.count - 8 && bytes[pos] != 0 { pos += 1 }
      guard pos < bytes.count - 8 else { return nil }
      pos += 1
    }
    if (flags & 0x02) != 0 { // FHCRC
      pos += 2
    }
    let trailerStart = bytes.count - 8
    guard pos <= trailerStart else { return nil }
    let trailerSize = UInt32(bytes[trailerStart + 4])
      | (UInt32(bytes[trailerStart + 5]) << 8)
      | (UInt32(bytes[trailerStart + 6]) << 16)
      | (UInt32(bytes[trailerStart + 7]) << 24)
    let targetLimit: Int
    if let expectedLength {
      guard expectedLength >= 0, expectedLength <= maxLength else { return nil }
      guard UInt32(truncatingIfNeeded: expectedLength) == trailerSize else { return nil }
      targetLimit = expectedLength
    } else {
      guard trailerSize <= UInt32(maxLength) else { return nil }
      targetLimit = Int(trailerSize)
    }
    if targetLimit == 0 {
      return Data()
    }
    // Allocate 1 extra byte to detect unexpectedly oversized output (zip-bomb guard).
    let capacity = min(maxLength + 1, max(targetLimit + 1, 64))
    var output = [UInt8](repeating: 0, count: capacity)
    let deflatedCount = trailerStart - pos
    let decodedCount: Int = bytes.withUnsafeBytes { rawBuf in
      guard let srcBase = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
      return output.withUnsafeMutableBufferPointer { dstBuf in
        guard let dstBase = dstBuf.baseAddress else { return 0 }
        return compression_decode_buffer(
          dstBase,
          capacity,
          srcBase.advanced(by: pos),
          deflatedCount,
          nil,
          COMPRESSION_ZLIB
        )
      }
    }
    guard decodedCount > 0, decodedCount <= maxLength else { return nil }
    if let expectedLength, decodedCount != expectedLength { return nil }
    guard UInt32(truncatingIfNeeded: decodedCount) == trailerSize else { return nil }
    return Data(output[0..<decodedCount])
  }
}

/// Bounded sequential or pipelined file chunks shared with the macOS preview client.
struct SessionFileChunk {
    /// Reserved read-only Global preview scope: the Host's configured projects root.
    static let globalSessionID = "@global"
    static let defaultChunkBytes = 128 * 1024
    static let maxChunkBytes = 512 * 1024
    static let relayChunkBytes = 256 * 1024
    static let defaultRelayImagePreviewDimension = 1600
    static let encodingGzip = "gzip"
  let path: String?
  let rootPath: String?
  let name: String
  let size: Int
  let version: String
  let offset: Int
  let data: Data
  let eof: Bool
  let notModified: Bool
  let isPreview: Bool
  let originalSize: Int
  init?(message: ControlMessage) {
    guard message.type == "session_file_result", let name = message.string("name"),
      !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let size = message.int("size"), (0...200 * 1024 * 1024).contains(size),
      let version = message.string("version"), !version.isEmpty, version.utf8.count <= 256,
      let offset = message.int("offset"), (0...size).contains(offset),
      let wireData = message.data("data"),
      let eof = message.bool("eof")
    else { return nil }
    let isPreview = message.bool("isPreview") == true
    let originalSize: Int
    if let reportedOriginal = message.int("originalSize"), (0...200 * 1024 * 1024).contains(reportedOriginal) {
      originalSize = reportedOriginal
    } else {
      originalSize = size
    }
    let notModified = message.bool("notModified") == true
    if notModified {
      guard offset == 0, eof, wireData.isEmpty else { return nil }
      self.path = message.string("path"); self.rootPath = message.string("rootPath")
      self.name = name; self.size = size; self.version = version
      self.offset = 0; self.data = Data(); self.eof = true; self.notModified = true
      self.isPreview = isPreview; self.originalSize = originalSize
      return
    }
    let decodedData: Data
    if let encoding = message.string("encoding") {
      guard encoding == Self.encodingGzip else { return nil }
      let rawLength = message.int("rawLength")
      guard let inflated = GzipCodec.decompress(
        wireData,
        expectedLength: rawLength,
        maxLength: Self.maxChunkBytes
      ) else { return nil }
      decodedData = inflated
    } else {
      decodedData = wireData
    }
    guard decodedData.count <= Self.maxChunkBytes,
      decodedData.count <= size - offset,
      eof == (offset + decodedData.count == size),
      eof || !decodedData.isEmpty
    else { return nil }
    self.path = message.string("path"); self.rootPath = message.string("rootPath")
    self.name = name; self.size = size; self.version = version
    self.offset = offset; self.data = decodedData; self.eof = eof; self.notModified = false
    self.isPreview = isPreview; self.originalSize = originalSize
  }
}

struct SessionDirectoryEntry {
  let name: String
  let directory: Bool
}

enum NativeTerminalScroll {
  static func fields(sid: Int, lines: Int) -> [String: MessagePackValue]? {
    guard (0...65535).contains(sid), lines != 0, (-100...100).contains(lines) else { return nil }
    return ["t": .string("session_scroll"), "sid": .int(Int64(sid)),
      "direction": .string(lines > 0 ? "up" : "down"), "lines": .int(Int64(abs(lines)))]
  }
}

/// Optional Host-persisted project record shared across iOS, macOS, Android, and Global Brain.
struct ProjectRecord: Identifiable, Hashable, Sendable {
  let id: String
  var name: String
  var icon: String
  var color: String
  var pinned: Bool
  var cwd: String?
  var workspace: String?
  var sessionIds: [String]
  var notes: String?
  var archived: Bool
  let createdAtMs: Double
  var updatedAtMs: Double
  var lastActivityAtMs: Double?
  var activeSessionCount: Int
  var attentionSessionCount: Int

  var effectiveActivityDate: Date {
    let ms = max(updatedAtMs, lastActivityAtMs ?? 0)
    return Date(timeIntervalSince1970: ms / 1_000)
  }

  /// Compact relative time matching the iOS Projects list (e.g. `刚刚`, `31 分钟`, `4 小时前`, `12月6日`).
  func relativeTimeText(
    now: Date = Date(),
    sessions: [SessionInfo] = [],
    among allProjects: [ProjectRecord]? = nil
  ) -> String {
    let latestMs = effectiveActivityMs(sessions: sessions, among: allProjects)
    return Self.formatRelativeTime(ms: latestMs, now: now)
  }

  func effectiveActivityMs(
    sessions: [SessionInfo],
    among allProjects: [ProjectRecord]? = nil
  ) -> Double {
    var best = max(updatedAtMs, lastActivityAtMs ?? 0)
    for session in matchingSessions(from: sessions, among: allProjects) {
      if let completed = session.completedAtMilliseconds, completed > best {
        best = completed
      }
      if session.createdAtMilliseconds > best {
        best = session.createdAtMilliseconds
      }
      if session.isActiveOrAttention {
        best = max(best, Date().timeIntervalSince1970 * 1_000)
      }
    }
    return best
  }

  static func formatRelativeTime(ms: Double, now: Date = Date()) -> String {
    guard ms > 0 else { return "" }
    let date = Date(timeIntervalSince1970: ms / 1_000)
    let delta = max(0, now.timeIntervalSince(date))
    if delta < 90 { return "刚刚" }
    let minutes = Int(delta / 60)
    if minutes < 60 { return "\(minutes) 分钟" }
    let hours = Int(delta / 3600)
    if hours < 24 { return "\(hours) 小时前" }
    let calendar = Calendar.current
    let comps = calendar.dateComponents([.year, .month, .day], from: date)
    let nowComps = calendar.dateComponents([.year], from: now)
    if let month = comps.month, let day = comps.day {
      if comps.year == nowComps.year {
        return "\(month)月\(day)日"
      }
      if let year = comps.year {
        return "\(year)/\(month)/\(day)"
      }
    }
    return ""
  }

  /// Exclusively assigns each live session to at most one non-archived project in strict
  /// priority order matching Host `ProjectStore.assignSessions`:
  ///   1. Explicit `sessionIds` membership (highest priority)
  ///   2. Exact `workspace` name match (case-insensitive)
  ///   3. Longest / most-specific `cwd` prefix match
  static func assignSessions(
    projects: [ProjectRecord],
    sessions: [SessionInfo]
  ) -> [String: [SessionInfo]] {
    let activeProjects = projects.filter { !$0.archived }
    var explicitOwner: [String: String] = [:]
    var workspaceOwner: [String: String] = [:]
    var cwdOwners: [(id: String, normCwd: String)] = []

    for project in activeProjects {
      for sid in project.sessionIds where explicitOwner[sid] == nil {
        explicitOwner[sid] = project.id
      }
      if let ws = project.workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         !ws.isEmpty, workspaceOwner[ws] == nil {
        workspaceOwner[ws] = project.id
      }
      if let normCwd = normalizePath(project.cwd) {
        cwdOwners.append((project.id, normCwd))
      }
    }
    cwdOwners.sort { $0.normCwd.count > $1.normCwd.count }

    var grouped: [String: [SessionInfo]] = [:]
    for project in projects { grouped[project.id] = [] }

    for session in sessions {
      var ownerID = explicitOwner[session.sessionID]
      if ownerID == nil,
         let sessionWs = session.workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         !sessionWs.isEmpty {
        ownerID = workspaceOwner[sessionWs]
      }
      if ownerID == nil, let candidate = normalizePath(session.cwd) {
        ownerID = cwdOwners.first {
          candidate == $0.normCwd || candidate.hasPrefix($0.normCwd + "/")
        }?.id
      }
      if let ownerID {
        grouped[ownerID, default: []].append(session)
      }
    }

    for (projectID, items) in grouped {
      grouped[projectID] = SessionInfo.prioritized(items)
    }
    return grouped
  }

  /// Matches live sessions belonging to this project. When `allProjects` is provided, uses the
  /// exclusive 3-tier assignment (`sessionIds` > `workspace` > longest `cwd`) so sessions never
  /// cross-contaminate sibling projects.
  func matchingSessions(
    from sessions: [SessionInfo],
    among allProjects: [ProjectRecord]? = nil
  ) -> [SessionInfo] {
    if let allProjects {
      return Self.assignSessions(projects: allProjects, sessions: sessions)[id] ?? []
    }
    let explicitSet = Set(sessionIds)
    let normalizedCwd = Self.normalizePath(cwd)
    let normalizedWorkspace = workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let hasWorkspace = normalizedWorkspace.map { !$0.isEmpty } ?? false
    guard !explicitSet.isEmpty || normalizedCwd != nil || hasWorkspace else { return [] }

    return SessionInfo.prioritized(sessions.filter { session in
      if explicitSet.contains(session.sessionID) { return true }
      if hasWorkspace, let targetWs = normalizedWorkspace,
         let sessionWs = session.workspace?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         !sessionWs.isEmpty, sessionWs == targetWs {
        return true
      }
      if let targetCwd = normalizedCwd, let sessionCwd = Self.normalizePath(session.cwd) {
        if sessionCwd == targetCwd || sessionCwd.hasPrefix(targetCwd + "/") {
          return true
        }
      }
      return false
    })
  }

  static func normalizePath(_ raw: String?) -> String? {
    guard let raw else { return nil }
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
    if value.hasPrefix("~/") {
      value = String(value.dropFirst(2))
    }
    // Strip leading /Users/<name>/ or /home/<name>/ so `~/code/foo` matches `/Users/developer/code/foo`.
    for prefix in ["/Users/", "/home/"] where value.hasPrefix(prefix) {
      let rest = value.dropFirst(prefix.count)
      if let slash = rest.firstIndex(of: "/") {
        value = String(rest[rest.index(after: slash)...])
      }
    }
    return value.lowercased()
  }

  static func sfSymbolName(for iconKey: String) -> String {
    switch iconKey.lowercased() {
    case "house", "home": return "house"
    case "heart": return "heart"
    case "phone": return "phone"
    case "globe", "planet": return "globe.americas"
    case "moon": return "moon"
    case "monitor", "desktop": return "desktopcomputer"
    case "bolt", "zap": return "bolt"
    case "users", "team": return "person.2"
    case "mail", "mailbox": return "envelope"
    case "ghost": return "face.smiling"
    case "sparkles": return "sparkles"
    case "terminal": return "terminal"
    case "code": return "chevron.left.forwardslash.chevron.right"
    case "cube", "box": return "cube"
    case "doc", "document": return "doc.text"
    case "camera": return "camera"
    case "waveform", "voice": return "waveform"
    case "paperplane", "ship": return "paperplane"
    case "flame": return "flame"
    case "star": return "star"
    case "compass": return "safari"
    case "signpost": return "signpost.right.and.left"
    case "window": return "macwindow"
    default: return "folder"
    }
  }

  static let curatedIcons: [String] = [
    "house", "heart", "phone", "globe", "moon", "monitor", "bolt", "users",
    "mail", "sparkles", "terminal", "code", "cube", "doc", "camera", "waveform",
    "paperplane", "flame", "star", "folder", "signpost", "window", "compass", "ghost",
  ]

  static let curatedColors: [String] = [
    "rose", "purple", "indigo", "blue", "teal", "green", "amber", "slate",
  ]

  init(
    id: String,
    name: String,
    icon: String = "folder",
    color: String = "blue",
    pinned: Bool = false,
    cwd: String? = nil,
    workspace: String? = nil,
    sessionIds: [String] = [],
    notes: String? = nil,
    archived: Bool = false,
    createdAtMs: Double = Date().timeIntervalSince1970 * 1_000,
    updatedAtMs: Double = Date().timeIntervalSince1970 * 1_000,
    lastActivityAtMs: Double? = nil,
    activeSessionCount: Int = 0,
    attentionSessionCount: Int = 0
  ) {
    self.id = id
    self.name = name
    self.icon = icon
    self.color = color
    self.pinned = pinned
    self.cwd = cwd
    self.workspace = workspace
    self.sessionIds = sessionIds
    self.notes = notes
    self.archived = archived
    self.createdAtMs = createdAtMs
    self.updatedAtMs = updatedAtMs
    self.lastActivityAtMs = lastActivityAtMs
    self.activeSessionCount = activeSessionCount
    self.attentionSessionCount = attentionSessionCount
  }

  init?(map: [String: MessagePackValue]) {
    guard let id = map["id"]?.stringValue, !id.isEmpty,
          let name = map["name"]?.stringValue, !name.isEmpty
    else { return nil }
    self.id = id
    self.name = name
    self.icon = map["icon"]?.stringValue ?? "folder"
    self.color = map["color"]?.stringValue ?? "blue"
    self.pinned = map["pinned"]?.boolValue ?? false
    self.cwd = map["cwd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.workspace = map["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    if case .array(let rawIds) = map["sessionIds"] {
      self.sessionIds = rawIds.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
    } else {
      self.sessionIds = []
    }
    self.notes = map["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.archived = map["archived"]?.boolValue ?? false
    self.createdAtMs = Self.numericTimestamp(map["createdAt"]) ?? 0
    self.updatedAtMs = Self.numericTimestamp(map["updatedAt"]) ?? self.createdAtMs
    self.lastActivityAtMs = Self.numericTimestamp(map["lastActivityAt"])
    self.activeSessionCount = map["activeSessionCount"]?.intValue ?? 0
    self.attentionSessionCount = map["attentionSessionCount"]?.intValue ?? 0
  }

  private static func numericTimestamp(_ value: MessagePackValue?) -> Double? {
    guard let value else { return nil }
    if let i = value.intValue { return Double(i) }
    if case .double(let d) = value { return d }
    return nil
  }
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension ControlMessage {
  func projects() -> [ProjectRecord] {
    guard case .array(let items) = fields["projects"] else { return [] }
    return items.compactMap { item in
      guard let map = item.mapValue else { return nil }
      return ProjectRecord(map: map)
    }
  }

  func project(named key: String = "project") -> ProjectRecord? {
    guard let map = fields[key]?.mapValue else { return nil }
    return ProjectRecord(map: map)
  }

  func iosOtaUpdate() -> IOSOtaUpdateInfo? {
    guard bool("available") == true else { return nil }
    return IOSOtaUpdateInfo(map: fields)
  }

  func iosOtaApps() -> [IOSOtaUpdateInfo] {
    guard case .array(let items) = fields["apps"] else {
      return iosOtaUpdate().map { [$0] } ?? []
    }
    return items.compactMap { item in
      guard let map = item.mapValue else { return nil }
      return IOSOtaUpdateInfo(map: map)
    }
  }
}

struct IOSOtaUpdateInfo: Identifiable, Equatable, Hashable, Sendable {
  let bundleID: String
  let title: String
  let version: String
  let build: String
  let sizeBytes: Int
  let notes: String?
  let uploadedAtMs: Double
  let expiresAtMs: Double
  let itmsURLString: String
  let installURLString: String?

  var id: String { bundleID }
  var itmsURL: URL? { URL(string: itmsURLString) }
  var installURL: URL? { installURLString.flatMap(URL.init(string:)) }

  var sizeLabel: String? {
    guard sizeBytes > 0 else { return nil }
    let mb = Double(sizeBytes) / (1024.0 * 1024.0)
    return String(format: "%.1f MB", mb)
  }

  func relativeUploadedText(now: Date = Date()) -> String {
    ProjectRecord.formatRelativeTime(ms: uploadedAtMs, now: now)
  }

  func isNewer(thanBuild currentBuild: String) -> Bool {
    guard let target = Int(build), let current = Int(currentBuild) else {
      return build != currentBuild
    }
    return target > current
  }

  init(
    bundleID: String,
    title: String,
    version: String,
    build: String,
    sizeBytes: Int = 0,
    notes: String? = nil,
    uploadedAtMs: Double = 0,
    expiresAtMs: Double = 0,
    itmsURLString: String,
    installURLString: String? = nil
  ) {
    self.bundleID = bundleID
    self.title = title
    self.version = version
    self.build = build
    self.sizeBytes = sizeBytes
    self.notes = notes
    self.uploadedAtMs = uploadedAtMs
    self.expiresAtMs = expiresAtMs
    self.itmsURLString = itmsURLString
    self.installURLString = installURLString
  }

  init?(map: [String: MessagePackValue]) {
    guard let itmsUrl = map["itmsUrl"]?.stringValue, itmsUrl.hasPrefix("itms-services://"),
          let version = map["version"]?.stringValue, !version.isEmpty,
          let build = map["build"]?.stringValue, !build.isEmpty
    else { return nil }
    self.bundleID = map["bundleId"]?.stringValue ?? "com.termbridge.ios"
    self.title = map["title"]?.stringValue ?? self.bundleID
    self.version = version
    self.build = build
    self.sizeBytes = map["size"]?.intValue ?? 0
    self.notes = map["notes"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    self.uploadedAtMs = map["uploadedAt"]?.doubleValue ?? 0
    self.expiresAtMs = map["expiresAt"]?.doubleValue ?? 0
    self.itmsURLString = itmsUrl
    self.installURLString = map["installUrl"]?.stringValue
  }
}
