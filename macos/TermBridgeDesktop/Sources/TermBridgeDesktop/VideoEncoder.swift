import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum DesktopVideoCodec: UInt8, Sendable {
    case h264 = 1
    case hevc = 2

    var name: String {
        switch self {
        case .h264: return "h264"
        case .hevc: return "hevc"
        }
    }

    var cmCodecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }

    static func parse(_ raw: String?) -> DesktopVideoCodec {
        if raw?.lowercased() == "hevc" || raw?.lowercased() == "h265" { return .hevc }
        return .h264
    }
}

/// Self-contained binary framing (`desktop-video-v1`) shared by Helper -> Host -> Client decoders.
/// Layout:
///   [0]      version = 1
///   [1]      codec (1=h264, 2=hevc)
///   [2]      flags (bit0=keyframe, bit1=hasConfig)
///   [3]      reserved = 0
///   [4..5]   generation (UInt16BE)
///   [6..7]   width (UInt16BE)
///   [8..9]   height (UInt16BE)
///   [10..13] frameSeq (UInt32BE)
///   [14..17] ptsUs (UInt32BE, relative microseconds)
///   [18..19] codecStrLen (UInt16BE)
///   [20..21] descLen (UInt16BE)
///   [22..]   codecStr UTF-8 + description (avcC/hvcC) + AVCC/HVCC sample payload
enum DesktopVideoFrameCodec {
    static let version: UInt8 = 1
    static let flagKeyframe: UInt8 = 1 << 0
    static let flagHasConfig: UInt8 = 1 << 1
    static let headerSize = 22

    static func pack(
        codec: DesktopVideoCodec,
        isKeyframe: Bool,
        generation: Int,
        width: Int,
        height: Int,
        frameSeq: UInt32,
        ptsUs: UInt32,
        codecString: String?,
        description: Data?,
        sample: Data
    ) -> Data {
        let codecBytes = (codecString ?? "").data(using: .utf8) ?? Data()
        let descBytes = description ?? Data()
        let hasConfig = !codecBytes.isEmpty && !descBytes.isEmpty
        let flags: UInt8 = (isKeyframe ? flagKeyframe : 0) | (hasConfig ? flagHasConfig : 0)

        var out = Data(capacity: headerSize + (hasConfig ? codecBytes.count + descBytes.count : 0) + sample.count)
        out.append(version)
        out.append(codec.rawValue)
        out.append(flags)
        out.append(0)
        appendUInt16BE(&out, UInt16(clamping: max(0, generation)))
        appendUInt16BE(&out, UInt16(clamping: max(0, width)))
        appendUInt16BE(&out, UInt16(clamping: max(0, height)))
        appendUInt32BE(&out, frameSeq)
        appendUInt32BE(&out, ptsUs)
        appendUInt16BE(&out, hasConfig ? UInt16(clamping: codecBytes.count) : 0)
        appendUInt16BE(&out, hasConfig ? UInt16(clamping: descBytes.count) : 0)
        if hasConfig {
            out.append(codecBytes)
            out.append(descBytes)
        }
        out.append(sample)
        return out
    }

    static func codecString(for codec: DesktopVideoCodec, description: Data) -> String {
        switch codec {
        case .h264:
            if description.count >= 4 {
                return String(format: "avc1.%02x%02x%02x", description[1], description[2], description[3])
            }
            return "avc1.64002a"
        case .hevc:
            // RFC 6381 / ISO 14496-15 hvcC header is >= 13 bytes:
            // [1]: profile_space(2) | tier_flag(1) | profile_idc(5)
            // [2..5]: profile_compatibility_flags (32-bit, bit-reversed in codec string)
            // [6..11]: constraint_indicator_flags (6 bytes, trailing zeros trimmed)
            // [12]: general_level_idc
            guard description.count >= 13 else { return "hvc1.1.6.L120.90" }
            let b1 = description[1]
            let spaceBits = (b1 >> 6) & 0x03
            let tierFlag = (b1 >> 5) & 0x01
            let profileIdc = b1 & 0x1F
            let spaceStr: String = switch spaceBits {
            case 1: "A"
            case 2: "B"
            case 3: "C"
            default: ""
            }
            let compat = (UInt32(description[2]) << 24)
                | (UInt32(description[3]) << 16)
                | (UInt32(description[4]) << 8)
                | UInt32(description[5])
            var reversedCompat: UInt32 = 0
            for bit in 0..<32 {
                if (compat & (1 << bit)) != 0 {
                    reversedCompat |= (1 << (31 - bit))
                }
            }
            let tierStr = tierFlag == 0 ? "L" : "H"
            let levelIdc = description[12]
            var constraints = Array(description[6...11])
            while constraints.count > 1 && constraints.last == 0 {
                constraints.removeLast()
            }
            let constraintStr = constraints.map { String(format: "%X", $0) }.joined(separator: ".")
            return "hvc1.\(spaceStr)\(profileIdc).\(String(reversedCompat, radix: 16, uppercase: true)).\(tierStr)\(levelIdc).\(constraintStr)"
        }
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

/// Hardware-accelerated low-latency VideoToolbox H.264 / HEVC encoder for Apple Silicon & Intel Macs.
/// Zero-copy NV12 CVPixelBuffer input, 0 B-frames, low-latency rate control + DataRateLimits anti-spike clamping.
final class HardwareVideoEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var width: Int
    private var height: Int
    private var fps: Int
    private var bitrate: Int
    private(set) var codec: DesktopVideoCodec
    private var generation: Int
    private var frameSeq: UInt32 = 0
    private var firstPtsSeconds: Double?
    private var lastPixelBuffer: CVImageBuffer?
    private var lastPts: CMTime = .zero
    private var forceNextKeyframe = true
    private var closed = false
    private let onFrame: @Sendable (Data) -> Void

    private static let cachedSupportedCodecs: [String] = {
        var result: [String] = []
        if canCreate(codec: .hevc) { result.append("hevc") }
        if canCreate(codec: .h264) { result.append("h264") }
        return result
    }()

    static func supportedCodecNames() -> [String] {
        cachedSupportedCodecs
    }

    private static func canCreate(codec: DesktopVideoCodec) -> Bool {
        var probe: VTCompressionSession?
        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 320, height: 180, codecType: codec.cmCodecType,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &probe
        )
        if let probe { VTCompressionSessionInvalidate(probe) }
        return status == noErr
    }

    init(
        width: Int,
        height: Int,
        fps: Int,
        bitrate: Int,
        preferredCodec: DesktopVideoCodec,
        generation: Int,
        onFrame: @escaping @Sendable (Data) -> Void
    ) throws {
        self.width = max(2, width & ~1)
        self.height = max(2, height & ~1)
        self.fps = max(1, min(60, fps))
        self.bitrate = max(500_000, min(20_000_000, bitrate))
        self.codec = preferredCodec
        self.generation = generation
        self.onFrame = onFrame
        try recreateSessionLocked(allowFallbackToH264: true)
    }

    deinit {
        close()
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    /// Forces an IDR keyframe and immediately re-encodes the most recent captured pixel buffer
    /// so static/idle desktops respond to keyframe or codec-switch requests within milliseconds.
    func emitKeyframeNow() {
        lock.lock()
        forceNextKeyframe = true
        guard !closed, let buffer = lastPixelBuffer else {
            lock.unlock()
            return
        }
        let nextPts = lastPts.isNumeric
            ? CMTimeAdd(lastPts, CMTime(value: 1, timescale: 1000))
            : CMTime(value: 1, timescale: 1000)
        lock.unlock()
        encode(imageBuffer: buffer, presentationTimeStamp: nextPts)
    }

    func switchCodec(_ nextCodec: DesktopVideoCodec) throws -> String {
        lock.lock()
        guard !closed else {
            let name = codec.name
            lock.unlock()
            return name
        }
        if codec != nextCodec {
            codec = nextCodec
            do {
                try recreateSessionLocked(allowFallbackToH264: false)
            } catch {
                lock.unlock()
                throw error
            }
        } else {
            forceNextKeyframe = true
        }
        let activeName = codec.name
        let buffer = lastPixelBuffer
        let nextPts = lastPts.isNumeric
            ? CMTimeAdd(lastPts, CMTime(value: 1, timescale: 1000))
            : CMTime(value: 1, timescale: 1000)
        lock.unlock()
        if let buffer {
            encode(imageBuffer: buffer, presentationTimeStamp: nextPts)
        }
        return activeName
    }

    func updateBitrate(_ nextBitrate: Int) {
        let clamped = max(500_000, min(20_000_000, nextBitrate))
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let session else { return }
        bitrate = clamped
        applyBitratePropertiesLocked(session)
    }

    func updateFPS(_ nextFPS: Int) {
        let clamped = max(1, min(60, nextFPS))
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let session else { return }
        fps = clamped
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: clamped))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: clamped * 4))
    }

    func encode(imageBuffer: CVImageBuffer, presentationTimeStamp: CMTime, onComplete: (@Sendable () -> Void)? = nil) {
        let bufWidth = max(2, CVPixelBufferGetWidth(imageBuffer) & ~1)
        let bufHeight = max(2, CVPixelBufferGetHeight(imageBuffer) & ~1)

        lock.lock()
        if closed { lock.unlock(); onComplete?(); return }
        if bufWidth != width || bufHeight != height || session == nil {
            width = bufWidth
            height = bufHeight
            try? recreateSessionLocked(allowFallbackToH264: true)
        }
        guard let activeSession = session else { lock.unlock(); onComplete?(); return }
        let shouldForceKey = forceNextKeyframe
        forceNextKeyframe = false
        let currentCodec = codec
        let currentGen = generation
        let currentW = width
        let currentH = height
        let ptsSec = presentationTimeStamp.isNumeric ? CMTimeGetSeconds(presentationTimeStamp) : 0
        if firstPtsSeconds == nil { firstPtsSeconds = ptsSec }
        let relUs = UInt32(truncatingIfNeeded: max(0, Int64(((ptsSec - (firstPtsSeconds ?? ptsSec)) * 1_000_000.0).rounded())))
        let pts = presentationTimeStamp.isNumeric ? presentationTimeStamp : CMTime(value: Int64(relUs), timescale: 1_000_000)
        lastPixelBuffer = imageBuffer
        lastPts = pts
        lock.unlock()

        let frameProps: CFDictionary? = shouldForceKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        let status = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            defer { onComplete?() }
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncodedSample(
                sampleBuffer,
                codec: currentCodec,
                generation: currentGen,
                width: currentW,
                height: currentH,
                ptsUs: relUs
            )
        }
        if status != noErr {
            lock.lock()
            forceNextKeyframe = true
            lock.unlock()
            onComplete?()
        }
    }

    func flush() {
        lock.lock()
        let active = session
        lock.unlock()
        if let active {
            VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
        }
    }

    func close() {
        lock.lock()
        closed = true
        let active = session
        session = nil
        lastPixelBuffer = nil
        lock.unlock()
        if let active {
            VTCompressionSessionInvalidate(active)
        }
    }

    private func handleEncodedSample(
        _ sampleBuffer: CMSampleBuffer,
        codec: DesktopVideoCodec,
        generation: Int,
        width: Int,
        height: Int,
        ptsUs: UInt32
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &pointer
        ) == kCMBlockBufferNoErr, let pointer, totalLen > 0 else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        var codecString: String?
        var descriptionData: Data?
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let exts = CMFormatDescriptionGetExtensions(formatDesc) as? [String: Any],
           let atoms = exts[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] {
            let atomKey = codec == .hevc ? "hvcC" : "avcC"
            if let desc = atoms[atomKey] as? Data, !desc.isEmpty {
                descriptionData = desc
                codecString = DesktopVideoFrameCodec.codecString(for: codec, description: desc)
            }
        }

        let sampleData = Data(bytes: pointer, count: totalLen)
        lock.lock()
        if closed { lock.unlock(); return }
        frameSeq &+= 1
        let seq = frameSeq
        lock.unlock()

        let packed = DesktopVideoFrameCodec.pack(
            codec: codec,
            isKeyframe: isKeyframe,
            generation: generation,
            width: width,
            height: height,
            frameSeq: seq,
            ptsUs: ptsUs,
            codecString: codecString,
            description: descriptionData,
            sample: sampleData
        )
        onFrame(packed)
    }

    private func recreateSessionLocked(allowFallbackToH264: Bool) throws {
        if let old = session {
            VTCompressionSessionInvalidate(old)
            session = nil
        }
        let candidates: [DesktopVideoCodec] = (codec == .hevc && allowFallbackToH264) ? [.hevc, .h264] : [codec]
        var lastError: OSStatus = noErr
        for candidate in candidates {
            var created: VTCompressionSession?
            let spec: [String: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true,
            ]
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: candidate.cmCodecType,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created
            )
            if status == noErr, let created {
                codec = candidate
                configurePropertiesLocked(created)
                VTCompressionSessionPrepareToEncodeFrames(created)
                session = created
                forceNextKeyframe = true
                return
            }
            lastError = status
        }
        throw DesktopFailure("VideoToolbox encoder creation failed (\(lastError))")
    }

    private func configurePropertiesLocked(_ session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 4))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 4.0))
        if codec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        applyBitratePropertiesLocked(session)
    }

    private func applyBitratePropertiesLocked(_ session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Cap 1-second burst to 1.5x average bitrate to prevent hevc_videotoolbox scrolling bitrate spikes.
        let maxBytesPerSec = max(125_000, Int(Double(bitrate) / 8.0 * 1.5))
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }
}
