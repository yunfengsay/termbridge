// Real WebKit + encrypted desktop protocol against a disposable, synthetic Host.
// No screen capture, OS input, user Host or system screen-sharing connection.
import { WebSocketServer } from 'ws';
import { createHmac, randomUUID } from 'node:crypto';
import { mkdtempSync, appendFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn, execFileSync } from 'node:child_process';
import sharp from 'sharp';
import { encodeControl, parseFrame, FrameType } from '../../../packages/protocol/src/index.js';
import { RemoteDesktopService } from '../../../packages/host/src/remoteDesktop/service.js';
import type { DesktopEvent } from '../../../packages/host/src/remoteDesktop/native.js';

const secret = 'mac-desktop-fixture-secret';
const folder = mkdtempSync(join(tmpdir(), 'tb-mac-desktop-'));
const audit = join(folder, 'audit.jsonl');
const videoAudit = join(folder, 'video-audit.jsonl');
const jpeg = await sharp({ create: { width: 1280, height: 720, channels: 3, background: '#2383c5' } }).jpeg().toBuffer();

// Generate one real Apple Silicon VideoToolbox HEVC keyframe (#2383c5 blue, 1280x720) in desktop-video-v1 format!
const hevcBase64 = execFileSync('/usr/bin/swift', ['-e', `
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
var s: VTCompressionSession?
let spec: [String: Any] = [
  kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
  kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true
]
precondition(VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr)
let enc = s!
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 3_000_000))
VTCompressionSessionPrepareToEncodeFrames(enc)
var pb: CVPixelBuffer?
CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
let buf = pb!
CVPixelBufferLockBaseAddress(buf, [])
// #2383c5 in BT.709 video-range YUV ≈ Y=115, Cb=175, Cr=85
memset(CVPixelBufferGetBaseAddressOfPlane(buf, 0), 115, CVPixelBufferGetBytesPerRowOfPlane(buf, 0) * 720)
let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!.assumingMemoryBound(to: UInt8.self)
for i in stride(from: 0, to: CVPixelBufferGetBytesPerRowOfPlane(buf, 1) * 360 - 1, by: 2) { uv[i] = 175; uv[i + 1] = 85 }
CVPixelBufferUnlockBaseAddress(buf, [])
var out = Data()
let sem = DispatchSemaphore(value: 0)
VTCompressionSessionEncodeFrame(enc, imageBuffer: buf, presentationTimeStamp: CMTime(value: 0, timescale: 60), duration: .invalid, frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil) { st, _, sb in
  defer { sem.signal() }
  guard st == noErr, let sb, let fmt = CMSampleBufferGetFormatDescription(sb), let db = CMSampleBufferGetDataBuffer(sb),
        let exts = CMFormatDescriptionGetExtensions(fmt) as? [String: Any],
        let atoms = exts[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
        let desc = atoms["hvcC"] as? Data else { return }
  let b1 = desc[1]
  let compat = (UInt32(desc[2]) << 24) | (UInt32(desc[3]) << 16) | (UInt32(desc[4]) << 8) | UInt32(desc[5])
  var rev: UInt32 = 0
  for bit in 0..<32 { if (compat & (1 << bit)) != 0 { rev |= (1 << (31 - bit)) } }
  var cons = Array(desc[6...11]); while cons.count > 1 && cons.last == 0 { cons.removeLast() }
  let codecStr = "hvc1.\\(b1 & 0x1f).\\(String(rev, radix: 16, uppercase: true)).\\(((b1 >> 5) & 1) == 0 ? "L" : "H")\\(desc[12]).\\(cons.map { String(format: "%X", $0) }.joined(separator: "."))"
  let codecData = codecStr.data(using: .utf8)!
  var len = 0; var ptr: UnsafeMutablePointer<Int8>?
  CMBlockBufferGetDataPointer(db, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
  let sample = Data(bytes: ptr!, count: len)
  func u16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
  func u32(_ v: UInt32) -> [UInt8] { [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
  out.append(contentsOf: [1, 2, 3, 0] + u16(4) + u16(1280) + u16(720) + u32(1) + u32(0) + u16(UInt16(codecData.count)) + u16(UInt16(desc.count)))
  out.append(codecData); out.append(desc); out.append(sample)
}
VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
sem.wait()
VTCompressionSessionInvalidate(enc)
print(out.base64EncodedString(), terminator: "")
`], { encoding: 'utf8' });
const hevcFrame = Buffer.from(hevcBase64, 'base64');
if (hevcFrame.length < 40) throw new Error('Failed to encode real VideoToolbox HEVC test frame');

const server = new WebSocketServer({ host: '127.0.0.1', port: 0 });
await new Promise<void>(resolve => server.once('listening', resolve));
const sessions = new Set<RemoteDesktopService>();
server.on('connection', socket => {
  const nonce = randomUUID(); let authenticated = false;
  let service: RemoteDesktopService | undefined;
  socket.send(encodeControl({ t: 'auth_challenge', required: true, nonce }));
  socket.on('message', bytes => {
    const frame = parseFrame(Buffer.from(bytes as Buffer));
    if (frame.type !== FrameType.Control) return;
    const message = frame.msg;
    if (message.t === 'auth_response') {
      authenticated = message.mac === createHmac('sha256', secret).update(nonce).digest('hex');
      if (!authenticated) socket.close();
    } else if (authenticated && message.t === 'hello') {
      const hostId = message.hostId!;
      const isVideoHost = hostId === 'desktop-video';
      const targetAudit = isVideoHost ? videoAudit : audit;
      const record = (op: string, args = {}) => appendFileSync(targetAudit, JSON.stringify({ hostId, op, args }) + '\n');
      const native = {
        onEvent: undefined as ((event: DesktopEvent) => void) | undefined,
        onBinaryFrame: undefined as ((frame: Buffer) => void) | undefined,
        async request(op: string, args?: Record<string, unknown>) {
          record(op, args);
          if (op === 'status') {
            return { ok: true, data: { screenRecording: true, screenLocked: false, videoCodecs: isVideoHost ? ['hevc', 'h264'] : [] } };
          }
          if (op === 'start') {
            if (isVideoHost && args?.mode === 'video') {
              setTimeout(() => native.onBinaryFrame?.(hevcFrame), 50);
              return { ok: true, data: { generation: 4, width: 1280, height: 720, displayId: 3, mode: 'video', codec: 'hevc', fps: args.fps ?? 60, bitrate: 4_000_000 } };
            }
            setTimeout(() => native.onEvent?.({ event: 'frame', generation: 4, width: 1280, height: 720, data: jpeg.toString('base64') }), 50);
            return { ok: true, data: { generation: 4, width: 1280, height: 720, displayId: 3 } };
          }
          return { ok: true, data: { displays: [{ id: 3, name: 'Fixture display' }] } };
        },
        async reset() { record('stop'); }, async close() {},
      };
      service = new RemoteDesktopService(native, { hostId, secret: () => secret,
        send: (_, message) => { if (socket.readyState === 1) socket.send(encodeControl(message)); } });
      sessions.add(service);
    } else if (authenticated) service?.handle(1, message);
  });
  socket.on('close', () => { if (service) { service.drop(1); void service.close(); sessions.delete(service); } });
});
try {
  const address = server.address();
  if (!address || typeof address === 'string') throw new Error('No fixture listener');
  const child = spawn('/usr/bin/swift', ['test', '--package-path', 'macos/TermBridgeControlCenter', '--filter', 'MacRemoteDesktopTests'], {
    env: { ...process.env, TB_MACOS_DESKTOP_RELAY: `ws://127.0.0.1:${address.port}`, TB_MACOS_DESKTOP_AUDIT: audit, TB_MACOS_DESKTOP_VIDEO_AUDIT: videoAudit }, stdio: 'inherit',
  });
  const exit = await new Promise<number | null>((resolve, reject) => { child.once('error', reject); child.once('exit', resolve); });
  if (exit !== 0) throw new Error(`Desktop viewer acceptance failed; evidence: ${folder}`);
  console.log(`PASS: encrypted WebKit desktop (RFB + real VideoToolbox HEVC), pixels, input, target ownership and teardown. Evidence: ${folder}`);
} finally {
  await Promise.all([...sessions].map(session => session.close()));
  for (const socket of server.clients) socket.terminate();
  await new Promise<void>(resolve => server.close(() => resolve()));
}
