import XCTest
@testable import Termbridge

final class SharedIncomingPayloadTests: XCTestCase {
  func testSharedLinkCardNormalizesHostAndFormatting() {
    let xCard = SharedLinkCard(url: "https://www.x.com/KinGao476942/status/123456", title: "Kin")
    XCTAssertEqual(xCard.host, "x.com")
    XCTAssertEqual(xCard.displayTitle, "Kin")
    XCTAssertEqual(xCard.formattedInline, "Kin https://www.x.com/KinGao476942/status/123456")
    XCTAssertEqual(xCard.formattedBlock, "Kin\nhttps://www.x.com/KinGao476942/status/123456")

    let untitled = SharedLinkCard(url: "https://github.com/yunfengsay/termbridge")
    XCTAssertEqual(untitled.host, "github.com")
    XCTAssertEqual(untitled.displayTitle, "github.com")
    XCTAssertEqual(untitled.formattedInline, "https://github.com/yunfengsay/termbridge")
  }

  func testMergeSharedTextDeduplicatesURLAndExtractsEmbeddedLinks() {
    let existing = [SharedLinkCard(url: "https://x.com/user/status/999", title: "Post")]
    let dup = SharedIncomingPayload.mergeSharedText(
      "https://x.com/user/status/999/",
      existingLinks: existing
    )
    XCTAssertEqual(dup.text, "")
    XCTAssertEqual(dup.links.count, 1)

    let extracted = SharedIncomingPayload.mergeSharedText(
      "看看这条推文 https://x.com/leaf_sanren/status/42 很有意思",
      existingLinks: [],
      fallbackTitle: "Leaf"
    )
    XCTAssertEqual(extracted.links.count, 1)
    XCTAssertEqual(extracted.links.first?.url, "https://x.com/leaf_sanren/status/42")
    XCTAssertEqual(extracted.links.first?.title, "Leaf")
    XCTAssertTrue(extracted.text.contains("看看这条推文"))
    XCTAssertTrue(extracted.text.contains("很有意思"))
    XCTAssertFalse(extracted.text.contains("https://"))
  }

  func testShareDeepLinkBuildsAndParsesInboxAndInlineURLs() throws {
    let id = UUID()
    let inboxURL = try XCTUnwrap(ShareDeepLink.buildURL(id: id))
    let parsedInbox = try XCTUnwrap(ShareDeepLink(url: inboxURL))
    XCTAssertEqual(parsedInbox.payloadID, id)
    XCTAssertNil(parsedInbox.inlinePayload)

    let fallback = SharedIncomingPayload(
      text: "帮我分析",
      links: [SharedLinkCard(url: "https://x.com/demo/status/1", title: "Demo")]
    )
    let inlineURL = try XCTUnwrap(ShareDeepLink.buildURL(id: nil, fallbackPayload: fallback))
    let parsedInline = try XCTUnwrap(ShareDeepLink(url: inlineURL))
    XCTAssertNil(parsedInline.payloadID)
    XCTAssertEqual(parsedInline.inlinePayload?.text, "帮我分析")
    XCTAssertEqual(parsedInline.inlinePayload?.links.first?.url, "https://x.com/demo/status/1")
    XCTAssertEqual(parsedInline.inlinePayload?.links.first?.title, "Demo")

    XCTAssertNil(ShareDeepLink(url: try XCTUnwrap(URL(string: "termbridge://session?id=abc"))))
    XCTAssertNil(ShareDeepLink(url: try XCTUnwrap(URL(string: "termbridge://share"))))
  }

  func testSharedInboxStoreRoundTripAndConsumption() throws {
    let tempBase = FileManager.default.temporaryDirectory
      .appendingPathComponent("SharedInboxStoreTests-\(UUID().uuidString)", isDirectory: true)
    let inboxRoot = tempBase.appendingPathComponent("Inbox", isDirectory: true)
    let stagingRoot = tempBase.appendingPathComponent("Staging", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let id = UUID()
    let (_, filesDir) = try SharedInboxStore.prepareDirectory(for: id, inboxRoot: inboxRoot)
    let sampleFile = filesDir.appendingPathComponent("1-shot.jpg")
    try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: sampleFile)

    let payload = SharedIncomingPayload(
      id: id,
      text: "截了个图",
      links: [SharedLinkCard(url: "https://x.com/a/status/7", title: "A")],
      files: [
        SharedFileItem(
          fileName: "shot.jpg",
          relativePath: "files/1-shot.jpg",
          mimeType: "image/jpeg",
          isImage: true,
          byteCount: 4
        )
      ]
    )
    try SharedInboxStore.save(payload, inboxRoot: inboxRoot)

    let taken = try XCTUnwrap(
      SharedInboxStore.takePayload(id: id, inboxRoot: inboxRoot, stagingRoot: stagingRoot)
    )
    XCTAssertEqual(taken.id, id)
    XCTAssertEqual(taken.text, "截了个图")
    XCTAssertEqual(taken.links.first?.url, "https://x.com/a/status/7")
    XCTAssertEqual(taken.resolvedImageFileURLs.count, 1)
    XCTAssertTrue(FileManager.default.fileExists(atPath: taken.resolvedImageFileURLs[0].path))

    // Consuming a second time returns nil so the same share is never re-delivered.
    XCTAssertNil(SharedInboxStore.takePayload(id: id, inboxRoot: inboxRoot, stagingRoot: stagingRoot))
    XCTAssertNil(SharedInboxStore.takeLatestPending(inboxRoot: inboxRoot, stagingRoot: stagingRoot))
  }

  func testComposerAndGlobalFormattingWithShareCards() {
    let card = SharedLinkCard(url: "https://x.com/a/status/1", title: "Kin")
    let terminalMsg = ComposerPayload.build(
      draft: "分析一下",
      links: [card],
      references: [.init(path: "/tmp/a.jpg", isImage: true)]
    )
    XCTAssertEqual(terminalMsg, "分析一下 Kin https://x.com/a/status/1 [Image: /tmp/a.jpg]")

    let linkOnlyTerminal = ComposerPayload.build(draft: "", links: [card], references: [])
    XCTAssertEqual(linkOnlyTerminal, "Kin https://x.com/a/status/1")

    let globalMsg = SharedIncomingPayload.composeGlobalMessage(
      draft: "总结这个",
      links: [card],
      hasImages: false
    )
    XCTAssertEqual(globalMsg, "总结这个\n\nKin\nhttps://x.com/a/status/1")

    let globalImageOnly = SharedIncomingPayload.composeGlobalMessage(
      draft: "",
      links: [],
      hasImages: true
    )
    XCTAssertEqual(globalImageOnly, "请帮我看看附上的图片。")
  }
}
