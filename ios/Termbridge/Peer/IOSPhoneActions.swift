import EventKit
import Foundation
import Photos

/// Executes approved native iOS EventKit and PhotoKit actions off the main actor.
actor IOSPhoneActions {
  private let events = EKEventStore()

  func execute(_ request: IOSPhoneActionRequest) async throws -> [String: MessagePackValue] {
    let action = request.action
    if action.hasPrefix("calendar.") {
      guard try await events.requestFullAccessToEvents() else { throw denied("日历") }
      return try calendar(request)
    }
    if action.hasPrefix("todo.") {
      guard try await events.requestFullAccessToReminders() else { throw denied("提醒事项") }
      return try await reminders(request)
    }
    if action == "photo.count" {
      return try await photoCount(request)
    }
    throw IOSPhoneActionRequest.Failure.invalid("Unsupported phone action")
  }

  private func denied(_ name: String) -> Error {
    IOSPhoneActionRequest.Failure.invalid("\(name)权限未授予，未执行任何操作。")
  }

  private func calendar(_ request: IOSPhoneActionRequest) throws -> [String: MessagePackValue] {
    if request.action == "calendar.list" {
      let predicate = events.predicateForEvents(
        withStart: try date(request, "startsAt"),
        end: try date(request, "endsAt"),
        calendars: nil
      )
      let found = events.events(matching: predicate).sorted { $0.startDate < $1.startDate }
      let formatter = ISO8601DateFormatter()
      return [
        "events": .array(
          found.prefix(100).map { event in
            .map([
              "eventId": .string(event.eventIdentifier),
              "title": .string(String((event.title ?? "").prefix(1_000))),
              "startsAt": .string(formatter.string(from: event.startDate)),
              "endsAt": .string(formatter.string(from: event.endDate)),
            ])
          }),
        "truncated": .bool(found.count > 100),
      ]
    }

    let event: EKEvent
    if request.action == "calendar.create" {
      event = EKEvent(eventStore: events)
      guard let calendar = events.defaultCalendarForNewEvents, calendar.allowsContentModifications else {
        throw IOSPhoneActionRequest.Failure.invalid("当前设备没有可写的默认日历。")
      }
      event.calendar = calendar
      event.startDate = try date(request, "startsAt")
      event.endDate = try date(request, "endsAt")
    } else {
      guard let id = request["eventId"], let existing = events.event(withIdentifier: id) else {
        throw IOSPhoneActionRequest.Failure.invalid("指定的日历日程已不存在。")
      }
      guard existing.calendar.allowsContentModifications else { throw denied("日历写入") }
      event = existing
    }

    if request.action == "calendar.delete" {
      try events.remove(event, span: .thisEvent, commit: true)
      return ["eventId": .string(request["eventId"]!), "deleted": .bool(true)]
    }

    if let value = request["title"] { event.title = value }
    if let value = request["notes"] ?? request["description"] { event.notes = value }
    if let value = request["location"] { event.location = value }
    if request["startsAt"] != nil { event.startDate = try date(request, "startsAt") }
    if request["endsAt"] != nil { event.endDate = try date(request, "endsAt") }
    guard event.endDate > event.startDate else {
      throw IOSPhoneActionRequest.Failure.invalid("日程结束时间必须晚于开始时间。")
    }
    try events.save(event, span: .thisEvent, commit: true)
    return ["eventId": .string(event.eventIdentifier), "title": .string(event.title ?? "")]
  }

  private func reminders(_ request: IOSPhoneActionRequest) async throws -> [String: MessagePackValue] {
    if request.action == "todo.list" {
      let predicate = events.predicateForIncompleteReminders(
        withDueDateStarting: request["startsAt"].flatMap(IOSPhoneActionRequest.date),
        ending: request["endsAt"].flatMap(IOSPhoneActionRequest.date),
        calendars: nil
      )
      let found: [EKReminder] = await withCheckedContinuation { done in
        events.fetchReminders(matching: predicate) { done.resume(returning: $0 ?? []) }
      }
      return [
        "todos": .array(
          found.prefix(100).map {
            .map([
              "todoId": .string($0.calendarItemIdentifier),
              "title": .string(String(($0.title ?? "").prefix(1_000))),
              "completed": .bool($0.isCompleted),
            ])
          }),
        "truncated": .bool(found.count > 100),
      ]
    }

    let reminder: EKReminder
    if request.action == "todo.create" {
      reminder = EKReminder(eventStore: events)
      guard let calendar = events.defaultCalendarForNewReminders(), calendar.allowsContentModifications else {
        throw IOSPhoneActionRequest.Failure.invalid("当前设备没有可写的默认提醒事项列表。")
      }
      reminder.calendar = calendar
    } else {
      guard let id = request["todoId"],
        let existing = events.calendarItem(withIdentifier: id) as? EKReminder
      else {
        throw IOSPhoneActionRequest.Failure.invalid("指定的提醒事项已不存在。")
      }
      guard existing.calendar.allowsContentModifications else { throw denied("提醒事项写入") }
      reminder = existing
    }

    if request.action == "todo.delete" {
      try events.remove(reminder, commit: true)
      return ["todoId": .string(request["todoId"]!), "deleted": .bool(true)]
    }

    if let title = request["title"] { reminder.title = title }
    if let notes = request["notes"] { reminder.notes = notes }
    if let due = request["dueAt"].flatMap(IOSPhoneActionRequest.date) {
      reminder.dueDateComponents = Calendar.current.dateComponents(in: TimeZone.current, from: due)
    }
    if request.action == "todo.complete" { reminder.isCompleted = true }
    try events.save(reminder, commit: true)
    return [
      "todoId": .string(reminder.calendarItemIdentifier),
      "title": .string(reminder.title ?? ""),
      "completed": .bool(reminder.isCompleted),
    ]
  }

  private func photoCount(_ request: IOSPhoneActionRequest) async throws -> [String: MessagePackValue] {
    let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    guard access == .authorized || access == .limited else { throw denied("照片图库") }
    let options = PHFetchOptions()
    var predicates = [
      NSPredicate(
        format: "mediaType == %d AND creationDate >= %@ AND creationDate < %@",
        PHAssetMediaType.image.rawValue,
        try date(request, "startsAt") as NSDate,
        try date(request, "endsAt") as NSDate
      )
    ]
    if request["collection"] == "screenshots" {
      predicates.append(
        NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
      )
    }
    options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
    return [
      "count": .int(Int64(PHAsset.fetchAssets(with: options).count)),
      "accessScope": .string(access == .limited ? "selected" : "library"),
    ]
  }

  private func date(_ request: IOSPhoneActionRequest, _ key: String) throws -> Date {
    guard let value = request[key].flatMap(IOSPhoneActionRequest.date) else {
      throw IOSPhoneActionRequest.Failure.invalid("Missing or invalid \(key)")
    }
    return value
  }
}
