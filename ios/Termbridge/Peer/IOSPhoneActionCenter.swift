import Combine
import CryptoKit
import UIKit

/// Profile-scoped Reverse Phone Peer coordinator for iOS.
///
/// Advertises ONLY genuinely implemented native iOS capabilities (EventKit Calendar & Reminders,
/// PhotoKit metadata count, and E2EE read of explicitly user-selected Global image attachments).
/// Every native action requires explicit foreground user approval and durable idempotency receipts.
@MainActor
final class IOSPhoneActionCenter: ObservableObject {
  static let advertisedCapabilities: [String] = [
    "phone.actions.calendar",
    "phone.actions.todo",
    "phone.actions.status",
    "phone.photos.count",
    "phone.asset.read.e2ee",
  ]

  private static var centers: [String: IOSPhoneActionCenter] = [:]

  static func scoped(to settings: ConnectionSettings) -> IOSPhoneActionCenter {
    let scope = scopeKey(settings)
    if let center = centers[scope] { return center }
    let center = IOSPhoneActionCenter(settings: settings)
    centers[scope] = center
    return center
  }

  private static func scopeKey(_ settings: ConnectionSettings) -> String {
    let raw = [
      settings.relayURL,
      settings.hostID,
      settings.secret,
      settings.normalizedFingerprint,
    ].joined(separator: "\0")
    return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  struct Entry: Identifiable {
    let request: IOSPhoneActionRequest
    let state: String
    let summary: String
    var id: String { request.actionID }
  }

  @Published private(set) var entries: [Entry] = []
  @Published private(set) var error: String?

  private let executor = IOSPhoneActions()
  private let ledger: PhoneActionLedger?
  private var send: (([String: MessagePackValue]) -> Bool)?
  let deviceID: String
  let hostName: String

  var pendingCount: Int { entries.filter { $0.state == "awaiting_user" }.count }

  init(settings: ConnectionSettings) {
    hostName = settings.displayName
    deviceID = IOSDeviceIdentity.deviceID()
    let scope = Self.scopeKey(settings)
    do {
      let root = try FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
      )
      ledger = try PhoneActionLedger(url: root.appendingPathComponent("PhoneActions/\(scope).msgpack"))
    } catch {
      ledger = nil
      self.error = "手机操作记录无法打开：\(error.localizedDescription)"
    }
    recover()
  }

  func connect(send: @escaping ([String: MessagePackValue]) -> Bool) {
    self.send = send
    expireApprovals()
    let caps = ledger != nil ? Self.advertisedCapabilities : ["phone.asset.read.e2ee"]
    _ = send([
      "t": .string("peer_register"),
      "deviceId": .string(deviceID),
      "platform": .string("ios"),
      "name": .string(String(UIDevice.current.name.prefix(128))),
      "role": .string("manager"),
      "capabilities": .array(caps.map(MessagePackValue.string)),
    ])
    flushEvents()
  }

  func disconnect() {
    send = nil
  }

  func receive(_ message: ControlMessage) {
    if message.type == "phone_action_event_ack",
      let eventID = message.string("eventId"),
      let ledger
    {
      for (id, value) in ledger.records {
        guard var record = value.mapValue, record["eventId"]?.stringValue == eventID else { continue }
        record["acknowledged"] = .bool(true)
        do { try ledger.save(record, id: id) } catch { self.error = error.localizedDescription }
      }
      return
    }

    guard message.type == "tool_request", let id = message.string("id") else { return }
    do {
      let args = message.fields["args"]?.mapValue ?? [:]
      let result: [String: MessagePackValue]
      switch message.string("op") {
      case "info":
        let caps = ledger != nil ? Self.advertisedCapabilities : ["phone.asset.read.e2ee"]
        result = [
          "platform": .string("ios"),
          "deviceId": .string(deviceID),
          "exposed": .bool(true),
          "exec": .bool(false),
          "fs": .string("off"),
          "capabilities": .array(caps.map(MessagePackValue.string)),
        ]

      case "phone.asset.read":
        result = try IOSSelectedAssetStore.shared.readChunk(args: args)

      case "phone.asset.delete":
        result = try IOSSelectedAssetStore.shared.delete(args: args)

      case "phone.action":
        guard let ledger else {
          throw IOSPhoneActionRequest.Failure.invalid("Phone action storage is unavailable.")
        }
        let request = try IOSPhoneActionRequest(fields: args)
        if let record = ledger.record(request.actionID) {
          guard record["request"] == .map(request.fields) else {
            throw IOSPhoneActionRequest.Failure.invalid("That action ID already belongs to a different request.")
          }
          result = receipt(record)
        } else {
          guard pendingCount < 8 else {
            throw IOSPhoneActionRequest.Failure.invalid("Resolve pending phone approvals first.")
          }
          let record = makeRecord(
            request,
            state: "awaiting_user",
            summary: "请在 iOS 端的「手机操作」中确认授权。"
          )
          try ledger.save(record, id: request.actionID)
          refresh()
          result = receipt(record)
        }

      case "phone.action.status":
        guard let ledger else {
          throw IOSPhoneActionRequest.Failure.invalid("Phone action storage is unavailable.")
        }
        if let actionID = args["actionId"]?.stringValue {
          guard let record = ledger.record(actionID) else {
            throw IOSPhoneActionRequest.Failure.invalid("Unknown phone action")
          }
          result = receipt(record)
        } else {
          result = [
            "actions": .array(ledger.records.values.compactMap { $0.mapValue.map { .map(receipt($0)) } })
          ]
        }

      case "phone.action.cancel":
        guard let ledger,
          let actionID = args["actionId"]?.stringValue,
          let record = ledger.record(actionID),
          record["state"]?.stringValue == "awaiting_user",
          let fields = record["request"]?.mapValue
        else {
          throw IOSPhoneActionRequest.Failure.invalid(
            "Only an action awaiting approval can be cancelled; native changes are not undone.")
        }
        let request = try IOSPhoneActionRequest(fields: fields)
        let cancelled = makeRecord(request, state: "cancelled", summary: "执行前已取消。")
        try ledger.save(cancelled, id: actionID)
        refresh()
        result = receipt(cancelled)

      default:
        throw IOSPhoneActionRequest.Failure.invalid(
          "This iOS peer exposes only approved EventKit/PhotoKit actions and selected Global assets.")
      }

      _ = send?([
        "t": .string("tool_response"),
        "id": .string(id),
        "ok": .bool(true),
        "data": .map(result),
      ])
      flushEvents()
    } catch {
      _ = send?([
        "t": .string("tool_response"),
        "id": .string(id),
        "ok": .bool(false),
        "error": .string(error.localizedDescription),
      ])
    }
  }

  func approve(_ entry: Entry) {
    expireApprovals()
    guard UIApplication.shared.applicationState == .active,
      let ledger,
      ledger.record(entry.id)?["state"]?.stringValue == "awaiting_user"
    else { return }
    do {
      try ledger.save(
        makeRecord(entry.request, state: "running", summary: "正在执行已授权操作…"),
        id: entry.id
      )
    } catch {
      self.error = error.localizedDescription
      return
    }
    refresh()
    flushEvents()

    Task {
      do {
        let data = try await executor.execute(entry.request)
        do {
          try ledger.save(
            makeRecord(entry.request, state: "completed", summary: "已在本机完成。", data: data),
            id: entry.id
          )
        } catch {
          self.error = "原生操作已完成，但回执保存失败；重试前请先在系统应用内核对。"
        }
      } catch {
        let detail = String(error.localizedDescription.prefix(1_000))
        do {
          try ledger.save(
            makeRecord(entry.request, state: "failed", summary: detail, errorMessage: detail),
            id: entry.id
          )
        } catch {
          self.error = "执行结果保存失败；重试前请先在系统应用内核对。"
        }
      }
      refresh()
      flushEvents()
    }
  }

  func deny(_ entry: Entry) {
    guard let ledger, ledger.record(entry.id)?["state"]?.stringValue == "awaiting_user" else { return }
    do {
      try ledger.save(
        makeRecord(entry.request, state: "denied", summary: "已在本机拒绝。"),
        id: entry.id
      )
    } catch {
      self.error = error.localizedDescription
    }
    refresh()
    flushEvents()
  }

  private func recover() {
    guard let ledger else { return }
    for (id, value) in ledger.records {
      guard let record = value.mapValue,
        let fields = record["request"]?.mapValue,
        let request = try? IOSPhoneActionRequest(fields: fields)
      else { continue }
      let state = record["state"]?.stringValue
      if state == "running" || state == "awaiting_user" {
        let summary =
          state == "running"
          ? "应用在执行过程中中止，不会自动重放；请在系统应用中核对结果。"
          : "连接重建后待审批请求已过期。"
        do {
          try ledger.save(
            makeRecord(
              request,
              state: state == "running" ? "failed" : "expired",
              summary: summary,
              errorMessage: state == "running" ? summary : nil
            ),
            id: id
          )
        } catch {
          self.error = error.localizedDescription
        }
      }
    }
    refresh()
  }

  private func expireApprovals() {
    guard let ledger else { return }
    let cutoff = Int64(Date().timeIntervalSince1970 * 1_000) - 10 * 60 * 1_000
    for (id, value) in ledger.records {
      guard let record = value.mapValue,
        record["state"]?.stringValue == "awaiting_user",
        Int64(record["createdAt"]?.doubleValue ?? 0) < cutoff,
        let fields = record["request"]?.mapValue,
        let request = try? IOSPhoneActionRequest(fields: fields)
      else { continue }
      do {
        try ledger.save(
          makeRecord(request, state: "expired", summary: "审批已超时，请重新发起请求。"),
          id: id
        )
      } catch {
        self.error = error.localizedDescription
      }
    }
    refresh()
  }

  private func refresh() {
    entries = (ledger?.records.values ?? [:].values).compactMap { value in
      guard let record = value.mapValue,
        let fields = record["request"]?.mapValue,
        let request = try? IOSPhoneActionRequest(fields: fields),
        let state = record["state"]?.stringValue
      else { return nil }
      return Entry(request: request, state: state, summary: record["summary"]?.stringValue ?? "")
    }.sorted { ($0.state == "awaiting_user" ? 0 : 1, $0.id) < ($1.state == "awaiting_user" ? 0 : 1, $1.id) }
  }

  private func makeRecord(
    _ request: IOSPhoneActionRequest,
    state: String,
    summary: String,
    data: [String: MessagePackValue] = [:],
    errorMessage: String? = nil
  ) -> [String: MessagePackValue] {
    // Host `phone_action_event` schema requires a non-negative integer millisecond timestamp.
    let createdAtMs = Int64(Date().timeIntervalSince1970 * 1_000)
    var record: [String: MessagePackValue] = [
      "request": .map(request.fields),
      "state": .string(state),
      "summary": .string(summary),
      "data": .map(data),
      "createdAt": .int(createdAtMs),
      "eventId": .string(UUID().uuidString.lowercased()),
      "acknowledged": .bool(false),
    ]
    if let errorMessage, !errorMessage.isEmpty {
      record["error"] = .string(String(errorMessage.prefix(1_000)))
    }
    return record
  }

  private func receipt(_ record: [String: MessagePackValue]) -> [String: MessagePackValue] {
    let request = record["request"]?.mapValue ?? [:]
    var result = record["data"]?.mapValue ?? [:]
    result["actionId"] = request["actionId"]
    result["action"] = request["action"]
    result["state"] = record["state"]
    result["summary"] = record["summary"]
    result["deviceId"] = .string(deviceID)
    if let err = record["error"] { result["error"] = err }
    return result
  }

  private func flushEvents() {
    guard let ledger, let send else { return }
    for value in ledger.records.values {
      guard let record = value.mapValue,
        record["acknowledged"]?.boolValue != true,
        let request = record["request"]?.mapValue
      else { continue }
      var event = record
      event.removeValue(forKey: "request")
      event.removeValue(forKey: "acknowledged")
      // Ensure integer createdAt even for legacy records migrated on disk.
      if let rawCreated = record["createdAt"]?.doubleValue {
        event["createdAt"] = .int(Int64(max(0, rawCreated)))
      }
      for key in ["actionId", "requestId", "callId", "toolResultId", "action"] {
        event[key] = request[key]
      }
      event["t"] = .string("phone_action_event")
      event["deviceId"] = .string(deviceID)
      _ = send(event)
    }
  }
}
