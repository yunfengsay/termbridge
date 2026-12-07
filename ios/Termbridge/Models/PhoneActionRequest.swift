import Foundation

struct IOSPhoneActionRequest {
  /// Strictly the 10 native iOS actions genuinely backed by EventKit and PhotoKit.
  /// Never add Android-only or unimplemented actions (`alarm.create`, `screen.capture`, etc.).
  static let actions: Set<String> = [
    "calendar.list", "calendar.create", "calendar.update", "calendar.delete",
    "todo.list", "todo.create", "todo.update", "todo.complete", "todo.delete",
    "photo.count",
  ]

  let fields: [String: MessagePackValue]
  let actionID: String
  let action: String

  subscript(_ key: String) -> String? { fields[key]?.stringValue }

  init(fields: [String: MessagePackValue]) throws {
    for key in ["actionId", "requestId", "callId", "toolResultId"] {
      guard let value = fields[key]?.stringValue, !value.isEmpty, value.utf8.count <= 128 else {
        throw Failure.invalid("Missing or invalid \(key)")
      }
    }
    guard let action = fields["action"]?.stringValue, Self.actions.contains(action) else {
      throw Failure.invalid("This iOS device does not support that phone action.")
    }
    guard fields.count <= 32,
      fields.values.allSatisfy({ value in
        switch value {
        case .string(let s): return s.utf8.count <= 4_000
        case .bool, .null, .int, .uint, .double: return true
        default: return false
        }
      })
    else {
      throw Failure.invalid("Phone action parameters exceed the allowed limits.")
    }

    self.fields = fields
    self.action = action
    self.actionID = fields["actionId"]!.stringValue!

    let required: [String]
    switch action {
    case "calendar.list", "photo.count": required = ["startsAt", "endsAt"]
    case "calendar.create": required = ["title", "startsAt", "endsAt"]
    case "calendar.update", "calendar.delete": required = ["eventId"]
    case "todo.create": required = ["title"]
    case "todo.update", "todo.complete", "todo.delete": required = ["todoId"]
    default: required = []
    }
    for key in required {
      guard let value = self[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw Failure.invalid("Missing \(key)")
      }
    }
    if action == "calendar.update" || action == "todo.update" {
      let changes =
        action == "calendar.update"
        ? ["title", "notes", "description", "location", "startsAt", "endsAt"]
        : ["title", "notes", "dueAt"]
      guard changes.contains(where: { self[$0] != nil }) else {
        throw Failure.invalid("An update must specify at least one changed field.")
      }
    }
    for key in ["startsAt", "endsAt", "dueAt"] {
      if let value = self[key], Self.date(value) == nil {
        throw Failure.invalid("\(key) must be an ISO-8601 timestamp with a timezone.")
      }
    }
    if let start = self["startsAt"].flatMap(Self.date), let end = self["endsAt"].flatMap(Self.date) {
      guard end > start, end.timeIntervalSince(start) <= 31 * 86_400 else {
        throw Failure.invalid("Use a positive date window of at most 31 days.")
      }
    }
    if action == "photo.count", !["all", "screenshots"].contains(self["collection"] ?? "camera") {
      throw Failure.invalid("iOS photo counts support collection=all or screenshots; camera-only provenance is unavailable.")
    }
  }

  static func date(_ value: String) -> Date? {
    let format = ISO8601DateFormatter()
    if let date = format.date(from: value) { return date }
    format.formatOptions.insert(.withFractionalSeconds)
    return format.date(from: value)
  }

  var approvalDescription: String {
    let values = [
      "title", "startsAt", "endsAt", "dueAt", "eventId", "todoId",
      "collection", "notes", "description", "location",
    ].compactMap { key in self[key].map { "\(key): \($0)" } }
    return ([action] + values).joined(separator: "\n")
  }

  enum Failure: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? {
      if case .invalid(let value) = self { return value }
      return nil
    }
  }
}

/// Durable receipts are also the idempotency boundary. Never replay a running mutation after restart.
final class PhoneActionLedger {
  private let url: URL
  private(set) var records: [String: MessagePackValue]

  init(url: URL) throws {
    self.url = url
    if FileManager.default.fileExists(atPath: url.path) {
      let data = try Data(contentsOf: url)
      guard data.count <= 16 * 1024 * 1024 else {
        throw IOSPhoneActionRequest.Failure.invalid("Phone action history is too large.")
      }
      records = try MessagePack.decodeMap(data)
    } else {
      records = [:]
    }
  }

  func record(_ id: String) -> [String: MessagePackValue]? { records[id]?.mapValue }

  func save(_ record: [String: MessagePackValue], id: String) throws {
    guard records[id] != nil || records.count < 200 else {
      throw IOSPhoneActionRequest.Failure.invalid("Phone action history is full; no action was executed.")
    }
    var next = records
    next[id] = .map(record)
    let data = try MessagePack.encodeMap(next)
    guard data.count <= 16 * 1024 * 1024 else {
      throw IOSPhoneActionRequest.Failure.invalid("Phone action history is too large.")
    }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    records = next
  }
}
