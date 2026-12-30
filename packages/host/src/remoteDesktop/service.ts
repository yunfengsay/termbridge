import { acceptDesktop, desktopBytes, type ControlMessage, type DesktopCipher, type DesktopOpen, type DesktopPacket } from '@termbridge/protocol';
import type { ToolResponse } from '../bridge.js';
import { NativeDesktop, type DesktopEvent } from './native.js';
import { DesktopRfb } from './rfb.js';
import { SystemSharing } from './systemSharing.js';
import { randomUUID } from 'node:crypto';

type NativeDesktopLike = Pick<NativeDesktop, 'request' | 'onEvent' | 'close' | 'reset'> & {
  onBinaryFrame?: (frame: Buffer) => void;
};

type Session = {
  clientId: number; deviceId: string; id: string; cipher: DesktopCipher; receive: Promise<void>; send: Promise<void>;
  system?: SystemSharing; rfb?: DesktopRfb; generation?: number; displayId?: number; pendingFrame?: DesktopEvent;
  queuedIn: number; queuedOut: number; lastSeen: number; started: boolean;
  streaming?: boolean; flowControl?: boolean;
  videoMode?: boolean; videoCodec?: 'hevc' | 'h264'; videoFps?: number; videoMaxWidth?: number; videoBitrate?: number;
  startingVideo?: boolean; pendingVideoFrames?: Buffer[];
  videoInFlight: number; videoNeedsKeyframe: boolean; videoKeyframeRequested: boolean;
  videoDrops: number; smoothedRttMs: number; lastAbrAt: number;
  pointerMoveInFlight: boolean; pendingPointerMove?: { x: number; y: number };
  acks: Map<number, { resolve: () => void; reject: (error: Error) => void; promise: Promise<void>; timer: NodeJS.Timeout; sentAt: number }>;
};
const encoder = new TextEncoder();

function parseRequestedCodecs(raw: unknown): Array<'hevc' | 'h264'> {
  if (!Array.isArray(raw)) return [];
  const out: Array<'hevc' | 'h264'> = [];
  for (const item of raw) {
    if (item === 'hevc' || item === 'h264') {
      if (!out.includes(item)) out.push(item);
    }
  }
  return out;
}

function clampInt(value: unknown, fallback: number, min: number, max: number): number {
  const n = typeof value === 'number' && Number.isFinite(value) ? Math.round(value) : fallback;
  return Math.max(min, Math.min(max, n));
}

function videoBitrateBounds(codec: 'hevc' | 'h264', fps: number, maxWidth = 1920): { initial: number; min: number; max: number } {
  const h264Factor = codec === 'hevc' ? 1 : 1.3;
  const pixelFactor = Math.max(0.75, Math.min(2.1, maxWidth / 1920));
  const cap = (value: number) => Math.min(14_000_000, Math.round(value * h264Factor * pixelFactor));
  if (fps <= 15) {
    return {
      initial: cap(900_000),
      min: 400_000,
      max: cap(2_000_000),
    };
  }
  if (fps <= 30) {
    return {
      initial: cap(2_200_000),
      min: 700_000,
      max: cap(5_200_000),
    };
  }
  return {
    initial: cap(3_200_000),
    min: 950_000,
    max: cap(7_500_000),
  };
}

type ActiveVideoState = {
  generation: number;
  displayId: number;
  width: number;
  height: number;
  codec: 'hevc' | 'h264';
  fps: number;
  maxWidth: number;
  bitrate: number;
  displays?: unknown[];
  accessibility: boolean;
  systemDialog?: { active: boolean; owner?: string };
};

/** Multi-viewer hardware video fan-out with clean input handover and bounded per-viewer queues. */
export class RemoteDesktopService {
  private sessions = new Map<number, Session>();
  private openingClients = new Map<number, number>();
  private activeVideo?: ActiveVideoState;
  private startingVideo = false;
  private pendingVideoFrames: Buffer[] = [];
  private startLock: Promise<void> = Promise.resolve();
  private inputOwnerClientId?: number;
  private epoch = 0;
  private closed = false;
  private retiring: Promise<void> = Promise.resolve();
  private seen = new Map<string, number>();
  private watchdog: NodeJS.Timeout;
  private attention?: { id: string; title: string; displayId: number; region: Record<string, number>; expiresAt: number; deviceId?: string; shown?: boolean; notified?: boolean };
  private subscribers = new Map<number, { deviceId: string; foreground: boolean }>();
  constructor(private readonly native: NativeDesktopLike, private readonly options: {
    systemSharing?: () => SystemSharing; hostId: string; secret: () => string | undefined; send: (clientId: number, message: ControlMessage) => void;
    /** Resolves only after the transport accepts this packet, propagating backpressure to capture. */
    sendData?: (clientId: number, message: DesktopPacket) => Promise<void>;
  }) {
    native.onEvent = event => this.onNative(event);
    native.onBinaryFrame = frame => this.onNativeVideo(frame);
    this.watchdog = setInterval(() => {
      const now = Date.now();
      for (const session of [...this.sessions.values()]) {
        if (now - session.lastSeen > 20_000) this.drop(session.clientId, 'Desktop connection expired');
      }
    }, 5_000); this.watchdog.unref();
  }

  private isActive(session: Session): boolean {
    return this.sessions.get(session.clientId) === session;
  }

  private anyNativeSession(): boolean {
    for (const s of this.sessions.values()) {
      if (s.started && !s.system) return true;
    }
    return false;
  }

  private anyVideoSession(): boolean {
    for (const s of this.sessions.values()) {
      if (s.started && s.videoMode) return true;
    }
    return false;
  }

  private dropOtherSessions(keepClientId: number, reason: string): void {
    for (const cid of [...this.sessions.keys()]) {
      if (cid !== keepClientId) this.drop(cid, reason);
    }
  }

  private claimInputOwner(session: Session): void {
    if (this.inputOwnerClientId !== undefined && this.inputOwnerClientId !== session.clientId) {
      void this.native.request('release');
    }
    this.inputOwnerClientId = session.clientId;
  }

  private markAccessibilityGranted(): void {
    if (!this.activeVideo || this.activeVideo.accessibility) return;
    this.activeVideo.accessibility = true;
    for (const s of this.sessions.values()) {
      if (s.started && s.videoMode) this.json(s, { event: 'permissions', accessibility: 1 });
    }
  }

  async local(op: string, args: Record<string, unknown>): Promise<ToolResponse> {
    await this.retiring;
    if (op === 'attention') return this.focus(args);
    if (this.sessions.size > 0 && !['status', 'displays', 'capture', 'inspect'].includes(op) && !(op === 'press' && args.authorized === true)) return { ok: false, error: 'Desktop input is owned by a mobile viewer; close it before local automation, or authorize an exact inspected control press' };
    const result = await this.native.request(op, args);
    if (op === 'status' && result.ok) {
      let systemSharingAvailable = false;
      if (this.options.systemSharing) {
        const probe = this.options.systemSharing();
        systemSharingAvailable = await probe.connect(async () => {}, () => {}); probe.close();
      }
      return { ...result, data: { ...(result.data as object), systemSharingAvailable,
        desktopClients: [...this.subscribers.values()], viewing: this.sessions.size > 0 } };
    }
    return result;
  }

  handle(clientId: number, message: ControlMessage): boolean {
    if (this.closed) return message.t.startsWith('desktop_');
    if (message.t === 'desktop_subscribe') {
      if (typeof message.deviceId === 'string' && message.deviceId.length > 0 && message.deviceId.length <= 128 && this.subscribers.size < 128) this.subscribers.set(clientId, { deviceId: message.deviceId, foreground: message.foreground === true });
      const attention = this.attention;
      if (attention && this.sessions.size === 0 && !attention.shown && !attention.notified && attention.expiresAt > Date.now() && (!attention.deviceId || attention.deviceId === message.deviceId)) {
        try { this.options.send(clientId, { t: 'desktop_attention', id: attention.id }); attention.deviceId = message.deviceId; attention.notified = true; } catch { /* Retry on the next subscriber connection. */ }
      }
      return true;
    }
    if (message.t === 'desktop_open') { void this.open(clientId, message); return true; }
    if (message.t !== 'desktop_data') return false;
    const session = this.sessions.get(clientId);
    if (!session || session.id !== message.id) return true;
    if (++session.queuedIn > 128) { this.drop(clientId, 'Desktop input queue exceeded limit'); return true; }
    session.receive = session.receive.then(async () => {
      if (!this.isActive(session)) return;
      const data = await session.cipher.open(message as DesktopPacket);
      session.lastSeen = Date.now();
      if (data[0] === 0) {
        if (session.system) session.system.receive(data.subarray(1));
        else {
          if (!session.rfb) throw new Error('Desktop handshake not complete');
          session.rfb.receive(data.subarray(1));
        }
      } else if (data[0] === 1) {
        if (data.length > 20_000) throw new Error('Desktop command too large');
        const command = JSON.parse(new TextDecoder().decode(data.subarray(1))) as Record<string, unknown>;
        await this.command(session, command);
      } else throw new Error('Invalid desktop packet type');
    }).catch(() => this.drop(clientId, 'Desktop session failed; reconnect to continue'))
      .finally(() => { session.queuedIn--; });
    return true;
  }

  private async open(clientId: number, message: DesktopOpen): Promise<void> {
    const reject = (reason: string) => { try { this.options.send(clientId, { t: 'desktop_closed', id: message.id, reason }); } catch { /* Disconnected or congested transport. */ } };
    if (this.sessions.size >= 8 && !this.sessions.has(clientId)) { reject('Desktop viewer limit reached; close another viewer first'); return; }
    if (this.sessions.has(clientId)) this.drop(clientId, 'Desktop session replaced');
    const epoch = ++this.epoch;
    this.openingClients.set(clientId, epoch);
    try {
      await this.retiring;
      const now = Date.now();
      for (const [id, expiry] of this.seen) if (expiry < now) this.seen.delete(id);
      if (this.seen.has(message.id) || this.seen.size >= 1024) throw new Error('Replayed desktop handshake');
      const { ready, cipher } = await acceptDesktop(this.options.secret() ?? '', this.options.hostId, message);
      if (this.openingClients.get(clientId) !== epoch || this.closed) { cipher.close(); return; }
      this.seen.set(message.id, now + 300_000);
      const session: Session = {
        clientId, deviceId: message.deviceId, id: message.id, cipher,
        receive: Promise.resolve(), send: Promise.resolve(),
        queuedIn: 0, queuedOut: 0, lastSeen: now, started: false,
        videoInFlight: 0, videoNeedsKeyframe: false, videoKeyframeRequested: false,
        videoDrops: 0, smoothedRttMs: 40, lastAbrAt: now,
        pointerMoveInFlight: false, acks: new Map(),
      };
      this.sessions.set(clientId, session);
      this.options.send(clientId, ready);
    } catch {
      if (this.sessions.get(clientId)?.id === message.id) this.drop(clientId);
      reject('Desktop authentication unavailable or failed');
    }
    finally {
      if (this.openingClients.get(clientId) === epoch) this.openingClients.delete(clientId);
    }
  }

  private async pickHardwareVideoCodec(requested: Array<'hevc' | 'h264'>, backend: string): Promise<{ useVideo: boolean; codec?: 'hevc' | 'h264'; preferNativeInAuto: boolean; accessibility: boolean }> {
    if (!requested.length) return { useVideo: false, preferNativeInAuto: false, accessibility: true };
    const status = await this.native.request('status');
    if (!status.ok || !status.data || typeof status.data !== 'object') {
      return { useVideo: false, preferNativeInAuto: false, accessibility: true };
    }
    const info = status.data as { screenRecording?: boolean; screenLocked?: boolean; accessibility?: boolean; videoCodecs?: unknown };
    const accessibility = info.accessibility !== false;
    const supported = parseRequestedCodecs(info.videoCodecs);
    const chosen = requested.find(c => supported.includes(c));
    if (!chosen) return { useVideo: false, preferNativeInAuto: false, accessibility };
    const canCaptureDirect = info.screenRecording === true && info.screenLocked !== true;
    if (backend === 'auto') {
      // Prefer hardware-encoded direct video when unlocked & Screen Recording is granted;
      // fall back to System Sharing when the Mac is locked or lacks Screen Recording permission.
      return { useVideo: canCaptureDirect, codec: chosen, preferNativeInAuto: canCaptureDirect, accessibility };
    }
    return { useVideo: true, codec: chosen, preferNativeInAuto: false, accessibility };
  }

  private async withStartLock<T>(fn: () => Promise<T>): Promise<T> {
    const prev = this.startLock;
    let release!: () => void;
    this.startLock = new Promise<void>(resolve => { release = resolve; });
    await prev;
    try { return await fn(); } finally { release(); }
  }

  private async command(session: Session, command: Record<string, unknown>): Promise<void> {
    if (command.op === 'ack') {
      if (!session.flowControl || !Number.isInteger(command.sequence)) throw new Error('Invalid desktop acknowledgement');
      const sequence = command.sequence as number;
      const targetAck = session.acks.get(sequence);
      if (!targetAck) throw new Error('Unexpected desktop acknowledgement');
      // Support both 1-by-1 ACKs (legacy viewers) and cumulative ACKs (video viewers).
      const sampleRtt = Math.max(1, Date.now() - targetAck.sentAt);
      session.smoothedRttMs = session.smoothedRttMs * 0.8 + sampleRtt * 0.2;
      for (const [seq, entry] of session.acks) {
        session.acks.delete(seq);
        clearTimeout(entry.timer);
        entry.resolve();
        if (seq === sequence) break;
      }
      if (session.videoMode) {
        if (session.videoNeedsKeyframe && !session.videoKeyframeRequested && session.acks.size <= 6) {
          session.videoKeyframeRequested = true;
          void this.native.request('keyframe');
        }
        this.maybeAdjustBitrate(session);
      }
      return;
    }
    if (command.op === 'ping') { this.json(session, { event: 'pong' }); return; }
    if (command.op === 'close') { this.drop(session.clientId, 'Desktop closed'); return; }
    if (command.op === 'start' || command.op === 'display') {
      if (command.op === 'start' && session.started) throw new Error('Desktop already started');
      await this.withStartLock(async () => {
        if (!this.isActive(session)) return;
        const backendPref = String(command.backend ?? 'auto');
        let chosenVideoCodec: 'hevc' | 'h264' | undefined = session.videoCodec;
        let useVideo = session.videoMode === true;
        let accessibilityGranted = this.activeVideo?.accessibility ?? true;

        if (command.op === 'start') {
          session.streaming = command.streaming === 1;
          session.flowControl = command.flowControl === 1;
          const requestedCodecs = parseRequestedCodecs(command.video);

          // Fast path: join an already-running hardware video stream simultaneously (Mac + Phone at once!)
          if (this.activeVideo && backendPref !== 'system' && requestedCodecs.length > 0 && this.anyVideoSession()) {
            const live = this.activeVideo;
            if (!requestedCodecs.includes(live.codec) && requestedCodecs.includes('h264')) {
              const switched = await this.native.request('codec', { codec: 'h264' });
              if (!this.isActive(session)) return;
              if (switched.ok) {
                live.codec = 'h264';
                for (const s of this.sessions.values()) { if (s.videoMode) s.videoCodec = 'h264'; }
              }
            }
            if (requestedCodecs.includes(live.codec)) {
              session.started = true;
              session.generation = live.generation;
              session.displayId = live.displayId;
              session.videoMode = true;
              session.videoCodec = live.codec;
              session.videoFps = live.fps;
              session.videoMaxWidth = live.maxWidth;
              session.videoBitrate = live.bitrate;
              this.json(session, {
                event: 'backend',
                mode: 'native',
                streaming: session.streaming ? 1 : 0,
                flowControl: session.flowControl ? 1 : 0,
                video: 1,
                codec: live.codec,
                fps: live.fps,
                cumulativeAck: 1,
                accessibility: live.accessibility ? 1 : 0,
              });
              this.json(session, {
                event: 'display',
                generation: live.generation,
                displayId: live.displayId,
                width: live.width,
                height: live.height,
                mode: 'video',
                codec: live.codec,
                fps: live.fps,
                bitrate: live.bitrate,
              });
              if (Array.isArray(live.displays)) {
                this.json(session, { event: 'displays', displays: live.displays });
              }
              if (live.systemDialog?.active) {
                this.json(session, {
                  event: 'system_dialog',
                  active: 1,
                  ...(live.systemDialog.owner ? { owner: live.systemDialog.owner } : {}),
                });
              }
              void this.native.request('keyframe');
              console.log(`[desktop] joined live video (${live.codec} ${live.width}x${live.height}@${live.fps}fps, viewers=${this.sessions.size})`);
              return;
            }
          }

          let preferNativeInAuto = false;
          if (backendPref !== 'system' && requestedCodecs.length > 0) {
            const decision = await this.pickHardwareVideoCodec(requestedCodecs, backendPref);
            if (!this.isActive(session)) return;
            useVideo = decision.useVideo;
            chosenVideoCodec = decision.codec;
            preferNativeInAuto = decision.preferNativeInAuto;
            accessibilityGranted = decision.accessibility;
          }
          if (backendPref === 'system' && !this.options.systemSharing) {
            this.json(session, { event: 'error', error: '当前 Host 不支持 macOS 系统屏幕共享' }); return;
          }
          if (this.options.systemSharing && (backendPref === 'system' || (backendPref === 'auto' && !preferNativeInAuto))) {
            // System Sharing uses a 1:1 RFB TCP socket; seamlessly hand over from any prior viewer.
            const hadNative = this.anyNativeSession();
            this.dropOtherSessions(session.clientId, '已在其他设备上打开远程桌面');
            if (hadNative) {
              this.activeVideo = undefined;
              this.retiring = this.native.reset();
              await this.retiring;
              if (!this.isActive(session)) return;
            }
            const sharing = this.options.systemSharing(); session.system = sharing;
            // Announce before the server's first RFB bytes, so the viewer routes all
            // input to the same system-owned session (including the lock screen).
            this.json(session, { event: 'backend', mode: 'system', streaming: session.streaming ? 1 : 0, flowControl: session.flowControl ? 1 : 0, video: 0 });
            const available = await sharing.connect(bytes => this.send(session, 0, bytes), () => this.drop(session.clientId, '系统屏幕共享连接已结束'));
            if (!this.isActive(session)) { sharing.close(); return; }
            if (available) {
              session.started = true;
              this.json(session, { event: 'displays', displays: [{ id: 0, name: 'Mac 屏幕' }] });
              return;
            }
            sharing.close(); session.system = undefined;
            if (backendPref === 'system') {
              this.json(session, { event: 'backend', mode: 'native', streaming: session.streaming ? 1 : 0, flowControl: session.flowControl ? 1 : 0, video: 0 });
              this.json(session, { event: 'error', error: '请在 Mac 的系统设置 → 通用 → 共享中开启屏幕共享，允许你的账户访问，再重新连接。' });
              return;
            }
            // System sharing unavailable in auto mode -> try direct hardware video if supported!
            if (!useVideo && requestedCodecs.length > 0) {
              const fallback = await this.pickHardwareVideoCodec(requestedCodecs, 'native');
              if (!this.isActive(session)) return;
              useVideo = fallback.useVideo;
              chosenVideoCodec = fallback.codec;
              accessibilityGranted = fallback.accessibility;
            }
          }
          // Hand over any conflicting legacy (system or non-video RFB) viewer before starting native capture.
          for (const other of [...this.sessions.values()]) {
            if (other.clientId !== session.clientId && (other.system || !other.videoMode || !useVideo)) {
              this.drop(other.clientId, '已在其他设备上打开远程桌面');
            }
          }
        }

        if (session.system) {
          this.json(session, { event: 'error', error: '系统共享使用 Mac 提供的完整画面；可缩放和平移查看。' }); return;
        }

        session.generation = undefined; session.pendingFrame = undefined;
        this.startingVideo = useVideo; this.pendingVideoFrames = [];
        session.videoInFlight = 0; session.videoNeedsKeyframe = false; session.videoKeyframeRequested = false;
        session.rfb?.discardFrame();

        const startAt = Date.now();
        const pendingDisplay = this.attentionFor(session)?.displayId;
        const maxWidth = clampInt(command.maxWidth, session.videoMaxWidth ?? this.activeVideo?.maxWidth ?? 1920, 320, 4096);
        const targetFps = clampInt(command.fps, session.videoFps ?? this.activeVideo?.fps ?? (useVideo ? 60 : 30), 1, 60);
        const bounds = videoBitrateBounds(chosenVideoCodec ?? 'hevc', targetFps, maxWidth);
        const startBitrate = clampInt(command.bitrate, session.videoBitrate ?? this.activeVideo?.bitrate ?? bounds.initial, bounds.min, bounds.max);

        const startArgs: Record<string, unknown> = {
          displayId: command.displayId ?? pendingDisplay,
          maxWidth,
          fps: useVideo ? targetFps : 30,
        };
        if (useVideo && chosenVideoCodec) {
          startArgs.mode = 'video';
          startArgs.codec = chosenVideoCodec;
          startArgs.bitrate = startBitrate;
        }

        const result = await this.native.request('start', startArgs);
        this.startingVideo = false;
        if (!this.isActive(session)) {
          if (this.sessions.size === 0) this.pendingVideoFrames = [];
          return;
        }
        if (!result.ok) {
          this.pendingVideoFrames = [];
          if (command.op === 'start') {
            this.json(session, { event: 'backend', mode: 'native', streaming: session.streaming ? 1 : 0, flowControl: session.flowControl ? 1 : 0, video: 0 });
          }
          this.json(session, { event: 'error', error: result.error }); return;
        }

        const data = result.data as {
          width: number; height: number; generation: number; displayId: number;
          mode?: string; codec?: string; fps?: number; bitrate?: number; displays?: unknown[];
          systemDialog?: number | boolean; systemDialogOwner?: string;
        };
        const activeVideo = data.mode === 'video' && (data.codec === 'hevc' || data.codec === 'h264');
        const initialDialogActive = data.systemDialog === 1 || data.systemDialog === true;
        const initialDialogOwner = typeof data.systemDialogOwner === 'string' && data.systemDialogOwner
          ? data.systemDialogOwner.slice(0, 64)
          : undefined;
        session.started = true;
        session.generation = data.generation;
        session.displayId = data.displayId;
        session.videoMode = activeVideo;

        const { displays: inlineDisplays, systemDialog: _sd, systemDialogOwner: _sdo, ...displayInfo } = data;
        let resolvedDisplays: unknown[] | undefined = Array.isArray(inlineDisplays) ? inlineDisplays : undefined;

        if (activeVideo) {
          const codec = data.codec as 'hevc' | 'h264';
          const fps = data.fps ?? targetFps;
          const bitrate = data.bitrate ?? startBitrate;
          session.videoCodec = codec;
          session.videoFps = fps;
          session.videoMaxWidth = maxWidth;
          session.videoBitrate = bitrate;
          this.activeVideo = {
            generation: data.generation,
            displayId: data.displayId,
            width: data.width,
            height: data.height,
            codec,
            fps,
            maxWidth,
            bitrate,
            displays: resolvedDisplays,
            accessibility: accessibilityGranted,
            systemDialog: initialDialogActive
              ? { active: true, ...(initialDialogOwner ? { owner: initialDialogOwner } : {}) }
              : { active: false },
          };
        }

        if (command.op === 'start') {
          this.json(session, {
            event: 'backend',
            mode: 'native',
            streaming: session.streaming ? 1 : 0,
            flowControl: session.flowControl ? 1 : 0,
            video: activeVideo ? 1 : 0,
            ...(activeVideo ? { codec: session.videoCodec, fps: session.videoFps, cumulativeAck: 1, accessibility: accessibilityGranted ? 1 : 0 } : {}),
          });
        }
        this.json(session, { event: 'display', ...displayInfo });

        // If switching monitor while multiple video viewers are attached, keep all viewers in sync.
        if (activeVideo && command.op === 'display') {
          for (const other of this.sessions.values()) {
            if (other.clientId !== session.clientId && other.started && other.videoMode) {
              other.generation = data.generation;
              other.displayId = data.displayId;
              this.json(other, { event: 'display', ...displayInfo });
            }
          }
        }

        if (activeVideo) {
          if (resolvedDisplays) {
            this.json(session, { event: 'displays', displays: resolvedDisplays });
          } else {
            const displays = await this.native.request('displays');
            if (!this.isActive(session)) return;
            const dObj = displays.data as { displays?: unknown[] } | undefined;
            if (Array.isArray(dObj?.displays) && this.activeVideo) this.activeVideo.displays = dObj.displays;
            this.json(session, { event: 'displays', ...(displays.data as object) });
          }
          const buffered = this.pendingVideoFrames;
          this.pendingVideoFrames = [];
          let flushedKeyframe = false;
          for (const early of buffered) {
            if (early.length >= 22 && early.readUInt16BE(4) === data.generation) {
              if ((early[2] & 1) !== 0) flushedKeyframe = true;
              this.onNativeVideo(early);
            }
          }
          if (!flushedKeyframe) {
            void this.native.request('keyframe');
          }
          console.log(`[desktop] started video (${session.videoCodec} ${data.width}x${data.height}@${session.videoFps}fps, accessibility=${accessibilityGranted}) in ${Date.now() - startAt}ms`);
        } else {
          this.pendingVideoFrames = [];
          if (!session.rfb) session.rfb = new DesktopRfb(data.width, data.height, {
            send: bytes => { void this.send(session, 0, bytes); },
            sendFrame: bytes => this.send(session, 0, bytes), streaming: session.streaming,
            input: event => {
              if (!this.isActive(session) || session.generation === undefined) return;
              const generation = session.generation;
              void this.native.request(event.op, { ...event.args, generation, displayId: session.displayId })
                .then(res => { if (!res.ok && this.isActive(session) && session.generation === generation) this.drop(session.clientId, res.error ?? 'Desktop input failed'); });
            },
            close: reason => this.drop(session.clientId, reason),
          });
          const frame = session.pendingFrame; session.pendingFrame = undefined;
          if (frame) this.onNative(frame);
          if (resolvedDisplays) {
            this.json(session, { event: 'displays', displays: resolvedDisplays });
          } else {
            const displays = await this.native.request('displays');
            if (!this.isActive(session)) return;
            this.json(session, { event: 'displays', ...(displays.data as object) });
          }
        }
        if (initialDialogActive || command.op === 'display') {
          this.json(session, {
            event: 'system_dialog',
            active: initialDialogActive ? 1 : 0,
            ...(initialDialogActive && initialDialogOwner ? { owner: initialDialogOwner } : {}),
          });
        }
        const attention = this.attentionFor(session);
        if (attention && attention.displayId === data.displayId) { attention.shown = true; this.json(session, { event: 'attention', ...attention }); }
      });
      return;
    }

    if (!session.started) throw new Error('Desktop not started');
    if (command.op === 'stream' && session.streaming && session.system) {
      session.system.enableFrames(Number(command.width), Number(command.height)); return;
    }
    if (command.op === 'viewport' && session.streaming) {
      const { x, y, width, height } = command;
      if (![x, y, width, height].every(n => typeof n === 'number' && Number.isInteger(n)) || Number(x) < 0 || Number(y) < 0 || Number(width) < 1 || Number(height) < 1 || Number(x) + Number(width) > 8192 || Number(y) + Number(height) > 8192) throw new Error('Invalid desktop viewport');
      session.system?.setViewport({ x: Number(x), y: Number(y), width: Number(width), height: Number(height) }); return;
    }
    if (session.system) { if (command.op === 'release') return; throw new Error('System sharing input must use RFB'); }

    if (session.videoMode) {
      if (command.op === 'permissions' && command.kind === 'input') {
        const res = await this.native.request('permissions', { kind: 'input' });
        if (!this.isActive(session)) return;
        const granted = res.ok && (res.data as { granted?: boolean } | undefined)?.granted === true;
        if (this.activeVideo) this.activeVideo.accessibility = granted;
        for (const s of this.sessions.values()) {
          if (s.started && s.videoMode) this.json(s, { event: 'permissions', accessibility: granted ? 1 : 0 });
        }
        return;
      }
      if (command.op === 'keyframe') {
        void this.native.request('keyframe');
        return;
      }
      if (command.op === 'codec' && (command.codec === 'h264' || command.codec === 'hevc')) {
        const nextCodec = command.codec;
        const switched = await this.native.request('codec', { codec: nextCodec });
        if (!this.isActive(session)) return;
        if (switched.ok) {
          session.videoCodec = nextCodec;
          const bounds = videoBitrateBounds(nextCodec, session.videoFps ?? 60, session.videoMaxWidth ?? 1920);
          session.videoBitrate = bounds.initial;
          if (this.activeVideo) {
            this.activeVideo.codec = nextCodec;
            this.activeVideo.bitrate = bounds.initial;
          }
          for (const s of this.sessions.values()) { if (s.videoMode) s.videoCodec = nextCodec; }
          void this.native.request('bitrate', { bitrate: bounds.initial });
        }
        return;
      }
      if (command.op === 'fps') {
        const fps = clampInt(command.fps, 60, 1, 60);
        session.videoFps = fps;
        const bounds = videoBitrateBounds(session.videoCodec ?? 'hevc', fps, session.videoMaxWidth ?? 1920);
        session.videoBitrate = bounds.initial;
        if (this.activeVideo) {
          this.activeVideo.fps = fps;
          this.activeVideo.bitrate = bounds.initial;
        }
        void this.native.request('fps', { fps });
        void this.native.request('bitrate', { bitrate: bounds.initial });
        return;
      }
      if (command.op === 'resize') {
        const maxWidth = clampInt(command.maxWidth, 1920, 320, 4096);
        session.videoMaxWidth = maxWidth;
        const bounds = videoBitrateBounds(session.videoCodec ?? 'hevc', session.videoFps ?? 60, maxWidth);
        session.videoBitrate = bounds.initial;
        if (this.activeVideo) {
          this.activeVideo.maxWidth = maxWidth;
          this.activeVideo.bitrate = bounds.initial;
        }
        void this.native.request('resize', { maxWidth });
        void this.native.request('bitrate', { bitrate: bounds.initial });
        return;
      }
      if (command.op === 'pointer') {
        const action = String(command.action ?? 'move');
        const x = Number(command.x), y = Number(command.y);
        if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || x > 1 || y < 0 || y > 1) return;
        if (action === 'move') {
          this.dispatchCoalescedPointerMove(session, x, y);
          return;
        }
        this.claimInputOwner(session);
        session.pendingPointerMove = undefined;
        const generation = session.generation;
        const result = await this.native.request('pointer', {
          action, x, y,
          button: clampInt(command.button, 0, 0, 2),
          generation,
          displayId: session.displayId,
        });
        if (result.ok) {
          this.markAccessibilityGranted();
        } else if (this.isActive(session) && session.generation === generation) {
          this.json(session, { event: 'error', error: result.error });
        }
        return;
      }
    }

    if (!['text', 'key', 'space', 'release', 'scroll'].includes(String(command.op))) throw new Error('Unsupported desktop command');
    if (command.op === 'release' || command.op === 'space') {
      session.pendingPointerMove = undefined;
      session.rfb?.resetInput();
    } else {
      this.claimInputOwner(session);
    }
    const result = await this.native.request(String(command.op), { ...command, generation: session.generation });
    if (result.ok) {
      if (command.op !== 'release') this.markAccessibilityGranted();
    } else if (this.isActive(session)) {
      this.json(session, { event: 'error', error: result.error });
    }
  }

  private dispatchCoalescedPointerMove(session: Session, x: number, y: number): void {
    if (session.pointerMoveInFlight) {
      session.pendingPointerMove = { x, y };
      return;
    }
    session.pointerMoveInFlight = true;
    const generation = session.generation;
    void this.native.request('pointer', { action: 'move', x, y, generation, displayId: session.displayId })
      .finally(() => {
        if (!this.isActive(session)) return;
        session.pointerMoveInFlight = false;
        const next = session.pendingPointerMove;
        if (next && session.generation === generation) {
          session.pendingPointerMove = undefined;
          this.dispatchCoalescedPointerMove(session, next.x, next.y);
        }
      });
  }

  private onNativeVideo(frame: Buffer): void {
    if (frame.length < 22 || frame[0] !== 1) return;
    const isKeyframe = (frame[2] & 1) !== 0;

    // Buffer early frames that arrive from SCStream before `start` resolves so the
    // initial IDR keyframe is never lost on startup or on a static desktop.
    if (this.startingVideo) {
      if (isKeyframe) {
        this.pendingVideoFrames = [frame];
      } else if (this.pendingVideoFrames.length > 0 && this.pendingVideoFrames.length < 4) {
        this.pendingVideoFrames.push(frame);
      }
      return;
    }
    const active = this.activeVideo;
    if (!active) return;
    const generation = frame.readUInt16BE(4);
    if (generation !== active.generation) return;

    // Frame length prefix allocated once and shared across all simultaneous viewers!
    const framed = Buffer.allocUnsafe(4 + frame.length);
    framed.writeUInt32BE(frame.length, 0);
    frame.copy(framed, 4);

    for (const session of this.sessions.values()) {
      if (!session.started || !session.videoMode || session.generation !== generation) continue;
      // Independent per-viewer congestion shedding so a slow phone never stalls a LAN Mac.
      const congested = session.acks.size >= 18 || session.videoInFlight >= 16 || session.queuedOut > 1024 * 1024;
      if (!isKeyframe && (congested || session.videoNeedsKeyframe)) {
        session.videoDrops++;
        session.videoNeedsKeyframe = true;
        if (!session.videoKeyframeRequested && session.acks.size <= 6) {
          session.videoKeyframeRequested = true;
          void this.native.request('keyframe');
        }
        this.maybeAdjustBitrate(session);
        continue;
      }
      if (isKeyframe) {
        session.videoNeedsKeyframe = false;
        session.videoKeyframeRequested = false;
      }
      session.videoInFlight++;
      void this.send(session, 2, framed).finally(() => {
        if (!this.isActive(session)) return;
        session.videoInFlight = Math.max(0, session.videoInFlight - 1);
        if (session.videoNeedsKeyframe && !session.videoKeyframeRequested && session.acks.size <= 6) {
          session.videoKeyframeRequested = true;
          void this.native.request('keyframe');
        }
      });
    }
  }

  private maybeAdjustBitrate(session: Session): void {
    const now = Date.now();
    if (now - session.lastAbrAt < 1200 || !session.videoBitrate) return;
    session.lastAbrAt = now;
    const bounds = videoBitrateBounds(session.videoCodec ?? 'hevc', session.videoFps ?? 60, session.videoMaxWidth ?? 1920);
    let next = session.videoBitrate;
    if (session.videoDrops > 0 || session.smoothedRttMs > 180) {
      next = Math.max(bounds.min, Math.round(session.videoBitrate * 0.72));
    } else if (session.smoothedRttMs < 80 && session.acks.size <= 4 && session.videoBitrate < bounds.max) {
      next = Math.min(bounds.max, Math.round(session.videoBitrate * 1.15));
    }
    session.videoDrops = 0;
    if (Math.abs(next - session.videoBitrate) >= 120_000) {
      session.videoBitrate = next;
      if (this.activeVideo) this.activeVideo.bitrate = next;
      void this.native.request('bitrate', { bitrate: next });
    }
  }

  private onNative(event: DesktopEvent): void {
    const nativeSessions = [...this.sessions.values()].filter(s => !s.system);
    if (!nativeSessions.length) return;
    if (event.event === 'closed') {
      for (const s of nativeSessions) this.drop(s.clientId, 'Desktop capture stopped');
      return;
    }
    if (event.event === 'error') {
      for (const s of nativeSessions) {
        if (event.generation === s.generation) this.drop(s.clientId, 'Desktop capture stopped');
      }
      return;
    }
    if (event.event === 'system_dialog') {
      const active = event.active === 1 || event.active === true;
      const owner = typeof event.owner === 'string' && event.owner ? event.owner.slice(0, 64) : undefined;
      const clicked = event.clicked === 1 || event.clicked === true;
      if (this.activeVideo) {
        this.activeVideo.systemDialog = active ? { active: true, ...(owner ? { owner } : {}) } : { active: false };
      }
      const payload: Record<string, unknown> = {
        event: 'system_dialog',
        active: active ? 1 : 0,
        ...(owner ? { owner } : {}),
        ...(clicked ? { clicked: 1 } : {}),
      };
      for (const s of nativeSessions) {
        if (s.started) this.json(s, payload);
      }
      return;
    }
    if (event.event !== 'frame') return;
    const session = nativeSessions.find(s => !s.videoMode);
    if (!session) return;
    if (session.generation === undefined) {
      if (Number(event.generation) >= Number(session.pendingFrame?.generation ?? -1)) session.pendingFrame = event;
      return;
    }
    if (event.generation !== session.generation) return;
    if (typeof event.data !== 'string' || typeof event.width !== 'number' || typeof event.height !== 'number') { this.drop(session.clientId, 'Invalid desktop frame'); return; }
    const generation = session.generation;
    session.rfb?.offerFrame(event.width, event.height, Buffer.from(desktopBytes(event.data, 4_194_303)), () => {
      if (this.isActive(session)) void this.native.request('ack', { generation });
    });
  }

  private json(session: Session, message: Record<string, unknown>): void { this.send(session, 1, encoder.encode(JSON.stringify(message))); }
  private attentionFor(session: Session) {
    return this.attention && this.attention.expiresAt > Date.now() && (!this.attention.deviceId || this.attention.deviceId === session.deviceId) ? this.attention : undefined;
  }
  private async focus(args: Record<string, unknown>): Promise<ToolResponse> {
    const region = args.region as Record<string, number> | undefined;
    if (!Number.isInteger(args.displayId) || Number(args.displayId) < 1 || !region ||
        !['x', 'y', 'width', 'height'].every(key => typeof region[key] === 'number' && Number.isFinite(region[key]) && region[key] >= 0 && region[key] <= 1) ||
        region.width <= 0 || region.height <= 0 || region.x + region.width > 1 || region.y + region.height > 1) return { ok: false, error: 'Attention requires a display ID and a normalized rectangle within that display' };
    const attention = { id: randomUUID(), displayId: Number(args.displayId), region, title: String(args.title ?? '请查看桌面高亮区域').slice(0, 128), expiresAt: Date.now() + 300_000,
      deviceId: typeof args.deviceId === 'string' ? args.deviceId : undefined, shown: false, notified: false };
    const matching = [...this.sessions.values()].find(s => !attention.deviceId || s.deviceId === attention.deviceId);
    if (this.sessions.size > 0 && !matching) return { ok: false, error: 'Another device currently owns the desktop viewer' };
    this.attention = attention;
    if (matching?.system) return { ok: false, error: 'Region highlighting requires the direct desktop connection; system sharing uses its own display layout' };
    if (matching) {
      matching.receive = matching.receive.then(async () => {
        if (!this.isActive(matching)) return;
        if (matching.displayId !== attention.displayId) await this.command(matching, { op: matching.started ? 'display' : 'start', displayId: attention.displayId });
        else { attention.shown = true; this.json(matching, { event: 'attention', ...attention }); }
      }).catch(() => this.drop(matching.clientId, 'Could not focus desktop region'));
      return { ok: true, data: { id: attention.id, state: 'delivered_to_viewer', expiresAt: attention.expiresAt } };
    }
    const devices = new Map<string, { clientId: number; foreground: boolean }>();
    for (const [clientId, subscriber] of this.subscribers) {
      if (args.deviceId && args.deviceId !== subscriber.deviceId) continue;
      if (!devices.get(subscriber.deviceId)?.foreground) devices.set(subscriber.deviceId, { clientId, foreground: subscriber.foreground });
    }
    if (devices.size > 1) { this.attention = undefined; return { ok: false, error: 'Multiple desktop clients online; choose --device' }; }
    const target = [...devices.values()][0];
    if (target) attention.deviceId = [...devices.keys()][0];
    if (target) { this.options.send(target.clientId, { t: 'desktop_attention', id: attention.id }); attention.notified = true; }
    return { ok: true, data: { id: attention.id, state: target ? 'notification_sent' : 'ready_for_next_viewer', expiresAt: attention.expiresAt } };
  }
  private send(session: Session, kind: number, data: Uint8Array): Promise<void> {
    if (!this.isActive(session)) return Promise.resolve();
    if (session.queuedOut + data.length > 8 * 1024 * 1024) { this.drop(session.clientId, 'Desktop viewer is too slow'); return Promise.resolve(); }
    session.queuedOut += data.length;
    const isVideoPipelined = (kind === 2) || session.videoMode === true;
    const maxWindow = isVideoPipelined ? 24 : 8;
    session.send = session.send.then(async () => {
      const pending: Promise<void>[] = [];
      for (let offset = 0; offset < data.length; offset += 65535) {
        if (!this.isActive(session)) return;
        // Cross-frame sliding window: only stall when unacknowledged packets fill the window,
        // so tiny H.264/HEVC P-frames and control events pipeline continuously at 60 FPS across WAN RTTs.
        while (session.flowControl && session.acks.size >= maxWindow) {
          const oldest = session.acks.values().next().value;
          if (!oldest) break;
          await oldest.promise;
          if (!this.isActive(session)) return;
        }
        const payload = new Uint8Array(Math.min(65535, data.length - offset) + 1); payload[0] = kind; payload.set(data.subarray(offset, offset + 65535), 1);
        const packet = await session.cipher.seal(payload);
        if (this.isActive(session)) {
          const sentAt = Date.now();
          let acknowledged: Promise<void> = Promise.resolve();
          if (session.flowControl) {
            let resolveAck!: () => void;
            let rejectAck!: (error: Error) => void;
            acknowledged = new Promise<void>((resolve, reject) => { resolveAck = resolve; rejectAck = reject; });
            void acknowledged.catch(() => {});
            const timer = setTimeout(() => { session.acks.delete(packet.sequence); rejectAck(new Error('Desktop viewer stalled')); }, 15_000); timer.unref();
            session.acks.set(packet.sequence, { resolve: resolveAck, reject: rejectAck, promise: acknowledged, timer, sentAt });
          }
          pending.push(acknowledged);
          await (this.options.sendData ? this.options.sendData(session.clientId, packet) : this.options.send(session.clientId, packet));
          if (!isVideoPipelined && pending.length >= 8) await pending.shift();
        }
      }
      // RFB preserves per-message drain semantics; hardware video mode stays pipelined across frames & control replies!
      if (!isVideoPipelined) await Promise.all(pending);
    }).catch(() => { if (this.isActive(session)) this.drop(session.clientId, 'Desktop transport failed'); }).finally(() => { session.queuedOut -= data.length; });
    return session.send;
  }

  drop(clientId: number, reason = 'Desktop disconnected'): void {
    this.subscribers.delete(clientId);
    this.openingClients.delete(clientId);
    const session = this.sessions.get(clientId);
    if (!session) return;
    const wasNative = !session.system;
    this.sessions.delete(clientId);
    session.cipher.close(); session.system?.close(); session.rfb?.close();
    for (const ack of session.acks.values()) { clearTimeout(ack.timer); ack.reject(new Error('Desktop closed')); }
    session.acks.clear();
    try { this.options.send(clientId, { t: 'desktop_closed', id: session.id, reason: reason.slice(0, 256) }); } catch { /* transport gone */ }
    if (this.sessions.size === 0) {
      this.activeVideo = undefined;
      this.startingVideo = false;
      this.pendingVideoFrames = [];
      this.inputOwnerClientId = undefined;
      this.retiring = this.native.reset();
    } else if (wasNative && !this.anyNativeSession()) {
      this.activeVideo = undefined;
      this.startingVideo = false;
      this.pendingVideoFrames = [];
      this.inputOwnerClientId = undefined;
      this.retiring = this.native.reset();
    } else if (this.inputOwnerClientId === clientId) {
      this.inputOwnerClientId = undefined;
      void this.native.request('release');
    }
  }
  async close(): Promise<void> {
    this.closed = true; this.epoch++; this.openingClients.clear(); clearInterval(this.watchdog);
    for (const clientId of [...this.sessions.keys()]) this.drop(clientId);
    await this.retiring; await this.native.close();
  }
}
