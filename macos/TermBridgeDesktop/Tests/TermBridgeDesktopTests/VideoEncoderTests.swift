import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import TermBridgeDesktop

final class VideoEncoderTests: XCTestCase {
    private func makeTestNV12Buffer(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(luma), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * (height / 2))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private final class PacketBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Data] = []
        func append(_ data: Data) { lock.lock(); items.append(data); lock.unlock() }
        var snapshot: [Data] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testHardwareEncoderProducesValidH264AndHEVCFramesWithConfigAndKeyframes() throws {
        for codec in [DesktopVideoCodec.h264, DesktopVideoCodec.hevc] {
            let box = PacketBox()
            let encoder = try HardwareVideoEncoder(
                width: 640,
                height: 360,
                fps: 60,
                bitrate: 2_500_000,
                preferredCodec: codec,
                generation: 7
            ) { frame in
                box.append(frame)
            }

            encoder.encode(imageBuffer: makeTestNV12Buffer(width: 640, height: 360, luma: 40), presentationTimeStamp: CMTime(value: 0, timescale: 60))
            encoder.encode(imageBuffer: makeTestNV12Buffer(width: 640, height: 360, luma: 120), presentationTimeStamp: CMTime(value: 1, timescale: 60))
            encoder.updateBitrate(1_200_000)
            encoder.requestKeyframe()
            encoder.encode(imageBuffer: makeTestNV12Buffer(width: 640, height: 360, luma: 210), presentationTimeStamp: CMTime(value: 2, timescale: 60))
            encoder.flush()
            encoder.close()

            let packets = box.snapshot

            XCTAssertEqual(packets.count, 3, "Expected 3 encoded frames for \(codec.name)")

            // Frame 0: keyframe + config
            let f0 = packets[0]
            XCTAssertEqual(f0[0], DesktopVideoFrameCodec.version)
            XCTAssertEqual(f0[1], encoder.codec.rawValue)
            XCTAssertNotEqual(f0[2] & DesktopVideoFrameCodec.flagKeyframe, 0)
            XCTAssertNotEqual(f0[2] & DesktopVideoFrameCodec.flagHasConfig, 0)
            let gen = (UInt16(f0[4]) << 8) | UInt16(f0[5])
            let w = (UInt16(f0[6]) << 8) | UInt16(f0[7])
            let h = (UInt16(f0[8]) << 8) | UInt16(f0[9])
            let codecLen = Int((UInt16(f0[18]) << 8) | UInt16(f0[19]))
            let descLen = Int((UInt16(f0[20]) << 8) | UInt16(f0[21]))
            XCTAssertEqual(gen, 7)
            XCTAssertEqual(w, 640)
            XCTAssertEqual(h, 360)
            XCTAssertGreaterThan(codecLen, 4)
            XCTAssertGreaterThan(descLen, 8)
            let codecStr = String(data: f0.subdata(in: 22..<(22 + codecLen)), encoding: .utf8) ?? ""
            if encoder.codec == .hevc {
                XCTAssertTrue(codecStr.hasPrefix("hvc1."), "Expected hvc1 prefix, got \(codecStr)")
            } else {
                XCTAssertTrue(codecStr.hasPrefix("avc1."), "Expected avc1 prefix, got \(codecStr)")
            }
            XCTAssertGreaterThan(f0.count, 22 + codecLen + descLen)

            // Frame 2: forced IDR keyframe
            let f2 = packets[2]
            XCTAssertNotEqual(f2[2] & DesktopVideoFrameCodec.flagKeyframe, 0)
            XCTAssertNotEqual(f2[2] & DesktopVideoFrameCodec.flagHasConfig, 0)
        }
    }
}
