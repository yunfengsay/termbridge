import CoreTransferable
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Serial image/video/file preparation bounds peak decode & transcode memory across a multi-pick.
actor TerminalAttachmentReader {
  static let shared = TerminalAttachmentReader()
  func read(_ url: URL, forceImage: Bool = false, forceVideo: Bool = false) async throws -> PreparedAttachment {
    try Task.checkCancellation()
    return try await AttachmentPreparation.readMedia(url, forceImage: forceImage, forceVideo: forceVideo)
  }
  func imageData(_ data: Data) throws -> PreparedAttachment {
    try Task.checkCancellation()
    return try autoreleasepool { try AttachmentPreparation.imageData(data) }
  }
}

struct TerminalMediaTransfer: Transferable {
  let attachment: PreparedAttachment
  static var transferRepresentation: some TransferRepresentation {
    // Keep `.image` before `.movie` so iPhone Live Photos import as crisp JPEG images,
    // while videos and screen recordings fall through cleanly to `.movie`.
    FileRepresentation(importedContentType: .image) { received in
      let attachment = try await TerminalAttachmentReader.shared.read(received.file, forceImage: true)
      return TerminalMediaTransfer(attachment: attachment)
    }
    FileRepresentation(importedContentType: .movie) { received in
      let attachment = try await TerminalAttachmentReader.shared.read(received.file, forceVideo: true)
      return TerminalMediaTransfer(attachment: attachment)
    }
  }
}

struct TerminalPhotoTransfer: Transferable {
  let attachment: PreparedAttachment
  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .image) { received in
      // The provider's temporary URL stays valid until this import completes.
      let attachment = try await TerminalAttachmentReader.shared.read(received.file, forceImage: true)
      return TerminalPhotoTransfer(attachment: attachment)
    }
  }
}

extension PhotosPickerItem {
  var isVideoSelectionHint: Bool {
    let hasMovie = supportedContentTypes.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
    let hasImage = supportedContentTypes.contains { $0.conforms(to: .image) }
    return hasMovie && !hasImage
  }
}
