import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

func jpeg(_ image: CGImage, quality: Double = 0.7) throws -> Data {
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw DesktopFailure("JPEG encoder unavailable")
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw DesktopFailure("JPEG encoding failed") }
    return bytes as Data
}

/// Legacy single-frame JPEG sink used for non-video RFB fallback clients.
final class DesktopFrameSink: NSObject, SCStreamOutput {
    private let lock = NSLock()
    private var active = true
    private var pending = false
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let emit: (CGImage) -> Void
    init(emit: @escaping (CGImage) -> Void) { self.emit = emit }
    func acknowledge() { lock.lock(); pending = false; lock.unlock() }
    func stop() { lock.lock(); active = false; lock.unlock() }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else { return }
        lock.lock(); let eligible = active && !pending; if eligible { pending = true }; lock.unlock()
        guard eligible else { return }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(ci, from: ci.extent) else { acknowledge(); return }
        emit(image)
    }
}

/// Zero-copy NV12 -> VideoToolbox sink bounded solely by local hardware encoder concurrency.
/// Never blocks on Host JSON ACKs, preventing startup-race deadlocks and 120/s IPC overhead;
/// network backpressure and delta-frame shedding are owned exclusively by Host `RemoteDesktopService`.
final class DesktopVideoSink: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var encodingInFlight = 0
    private let maxEncodingInFlight = 2
    private let encoder: HardwareVideoEncoder

    init(encoder: HardwareVideoEncoder) {
        self.encoder = encoder
    }

    func acknowledge() {
        // Legacy no-op kept for backwards compatibility with older Host ack messages.
    }

    private func finishEncode() {
        lock.lock()
        if encodingInFlight > 0 { encodingInFlight -= 1 }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        active = false
        lock.unlock()
        encoder.close()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else { return }
        lock.lock()
        guard active, encodingInFlight < maxEncodingInFlight else {
            lock.unlock()
            return
        }
        encodingInFlight += 1
        lock.unlock()
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        encoder.encode(imageBuffer: buffer, presentationTimeStamp: pts) { [weak self] in
            self?.finishEncode()
        }
    }
}

final class DesktopStreamDelegate: NSObject, SCStreamDelegate {
    let stopped: () -> Void
    init(stopped: @escaping () -> Void) { self.stopped = stopped }
    func stream(_ stream: SCStream, didStopWithError error: Error) { stopped() }
}

enum ProtectedSystemDialogDetector {
    /// macOS system agents that render TCC privacy / security alerts where synthetic CGEvent clicks are blocked by SIP.
    static let protectedOwners: Set<String> = [
        "UserNotificationCenter",
        "CoreServicesUIAgent",
        "SecurityAgent",
        "LocalAuthenticationUIAgent",
        "AuthorizationHost",
    ]

    static func windows(in displayBounds: CGRect) -> [(owner: String, rect: CGRect)] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var found: [(owner: String, rect: CGRect)] = []
        for win in raw {
            guard let owner = win[kCGWindowOwnerName as String] as? String,
                  protectedOwners.contains(owner) else { continue }
            let layer = win[kCGWindowLayer as String] as? Int ?? 0
            let alpha = win[kCGWindowAlpha as String] as? Double ?? 0
            guard layer >= 8, alpha > 0.01,
                  let dict = win[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width >= 160, rect.height >= 80,
                  rect.intersects(displayBounds) else { continue }
            found.append((owner: owner, rect: rect))
        }
        return found
    }

    static func detect(in displayBounds: CGRect) -> (active: Bool, owner: String?) {
        guard let first = windows(in: displayBounds).first else { return (false, nil) }
        return (true, first.owner)
    }

    static func hitOwner(at point: CGPoint, in displayBounds: CGRect) -> String? {
        for item in windows(in: displayBounds) {
            if item.rect.insetBy(dx: -8, dy: -8).contains(point) {
                return item.owner
            }
        }
        return nil
    }
}

@MainActor final class DesktopCapture {
    private var stream: SCStream?
    private var jpegSink: DesktopFrameSink?
    private var videoSink: DesktopVideoSink?
    private var videoEncoder: HardwareVideoEncoder?
    private var delegate: DesktopStreamDelegate?
    private var dialogMonitorTask: Task<Void, Never>?
    private var currentDisplay: SCDisplay?
    private var currentConfig: SCStreamConfiguration?
    private var currentMode = "jpeg"
    private(set) var geometry: DesktopGeometry?
    private(set) var generation = 0

    func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber { return lockedNum.boolValue }
        return false
    }

    func displays() -> [[String: Any]] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value, b = CGDisplayBounds(id)
            return ["id": id, "name": screen.localizedName, "x": b.minX, "y": b.minY,
                    "width": b.width, "height": b.height, "pixelWidth": CGDisplayPixelsWide(id),
                    "pixelHeight": CGDisplayPixelsHigh(id), "main": id == CGMainDisplayID()]
        }
    }

    private func scaledSize(displayID: CGDirectDisplayID, maxWidth: Int, evenAlign: Bool) -> (Int, Int) {
        let pixels = max(2, CGDisplayPixelsWide(displayID))
        let height = max(2, CGDisplayPixelsHigh(displayID))
        var w = min(pixels, maxWidth)
        var h = max(2, Int((Double(height) * Double(w) / Double(pixels)).rounded()))
        if evenAlign {
            w = max(2, w & ~1)
            h = max(2, h & ~1)
        }
        return (w, h)
    }

    private func configuration(displayID: UInt32?, maxWidth: Int, fps: Int, videoMode: Bool) async throws -> (SCContentFilter, SCStreamConfiguration, SCDisplay) {
        guard CGPreflightScreenCaptureAccess() else { throw DesktopFailure("Screen Recording permission is required for TermBridge Desktop") }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == (displayID ?? CGMainDisplayID()) }) else {
            throw DesktopFailure("No shareable display. Unlock the Mac and check Screen Recording permission, then reconnect")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let (w, h) = scaledSize(displayID: display.displayID, maxWidth: maxWidth, evenAlign: videoMode)
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.queueDepth = videoMode ? 2 : 3
        config.showsCursor = true
        config.capturesAudio = false
        if videoMode {
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.scalesToFit = true
        }
        return (filter, config, display)
    }

    func snapshot(displayID: UInt32?, maxWidth: Int) async throws -> [String: Any] {
        let requestedGeneration = generation
        let (filter, config, display) = try await configuration(displayID: displayID, maxWidth: maxWidth, fps: 1, videoMode: false)
        guard generation == requestedGeneration else { throw DesktopFailure("Desktop capture cancelled") }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard generation == requestedGeneration else { throw DesktopFailure("Desktop capture cancelled") }
        return ["displayId": display.displayID, "width": image.width, "height": image.height,
                "mime": "image/jpeg", "data": try jpeg(image).base64EncodedString()]
    }

    func start(
        displayID: UInt32?,
        maxWidth: Int,
        fps: Int,
        mode: String = "jpeg",
        codec: DesktopVideoCodec = .h264,
        bitrate: Int = 4_000_000,
        emit: @escaping ([String: Any]) -> Void,
        emitBinary: @escaping @Sendable (Data) -> Void
    ) async throws -> [String: Any] {
        let requestedGeneration = generation + 1
        await stop()
        guard generation == requestedGeneration else { throw DesktopFailure("Desktop capture cancelled") }
        let videoMode = (mode == "video")
        let (filter, config, display) = try await configuration(displayID: displayID, maxWidth: maxWidth, fps: fps, videoMode: videoMode)
        guard generation == requestedGeneration else { throw DesktopFailure("Desktop capture cancelled") }
        generation += 1
        let gen = generation
        geometry = DesktopGeometry(displayID: display.displayID, bounds: CGDisplayBounds(display.displayID))
        currentDisplay = display
        currentConfig = config
        currentMode = videoMode ? "video" : "jpeg"

        let delegate = DesktopStreamDelegate { emit(["event": "error", "generation": gen, "error": "Screen capture stopped; unlock the Mac and check permission"]) }
        let next = SCStream(filter: filter, configuration: config, delegate: delegate)
        let queue = DispatchQueue(label: "tb.desktop.frames", qos: .userInteractive)

        var activeCodecName: String?
        if videoMode {
            let encoder = try HardwareVideoEncoder(
                width: config.width,
                height: config.height,
                fps: fps,
                bitrate: bitrate,
                preferredCodec: codec,
                generation: gen,
                onFrame: emitBinary
            )
            let sink = DesktopVideoSink(encoder: encoder)
            try next.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
            videoEncoder = encoder
            videoSink = sink
            activeCodecName = encoder.codec.name
        } else {
            let output = DesktopFrameSink { image in
                do {
                    let bytes = try jpeg(image)
                    emit(["event": "frame", "generation": gen, "displayId": display.displayID,
                          "width": image.width, "height": image.height, "mime": "image/jpeg", "data": bytes.base64EncodedString()])
                } catch { emit(["event": "error", "generation": gen, "error": String(describing: error)]) }
            }
            try next.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            jpegSink = output
        }

        stream = next
        self.delegate = delegate
        do { try await next.startCapture() } catch { await stop(); throw error }
        guard generation == gen else { try? await next.stopCapture(); throw DesktopFailure("Desktop capture cancelled") }
        let displayBounds = CGDisplayBounds(display.displayID)
        let initialDialog = ProtectedSystemDialogDetector.detect(in: displayBounds)
        dialogMonitorTask?.cancel()
        dialogMonitorTask = Task { @MainActor [weak self] in
            var lastActive = initialDialog.active
            var lastOwner = initialDialog.owner
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self, self.generation == gen, self.stream != nil else { break }
                let state = ProtectedSystemDialogDetector.detect(in: displayBounds)
                if state.active != lastActive || (state.active && state.owner != lastOwner) {
                    lastActive = state.active
                    lastOwner = state.owner
                    var payload: [String: Any] = ["event": "system_dialog", "active": state.active ? 1 : 0]
                    if let owner = state.owner { payload["owner"] = owner }
                    emit(payload)
                }
            }
        }
        var info: [String: Any] = [
            "generation": gen,
            "displayId": display.displayID,
            "width": config.width,
            "height": config.height,
            "mode": currentMode,
            "fps": fps,
            "displays": displays(),
            "systemDialog": initialDialog.active ? 1 : 0,
        ]
        if let owner = initialDialog.owner {
            info["systemDialogOwner"] = owner
        }
        if let activeCodecName {
            info["codec"] = activeCodecName
            info["bitrate"] = bitrate
        }
        return info
    }

    func updateFPS(_ fps: Int) async throws -> [String: Any] {
        guard let stream, let config = currentConfig else { return ["fps": fps] }
        let clamped = max(1, min(60, fps))
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clamped))
        videoEncoder?.updateFPS(clamped)
        try await stream.updateConfiguration(config)
        return ["fps": clamped]
    }

    func updateMaxWidth(_ maxWidth: Int) async throws -> [String: Any] {
        guard let stream, let display = currentDisplay, let config = currentConfig else { return [:] }
        let (w, h) = scaledSize(displayID: display.displayID, maxWidth: maxWidth, evenAlign: currentMode == "video")
        if w == config.width && h == config.height {
            return ["width": w, "height": h]
        }
        config.width = w
        config.height = h
        try await stream.updateConfiguration(config)
        videoEncoder?.requestKeyframe()
        return ["width": w, "height": h]
    }

    func updateBitrate(_ bitrate: Int) {
        videoEncoder?.updateBitrate(bitrate)
    }

    func switchCodec(_ codec: DesktopVideoCodec) throws -> [String: Any] {
        guard let videoEncoder else { return ["codec": codec.name] }
        let active = try videoEncoder.switchCodec(codec)
        return ["codec": active]
    }

    func requestKeyframe() {
        videoEncoder?.emitKeyframeNow()
    }

    func acknowledge(_ value: Int) {
        guard value == generation else { return }
        jpegSink?.acknowledge()
        videoSink?.acknowledge()
    }

    func stop(timeoutMs: UInt64? = nil) async {
        generation += 1
        dialogMonitorTask?.cancel()
        dialogMonitorTask = nil
        let old = stream
        jpegSink?.stop(); videoSink?.stop()
        stream = nil; jpegSink = nil; videoSink = nil; videoEncoder = nil
        geometry = nil; currentDisplay = nil; currentConfig = nil
        if let old {
            if let timeoutMs {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { try? await old.stopCapture() }
                    group.addTask { try? await Task.sleep(nanoseconds: timeoutMs * 1_000_000) }
                    await group.next()
                    group.cancelAll()
                }
            } else {
                try? await old.stopCapture()
            }
        }
        delegate = nil
    }
}
