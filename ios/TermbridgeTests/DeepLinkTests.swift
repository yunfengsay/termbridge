import XCTest

@testable import Termbridge

final class DeepLinkTests: XCTestCase {
  func testParsesSessionURL() throws {
    let url = try XCTUnwrap(URL(string:
      "termbridge://session?host=mac-a&id=herdr%3AwA%3Ap1&name=Codex&source=herdr"))
    XCTAssertEqual(
      SessionDeepLink(url: url),
      SessionDeepLink(
        userInfo: ["hostId": "mac-a", "sessionId": "herdr:wA:p1",
          "displayName": "Codex", "source": "herdr"]))
  }

  func testRejectsMissingNotificationSession() {
    XCTAssertNil(SessionDeepLink(userInfo: ["hostId": "mac-a"]))
  }

  func testNotificationRouteRoundTripsLegacyAndTypedPayloads() {
    // Legacy payload without `kind` still routes to session detail
    let legacy = NotificationRoute(userInfo: [
      "hostId": "mac-a",
      "sessionId": "herdr:w1:p1",
      "displayName": "Codex",
      "source": "herdr",
    ])
    XCTAssertEqual(
      legacy,
      .session(SessionDeepLink(hostID: "mac-a", sessionID: "herdr:w1:p1", displayName: "Codex", source: "herdr"))
    )

    let globalRoute = NotificationRoute.global(hostID: "mac-a")
    XCTAssertEqual(NotificationRoute(userInfo: globalRoute.userInfo), globalRoute)

    let callRoute = NotificationRoute.globalCall(hostID: "mac-a")
    XCTAssertEqual(NotificationRoute(userInfo: callRoute.userInfo), callRoute)

    let desktopRoute = NotificationRoute.desktop(hostID: "mac-a")
    XCTAssertEqual(NotificationRoute(userInfo: desktopRoute.userInfo), desktopRoute)

    let phoneRoute = NotificationRoute.phoneActions(hostID: "mac-a")
    XCTAssertEqual(NotificationRoute(userInfo: phoneRoute.userInfo), phoneRoute)

    XCTAssertNil(NotificationRoute(userInfo: [:]))
  }

  @MainActor
  func testPendingNavigationStoreEmitsAfterCommittingAndWaitsUntilActive() {
    let store = PendingNavigationStore()
    let link = SessionDeepLink(hostID: "mac-a", sessionID: "herdr:w2:p1", displayName: "Codex", source: "herdr")
    var consumedInSubscriber: PendingNavigationEvent?
    var isActive = true

    // Regression: synchronous subscriber must read the newly staged event (not nil as with @Published willSet).
    let cancellable = store.didStage.sink { _ in
      consumedInSubscriber = store.take(isActive: isActive, hasAppeared: true)
    }
    defer { cancellable.cancel() }

    store.stage(.notification(.session(link)))
    XCTAssertEqual(consumedInSubscriber?.destination, .notification(.session(link)))
    XCTAssertNil(store.pending)

    // When Notification Center drawer is still dismissing (scenePhase == .inactive),
    // staging must retain the route until scene becomes active.
    consumedInSubscriber = nil
    isActive = false
    let rexLink = SessionDeepLink(hostID: "mac-a", sessionID: "rex:block:01abc", displayName: "Rex", source: "rex")
    store.stage(.notification(.session(rexLink)))
    XCTAssertNil(consumedInSubscriber)
    XCTAssertNotNil(store.pending)

    let deliveredOnActive = store.take(isActive: true, hasAppeared: true)
    XCTAssertEqual(deliveredOnActive?.destination, .notification(.session(rexLink)))
    XCTAssertNil(store.pending)
  }
}

final class ReviewDeepLinkTests: XCTestCase {
  func testParsesReviewRouteWithHostAndMode() throws {
    let link = try XCTUnwrap(
      ReviewDeepLink(
        url: XCTUnwrap(
          URL(string: "termbridge://review?host=mac-1&id=herdr:w1:p2&name=Codex&mode=files"))))

    XCTAssertEqual("mac-1", link.hostID)
    XCTAssertEqual("herdr:w1:p2", link.sessionID)
    XCTAssertEqual("Codex", link.displayName)
    XCTAssertEqual(.files, link.mode)
    XCTAssertEqual("herdr:w1:p2", link.route.sessionID)
  }

  func testDefaultsToWorkingTreeAndRejectsOtherRoutes() throws {
    let link = try XCTUnwrap(
      ReviewDeepLink(url: XCTUnwrap(URL(string: "termbridge://review?id=abc&mode=bogus"))))
    XCTAssertEqual(.working, link.mode)
    XCTAssertEqual("", link.hostID)

    XCTAssertNil(ReviewDeepLink(url: try XCTUnwrap(URL(string: "termbridge://review"))))
    XCTAssertNil(ReviewDeepLink(url: try XCTUnwrap(URL(string: "termbridge://session?id=abc"))))
    XCTAssertNil(ReviewDeepLink(url: try XCTUnwrap(URL(string: "https://example.com/review?id=a"))))
  }
}

final class BrainSessionNavigationTests: XCTestCase {
  func testParsesValidOpenSessionMessage() throws {
    let message = ControlMessage(fields: [
      "t": .string(BrainSilentProtocol.openSession),
      "requestId": .string("req-1"),
      "sessionId": .string("herdr:w36:p7"),
      "name": .string("AGY Camera"),
      "source": .string("herdr"),
    ])
    let nav = try XCTUnwrap(BrainSessionNavigation(message: message))
    XCTAssertEqual(nav.id, "req-1:herdr:w36:p7")
    XCTAssertEqual(nav.requestID, "req-1")
    XCTAssertEqual(nav.sessionID, "herdr:w36:p7")
    XCTAssertEqual(nav.name, "AGY Camera")
    XCTAssertEqual(nav.source, "herdr")
  }

  func testFallsBackNameAndSourceFromSessionID() throws {
    let herdrNav = try XCTUnwrap(BrainSessionNavigation(message: ControlMessage(fields: [
      "t": .string(BrainSilentProtocol.openSession),
      "requestId": .string("req-2"),
      "sessionId": .string("herdr:w1:p2"),
    ])))
    XCTAssertEqual(herdrNav.name, "herdr:w1:p2")
    XCTAssertEqual(herdrNav.source, "herdr")

    let ptyNav = try XCTUnwrap(BrainSessionNavigation(message: ControlMessage(fields: [
      "t": .string(BrainSilentProtocol.openSession),
      "requestId": .string("req-3"),
      "sessionId": .string("pty-42"),
    ])))
    XCTAssertEqual(ptyNav.name, "pty-42")
    XCTAssertEqual(ptyNav.source, "pty")
  }

  func testRejectsMissingRequiredFieldsOrWrongType() {
    XCTAssertNil(BrainSessionNavigation(message: ControlMessage(fields: [
      "t": .string("brain_text_result"),
      "requestId": .string("req-1"),
      "sessionId": .string("herdr:w1:p1"),
    ])))
    XCTAssertNil(BrainSessionNavigation(message: ControlMessage(fields: [
      "t": .string(BrainSilentProtocol.openSession),
      "sessionId": .string("herdr:w1:p1"),
    ])))
    XCTAssertNil(BrainSessionNavigation(message: ControlMessage(fields: [
      "t": .string(BrainSilentProtocol.openSession),
      "requestId": .string("req-1"),
      "sessionId": .string("   "),
    ])))
  }
}

final class SessionFileChunkGzipTests: XCTestCase {
  func testDecodesGzipCompressedChunkAndRevalidation() throws {
    let expectedText = String(repeating: "hello termbridge gzip payload ", count: 24)
    let expectedData = Data(expectedText.utf8)
    let gzData = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAEE8tIzcnJVyhJLcpNKspMSU9VSK/KLFAoSKzMyU9MUcgYlR0NjSGVNgCktkUB0AIAAA=="))

    let chunk = try XCTUnwrap(SessionFileChunk(message: ControlMessage(fields: [
      "t": .string("session_file_result"),
      "name": .string("notes.md"),
      "size": .int(Int64(expectedData.count)),
      "version": .string("1:2:720:10:10"),
      "offset": .int(0),
      "data": .binary(gzData),
      "eof": .bool(true),
      "encoding": .string(SessionFileChunk.encodingGzip),
      "rawLength": .int(Int64(expectedData.count)),
    ])))
    XCTAssertFalse(chunk.notModified)
    XCTAssertEqual(chunk.data, expectedData)
    XCTAssertTrue(chunk.eof)

    // Conditional 304 revalidation chunk (empty data + notModified = true)
    let cached = try XCTUnwrap(SessionFileChunk(message: ControlMessage(fields: [
      "t": .string("session_file_result"),
      "name": .string("notes.md"),
      "size": .int(Int64(expectedData.count)),
      "version": .string("1:2:720:10:10"),
      "offset": .int(0),
      "data": .binary(Data()),
      "eof": .bool(true),
      "notModified": .bool(true),
    ])))
    XCTAssertTrue(cached.notModified)
    XCTAssertTrue(cached.data.isEmpty)
    XCTAssertTrue(cached.eof)

    // Rejects mismatched rawLength or corrupted gzip payload
    XCTAssertNil(SessionFileChunk(message: ControlMessage(fields: [
      "t": .string("session_file_result"),
      "name": .string("notes.md"),
      "size": .int(Int64(expectedData.count)),
      "version": .string("1:2:720:10:10"),
      "offset": .int(0),
      "data": .binary(gzData),
      "eof": .bool(true),
      "encoding": .string(SessionFileChunk.encodingGzip),
      "rawLength": .int(100),
    ])))
    XCTAssertNil(GzipCodec.decompress(Data([0x00, 0x01, 0x02]), maxLength: 1024))
  }
}

final class AppDetailStackRouterTests: XCTestCase {
  func testNotificationPushPreservesPreviousDetailSoBackReturnsToIt() {
    let macA = UUID()
    let sessionA = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p1", displayName: "Session A", source: "herdr", profileID: macA))
    let sessionB = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p2", displayName: "Session B", source: "herdr", profileID: macA))

    let stack1 = AppDetailStackRouter.push(sessionA, onto: [])
    XCTAssertEqual(stack1, [sessionA])

    // Tapping a notification for Session B pushes on top instead of clearing Session A
    let stack2 = AppDetailStackRouter.push(sessionB, onto: stack1)
    XCTAssertEqual(stack2, [sessionA, sessionB])

    // Popping back returns to Session A, not directly to the session list
    var popped = stack2
    _ = popped.popLast()
    XCTAssertEqual(popped, [sessionA])
  }

  func testDuplicateTopIsNoOpAndRevisitingEarlierDetailAvoidsCycles() {
    let macA = UUID()
    let sessionA = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p1", displayName: "Session A", source: "herdr", profileID: macA))
    let sessionB = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p2", displayName: "Session B", source: "herdr", profileID: macA))
    let sessionBUpdatedTitle = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p2", displayName: "Session B (Done)", source: "herdr", profileID: macA))

    let initial = [sessionA, sessionB]
    // Tapping a notification for the already-visible session does not push a duplicate
    XCTAssertEqual(AppDetailStackRouter.push(sessionBUpdatedTitle, onto: initial), initial)

    // Tapping a notification for Session A while viewing Session B promotes A to top without cycling [A, B, A]
    let revisited = AppDetailStackRouter.push(sessionA, onto: initial)
    XCTAssertEqual(revisited, [sessionB, sessionA])
  }

  func testSupportsGlobalAndCrossMacDetailStackWithoutCollision() {
    let macA = UUID()
    let macB = UUID()
    let sessionAOnMacA = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p1", displayName: "Mac A Pane", source: "herdr", profileID: macA))
    let globalOnMacA = AppDetailRoute.globalChat(GlobalChatRoute(profileID: macA))
    // Same raw sessionID on a second Mac must remain a distinct route in the stack
    let sameIDOnMacB = AppDetailRoute.terminal(
      TerminalRoute.attach(sessionID: "herdr:w1:p1", displayName: "Mac B Pane", source: "herdr", profileID: macB))

    let s1 = AppDetailStackRouter.push(sessionAOnMacA, onto: [])
    let s2 = AppDetailStackRouter.push(globalOnMacA, onto: s1)
    let s3 = AppDetailStackRouter.push(sameIDOnMacB, onto: s2)
    XCTAssertEqual(s3, [sessionAOnMacA, globalOnMacA, sameIDOnMacB])
  }

  func testCapsStackDepthToMostRecentEntries() {
    let macA = UUID()
    var stack: [AppDetailRoute] = []
    for idx in 1...12 {
      let route = AppDetailRoute.terminal(
        TerminalRoute.attach(sessionID: "herdr:w1:p\(idx)", displayName: "S\(idx)", source: "herdr", profileID: macA))
      stack = AppDetailStackRouter.push(route, onto: stack)
    }
    XCTAssertEqual(stack.count, AppDetailStackRouter.maxDepth)
    XCTAssertEqual(stack.first?.id, "terminal:\(macA.uuidString):herdr:w1:p5")
    XCTAssertEqual(stack.last?.id, "terminal:\(macA.uuidString):herdr:w1:p12")
  }
}
