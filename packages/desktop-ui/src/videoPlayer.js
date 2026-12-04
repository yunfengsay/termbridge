/** Hardware WebCodecs H.264 / HEVC video stream player for TermBridge Desktop (`desktop-video-v1`). */

let cachedCodecsPromise;

export function detectHardwareVideoCodecs() {
  if (cachedCodecsPromise) return cachedCodecsPromise;
  cachedCodecsPromise = (async () => {
    if (typeof VideoDecoder === 'undefined' || typeof EncodedVideoChunk === 'undefined') return [];
    const codecs = [];
    const probes = [
      ['hevc', ['hvc1.1.6.L120.90', 'hvc1.1.6.L93.90']],
      ['h264', ['avc1.64002a', 'avc1.42e01f']],
    ];
    for (const [name, strings] of probes) {
      for (const codec of strings) {
        try {
          const res = await VideoDecoder.isConfigSupported({
            codec,
            hardwareAcceleration: 'prefer-hardware',
            optimizeForLatency: true,
          });
          if (res?.supported) {
            codecs.push(name);
            break;
          }
        } catch {
          // Probe next codec string.
        }
      }
    }
    return codecs;
  })();
  return cachedCodecsPromise;
}

export function resetDetectedCodecsForTests() {
  cachedCodecsPromise = undefined;
}

/** Reassembles length-prefixed binary frames (`[uint32BE len, frameBytes]`) from `kind=2` chunks. */
export class DesktopVideoAssembler {
  constructor(onFrame) {
    this.onFrame = onFrame;
    this.chunks = [];
    this.total = 0;
  }

  push(chunk) {
    if (!chunk || !chunk.byteLength) return;
    // Fast path: single-chunk complete frame with empty accumulator (99% of P-frames).
    if (this.total === 0 && chunk.byteLength >= 4) {
      const view = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      const len = view.getUint32(0);
      if (len > 0 && len <= 8 * 1024 * 1024 && chunk.byteLength === 4 + len) {
        this.onFrame(chunk.subarray(4));
        return;
      }
    }
    this.chunks.push(chunk);
    this.total += chunk.byteLength;
    while (this.total >= 4) {
      const flat = this.flatten();
      const view = new DataView(flat.buffer, flat.byteOffset, flat.byteLength);
      const len = view.getUint32(0);
      if (len === 0 || len > 8 * 1024 * 1024) {
        this.reset();
        throw new Error('Invalid desktop video frame length');
      }
      if (flat.byteLength < 4 + len) return;
      const frame = flat.slice(4, 4 + len);
      const rest = flat.subarray(4 + len);
      this.chunks = rest.byteLength ? [rest] : [];
      this.total = rest.byteLength;
      this.onFrame(frame);
    }
  }

  flatten() {
    if (this.chunks.length === 1) return this.chunks[0];
    const merged = new Uint8Array(this.total);
    let offset = 0;
    for (const c of this.chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    this.chunks = [merged];
    return merged;
  }

  reset() {
    this.chunks = [];
    this.total = 0;
  }
}

export function parseVideoFrame(bytes) {
  if (!bytes || bytes.byteLength < 22) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const version = bytes[0];
  if (version !== 1) return null;
  const codecId = bytes[1];
  const flags = bytes[2];
  const generation = view.getUint16(4);
  const width = view.getUint16(6);
  const height = view.getUint16(8);
  const frameSeq = view.getUint32(10);
  const ptsUs = view.getUint32(14);
  const codecStrLen = view.getUint16(18);
  const descLen = view.getUint16(20);
  const payloadStart = 22 + codecStrLen + descLen;
  if (payloadStart > bytes.byteLength) return null;
  const codecString = codecStrLen > 0 ? new TextDecoder().decode(bytes.subarray(22, 22 + codecStrLen)) : '';
  const description = descLen > 0 ? bytes.subarray(22 + codecStrLen, payloadStart) : null;
  const sample = bytes.subarray(payloadStart);
  return {
    version,
    codec: codecId === 2 ? 'hevc' : 'h264',
    isKeyframe: (flags & 1) !== 0,
    hasConfig: (flags & 2) !== 0,
    generation,
    width,
    height,
    frameSeq,
    ptsUs,
    codecString,
    description,
    sample,
  };
}

/** Hardware WebCodecs decoder + latest-frame GPU canvas presenter with automatic IDR recovery. */
export class DesktopVideoPlayer {
  constructor(container, { onFirstFrame, onResize, onRequestKeyframe, onCodecFallback, onStats } = {}) {
    this.container = container;
    this.onFirstFrame = onFirstFrame;
    this.onResize = onResize;
    this.onRequestKeyframe = onRequestKeyframe;
    this.onCodecFallback = onCodecFallback;
    this.onStats = onStats;
    this.canvas = document.createElement('canvas');
    this.canvas.className = 'video-canvas';
    this.canvas.style.display = 'block';
    this.canvas.style.width = '100%';
    this.canvas.style.height = '100%';
    this.canvas.style.pointerEvents = 'none';
    this.ctx = this.canvas.getContext('2d', { alpha: false, desynchronized: true }) || this.canvas.getContext('2d');
    container.appendChild(this.canvas);

    this.decoder = null;
    this.configKey = '';
    this.waitingForKey = true;
    this.firstFrameDelivered = false;
    this.pendingFrame = null;
    this.rafId = 0;
    this.closed = false;
    this.codecName = '';
    this.activeCodec = '';
    this.preferSoftware = false;
    this.codecErrors = 0;
    this.fellBackToH264 = false;
    this.firstFrameWatchdog = 0;
    this.framesInWindow = 0;
    this.bytesInWindow = 0;
    this.lastStatsAt = Date.now();
    this.lastKeyframeReqAt = 0;
    this.statsTimer = setInterval(() => this.emitStats(), 1500);
    this.assembler = new DesktopVideoAssembler(frame => this.handleFrameBytes(frame));
  }

  pushChunk(bytes) {
    if (this.closed) return;
    this.bytesInWindow += bytes.byteLength;
    if (!this.firstFrameDelivered && !this.firstFrameWatchdog) {
      this.firstFrameWatchdog = setTimeout(() => {
        this.firstFrameWatchdog = 0;
        if (!this.closed && !this.firstFrameDelivered) this.triggerFallback();
      }, 3500);
    }
    this.assembler.push(bytes);
  }

  triggerFallback() {
    if (this.closed) return;
    if (this.activeCodec === 'hevc' && !this.fellBackToH264 && this.onCodecFallback) {
      this.fellBackToH264 = true;
      this.codecErrors = 0;
      this.resetDecoder();
      this.onCodecFallback('h264');
      return;
    }
    if (!this.preferSoftware) {
      this.preferSoftware = true;
      this.codecErrors = 0;
      this.resetDecoder();
      this.requestKeyframeThrottled();
    }
  }

  handleDecoderFailure() {
    if (this.closed) return;
    this.codecErrors++;
    this.resetDecoder();
    if (this.codecErrors >= 2) {
      this.triggerFallback();
      return;
    }
    this.requestKeyframeThrottled();
  }

  requestKeyframeThrottled() {
    const now = Date.now();
    if (now - this.lastKeyframeReqAt < 250) return;
    this.lastKeyframeReqAt = now;
    this.onRequestKeyframe?.();
  }

  ensureDecoder() {
    if (this.decoder && this.decoder.state !== 'closed') return this.decoder;
    this.decoder = new VideoDecoder({
      output: frame => this.handleDecodedFrame(frame),
      error: () => this.handleDecoderFailure(),
    });
    return this.decoder;
  }

  resetDecoder() {
    if (this.decoder) {
      try { if (this.decoder.state !== 'closed') this.decoder.close(); } catch {}
      this.decoder = null;
    }
    this.configKey = '';
    this.waitingForKey = true;
  }

  handleFrameBytes(bytes) {
    if (this.closed) return;
    const frame = parseVideoFrame(bytes);
    if (!frame || !frame.sample.byteLength) return;
    this.activeCodec = frame.codec;
    this.codecName = frame.codec.toUpperCase();

    if (frame.hasConfig && frame.codecString && frame.description) {
      const accel = this.preferSoftware ? 'no-preference' : 'prefer-hardware';
      const nextKey = `${frame.codecString}:${frame.width}x${frame.height}:${frame.description.byteLength}:${accel}`;
      if (nextKey !== this.configKey || !this.decoder || this.decoder.state !== 'configured') {
        const dec = this.ensureDecoder();
        try {
          dec.configure({
            codec: frame.codecString,
            description: frame.description,
            codedWidth: frame.width,
            codedHeight: frame.height,
            hardwareAcceleration: accel,
            optimizeForLatency: true,
          });
          this.configKey = nextKey;
          this.waitingForKey = true;
        } catch {
          this.handleDecoderFailure();
          return;
        }
      }
    }

    if (!this.decoder || this.decoder.state !== 'configured') {
      this.requestKeyframeThrottled();
      return;
    }

    if (this.waitingForKey) {
      if (!frame.isKeyframe) {
        this.requestKeyframeThrottled();
        return;
      }
      this.waitingForKey = false;
    } else if (!frame.isKeyframe && this.decoder.decodeQueueSize >= 4) {
      // Never let decoder queue build up latency; drop delta and recover on next IDR.
      this.waitingForKey = true;
      this.requestKeyframeThrottled();
      return;
    }

    try {
      this.decoder.decode(new EncodedVideoChunk({
        type: frame.isKeyframe ? 'key' : 'delta',
        timestamp: frame.ptsUs,
        data: frame.sample,
      }));
    } catch {
      this.handleDecoderFailure();
    }
  }

  paintFrame(frame) {
    const w = frame.displayWidth || frame.codedWidth;
    const h = frame.displayHeight || frame.codedHeight;
    if (w > 0 && h > 0 && (this.canvas.width !== w || this.canvas.height !== h)) {
      this.canvas.width = w;
      this.canvas.height = h;
      this.onResize?.(w, h);
    }
    this.ctx?.drawImage(frame, 0, 0);
    frame.close();
    this.codecErrors = 0;
    this.framesInWindow++;
    if (!this.firstFrameDelivered) {
      this.firstFrameDelivered = true;
      if (this.firstFrameWatchdog) {
        clearTimeout(this.firstFrameWatchdog);
        this.firstFrameWatchdog = 0;
      }
      this.onFirstFrame?.(w, h, this.codecName);
    }
  }

  emitStats() {
    if (this.closed || !this.firstFrameDelivered) return;
    const now = Date.now();
    const dtSec = Math.max(0.2, (now - this.lastStatsAt) / 1000);
    const fps = Math.round(this.framesInWindow / dtSec);
    const kbps = Math.round((this.bytesInWindow * 8) / (dtSec * 1000));
    this.framesInWindow = 0;
    this.bytesInWindow = 0;
    this.lastStatsAt = now;
    this.onStats?.({ codec: this.codecName, fps, kbps });
  }

  handleDecodedFrame(frame) {
    if (this.closed) {
      frame.close();
      return;
    }
    // Paint the very first frame immediately so occluded WebViews still signal readiness cleanly.
    if (!this.firstFrameDelivered) {
      this.paintFrame(frame);
      return;
    }
    if (this.pendingFrame) {
      this.pendingFrame.close();
    }
    this.pendingFrame = frame;
    if (!this.rafId) {
      this.rafId = requestAnimationFrame(() => {
        this.rafId = 0;
        const latest = this.pendingFrame;
        this.pendingFrame = null;
        if (latest && !this.closed) this.paintFrame(latest);
        else if (latest) latest.close();
      });
    }
  }

  close() {
    this.closed = true;
    if (this.firstFrameWatchdog) {
      clearTimeout(this.firstFrameWatchdog);
      this.firstFrameWatchdog = 0;
    }
    if (this.statsTimer) {
      clearInterval(this.statsTimer);
      this.statsTimer = 0;
    }
    if (this.rafId) {
      cancelAnimationFrame(this.rafId);
      this.rafId = 0;
    }
    if (this.pendingFrame) {
      this.pendingFrame.close();
      this.pendingFrame = null;
    }
    this.resetDecoder();
    this.assembler.reset();
    try { this.canvas.remove(); } catch {}
  }
}

const DOM_CODE_TO_MAC_KEY = {
  KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9,
  KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17,
  Digit1: 18, Digit2: 19, Digit3: 20, Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24,
  Digit9: 25, Digit7: 26, Minus: 27, Digit8: 28, Digit0: 29, BracketRight: 30, KeyO: 31,
  KeyU: 32, BracketLeft: 33, KeyI: 34, KeyP: 35, Enter: 36, NumpadEnter: 76, KeyL: 37,
  KeyJ: 38, Quote: 39, KeyK: 40, Semicolon: 41, Backslash: 42, Comma: 43, Slash: 44,
  KeyN: 45, KeyM: 46, Period: 47, Tab: 48, Space: 49, Backquote: 50, Backspace: 51,
  Escape: 53, MetaRight: 54, MetaLeft: 55, ShiftLeft: 56, CapsLock: 57, AltLeft: 58,
  ControlLeft: 59, ShiftRight: 60, AltRight: 61, ControlRight: 62,
  F5: 96, F6: 97, F7: 98, F3: 99, F8: 100, F9: 101, F11: 103, F10: 109, F12: 111,
  Home: 115, PageUp: 116, Delete: 117, F4: 118, End: 119, F2: 120, PageDown: 121, F1: 122,
  ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126,
};

export function mapDomKeyToMacKeyCode(code) {
  return DOM_CODE_TO_MAC_KEY[code];
}
