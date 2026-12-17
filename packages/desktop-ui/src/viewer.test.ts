import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { desktopGeometry, sourcePoint, zoomAround } from './geometry.js';
import { DesktopRequests } from './rfbRequests.js';
import { DesktopVideoAssembler, DesktopVideoPlayer, mapDomKeyToMacKeyCode, parseVideoFrame } from './videoPlayer.js';

/** Exercise the production viewer, including native-dialog blur, without touching a real desktop. */
function fixture(animationFrames = true, options: { videoCodecs?: string[]; videoDecoder?: any } = {}) {
  const nodes = new Map<string, any>(), events = new Map<string, Function>();
  const messages: any[] = [], sent: number[][] = [], viewers: any[] = [];
  const intervals = new Map<number, Function>(); let alpha = 0;
  const timers = new Map<number, Function>(); let timer = 0, sequence = 0;
  function element(id: string) {
    if (!nodes.has(id)) nodes.set(id, { clientWidth: 412, clientHeight: 700, style: { setProperty() {} },
      classList: { toggle() {} }, textContent: '', value: '', addEventListener(type: string, fn: Function) { events.set(`${id}:${type}`, fn); }, replaceChildren() {}, appendChild() {}, remove() {},
      querySelector() { return { width: 1280, height: 720, getContext() { return { drawImage() {}, getImageData() { return { data: [0, 0, 0, alpha] }; } }; } }; },
      getContext() { return { drawImage() {}, getImageData() { return { data: [0, 0, 0, alpha] }; } }; },
      setPointerCapture() {},
      getBoundingClientRect() { return { left: 0, top: 0, width: 412, height: 700 }; } });
    return nodes.get(id);
  }
  class RFB {
    listeners = new Map<string, Function>(); keys: any[] = []; credentials: any;
    constructor() { viewers.push(this); }
    addEventListener(type: string, listener: Function) { this.listeners.set(type, listener); }
    emit(type: string, detail: any = {}) { this.listeners.get(type)?.({ detail }); }
    disconnect() { this.emit('disconnect'); }
    sendCredentials(value: any) { this.credentials = value; }
    sendKey(...args: any[]) { this.keys.push(args); }
    focus() {}
  }
  const window: any = { devicePixelRatio: 2, DesktopNative: { postMessage(raw: string) { messages.push(JSON.parse(raw)); } }, addEventListener(type: string, fn: Function) { events.set(type, fn); } };
  const context = vm.createContext({ window, document: { getElementById: element, createElement: element,
    body: element('body'), documentElement: element('root'), addEventListener() {} }, RFB,
    openDesktop: async () => ({ open: { t: 'desktop_open', id: `request-${++sequence}` }, finish: async () => ({
      async seal(bytes: Uint8Array) { sent.push([...bytes]); return { t: 'desktop_data' }; },
      async open(message: any) { return message.bytes; }, close() {},
    }) }), MutationObserver: class { observe() {} },
    setTimeout(fn: Function) { timers.set(++timer, fn); return timer; }, clearTimeout(id: number) { timers.delete(id); },
    setInterval(fn: Function) { intervals.set(++timer, fn); return timer; }, clearInterval(id: number) { intervals.delete(id); }, requestAnimationFrame(fn: Function) { if (animationFrames) fn(); return 1; }, cancelAnimationFrame() {}, queueMicrotask,
    TextEncoder, TextDecoder, Uint8Array, DataView, console, desktopGeometry, sourcePoint, zoomAround, DesktopRequests,
    DesktopVideoPlayer, mapDomKeyToMacKeyCode,
    detectHardwareVideoCodecs: async () => options.videoCodecs ?? [],
    ...(options.videoDecoder ? { VideoDecoder: options.videoDecoder.VideoDecoder, EncodedVideoChunk: options.videoDecoder.EncodedVideoChunk } : {}),
  });
  const source = readFileSync(new URL('./viewer.js', import.meta.url), 'utf8').replace(/^import .*;\n/gm, '');
  vm.runInContext(source, context);
  const flush = () => new Promise(resolve => setImmediate(resolve));
  async function connect() {
    await window.Desktop.start({});
    const id = messages.filter(m => m.t === 'desktop_open').at(-1).id;
    window.Desktop.receive({ t: 'desktop_ready', id }); await flush();
    window.Desktop.receive({ t: 'desktop_data', id, bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({ event: 'backend', mode: 'system' }))]) }); await flush();
    viewers.at(-1).emit('credentialsrequired', { types: ['username', 'password'] });
    return id;
  }
  return { window, messages, sent, viewers, events, element, connect, flush, timers, intervals, paint() { alpha = 255; } };
}

test('desktop toolbar zoom and Option-scroll preserve pointer coordinates without remote scrolling', async () => {
  const f = fixture(); await f.connect(); f.viewers[0].emit('connect');
  f.window.Desktop.ui({ action: 'zoom', value: 200 });
  await f.flush();
  assert.equal(f.messages.filter(m => m.t === 'desktop_state').at(-1).zoom, 200);
  const before = f.sent.length;
  f.events.get('touch:wheel')!({ preventDefault() {}, altKey: true, deltaX: 40, deltaY: 0 });
  f.element('touch').onpointerdown({ pointerType: 'mouse', pointerId: 1, button: 0, clientX: 206, clientY: 350, preventDefault() {} });
  f.element('touch').onpointerup({ pointerType: 'mouse', pointerId: 1, button: 0, clientX: 206, clientY: 350 });
  await f.flush();
  const pointers = f.sent.slice(before).filter(p => p[0] === 0 && p[1] === 5);
  assert.equal(pointers.length, 2, 'Panning the local viewport must not send scroll buttons to the Mac');
  assert.deepEqual(pointers.map(p => p[2]), [1, 0]);
  const initial = desktopGeometry(1280, 720, 412, 700);
  const zoomed = zoomAround(initial, 2, 206, 350);
  const panned = desktopGeometry(1280, 720, 412, 700, 2, zoomed.panX - 40, zoomed.panY);
  const expected = sourcePoint(panned, 206, 350)!;
  assert.equal((pointers[0][3] << 8) | pointers[0][4], expected.x);
  assert.equal((pointers[0][5] << 8) | pointers[0][6], expected.y);
  f.window.Desktop.disconnected('fixture: port refused');
  assert.equal(f.element('status').textContent, 'fixture: port refused');
});

test('native state stays current when an occluded WebView suspends animation frames', async () => {
  const f = fixture(false); await f.connect();
  f.viewers[0].emit('connect'); f.paint();
  for (const poll of [...f.intervals.values()]) poll();
  await f.flush();
  assert.equal(f.messages.filter(m => m.t === 'desktop_state').at(-1)?.connected, true);
  f.window.Desktop.disconnected('fixture failure'); await f.flush();
  const state = f.messages.filter(m => m.t === 'desktop_state').at(-1);
  assert.equal(state.connected, false);
  assert.equal(state.retry, true);
  assert.equal(state.status, 'fixture failure');
});

test('native login blur and pointer events cannot corrupt the RFB authentication exchange', async () => {
  const f = fixture(); await f.connect();
  f.events.get('blur')!();
  f.element('touch').onpointermove({ pointerType: 'mouse', clientX: 100, clientY: 350 });
  await f.flush();
  assert.equal(f.sent.filter(packet => packet[0] === 0).length, 0, 'No RFB input may precede authentication');
  f.viewers[0].emit('connect');
  f.events.get('blur')!(); await f.flush();
  assert.equal(f.sent.filter(packet => packet[0] === 0).length, 1, 'Release must still work after authentication');
});

test('credentials show progress and only an authenticated connection reports success', async () => {
  const f = fixture(), id = await f.connect();
  f.window.Desktop.ui({ action: 'credentials', requestId: id, value: { username: 'fixture', password: 'fixture-password' } });
  assert.equal(f.element('status').textContent, '正在验证 Mac 账户…');
  assert.equal(f.messages.filter(m => m.t === 'desktop_auth').length, 0);
  f.viewers[0].emit('connect');
  assert.equal(f.messages.find(m => m.t === 'desktop_auth')?.state, 'authenticated');
  assert.equal(f.messages.find(m => m.t === 'desktop_auth')?.requestId, id);
});

test('stale credentials and late authentication callbacks cannot affect a replacement viewer', async () => {
  const f = fixture(), old = await f.connect(), current = await f.connect();
  f.window.Desktop.ui({ action: 'credentials', requestId: old, value: { username: 'old', password: 'old' } });
  assert.equal(f.viewers[1].credentials, undefined);
  f.viewers[0].emit('connect'); f.viewers[0].emit('securityfailure');
  assert.equal(f.messages.some(m => m.t === 'desktop_auth' && m.state === 'authenticated'), false);
  f.window.Desktop.ui({ action: 'credentials', requestId: current, value: { username: 'new', password: 'new' } });
  assert.equal(f.viewers[1].credentials.username, 'new');
});

test('rejection preserves actionable failure text after disconnect and never reports success', async () => {
  const f = fixture(); await f.connect(); f.viewers[0].emit('securityfailure');
  assert.match(f.element('status').textContent, /登录失败/);
  assert.equal(f.messages.some(m => m.state === 'authenticated'), false);
  assert.deepEqual(f.messages.filter(m => m.t === 'desktop_auth').map(m => m.state), ['rejected', 'closed']);
});

test('login timeout is visible and stops a pending credential attempt', async () => {
  const f = fixture(), id = await f.connect();
  f.window.Desktop.ui({ action: 'credentials', requestId: id, value: { username: 'fixture', password: 'fixture' } });
  for (const fn of [...f.timers.values()]) fn();
  assert.match(f.element('status').textContent, /登录未完成/);
  assert.equal(f.messages.at(-2)?.state === 'closed' || f.messages.some(m => m.t === 'desktop_auth' && m.state === 'closed'), true);
});


test('authentication alone keeps the waiting surface until opaque desktop pixels are painted', async () => {
  const f = fixture(); await f.connect(); f.viewers[0].emit('connect');
  for (const poll of f.intervals.values()) poll();
  assert.equal(f.element('empty').hidden, false);
  assert.equal(f.element('status').textContent, '正在接收桌面画面…');
  f.paint(); for (const poll of [...f.intervals.values()]) poll();
  assert.equal(f.element('empty').hidden, true);
  assert.equal(f.element('status').textContent, '已连接');
  // A real black frame has opaque alpha and must be accepted as a valid desktop.
});

test('missing first-frame data becomes a visible retryable error and old polling is retired', async () => {
  const f = fixture(); await f.connect(); f.viewers[0].emit('connect');
  for (const timeout of [...f.timers.values()]) timeout();
  assert.match(f.element('status').textContent, /画面接收超时/);
  assert.equal(f.element('empty').hidden, false);
  assert.equal(f.intervals.size, 0);
});

test('ongoing frame bytes renew the first-frame timeout, while heartbeat messages do not', async () => {
  const f = fixture(), id = await f.connect(); f.viewers[0].emit('connect');
  const oldTimers = [...f.timers.keys()];
  f.window.Desktop.receive({ t: 'desktop_data', id, bytes: new Uint8Array([0, 1, 2, 3]) }); await f.flush();
  assert.ok(oldTimers.every(timer => !f.timers.has(timer)));
  const newTimers = [...f.timers.keys()];
  f.window.Desktop.receive({ t: 'desktop_data', id, bytes: new Uint8Array([1, ...new TextEncoder().encode('{"event":"pong"}')]) }); await f.flush();
  assert.deepEqual([...f.timers.keys()], newTimers);
});

test('DesktopVideoAssembler reassembles single-chunk and fragmented kind=2 binary frames cleanly', () => {
  const frames: Uint8Array[] = [];
  const asm = new DesktopVideoAssembler(f => frames.push(f));
  const f1 = new Uint8Array([1, 2, 3, 4, 5]);
  const p1 = new Uint8Array(4 + f1.length);
  new DataView(p1.buffer).setUint32(0, f1.length);
  p1.set(f1, 4);
  asm.push(p1);
  assert.equal(frames.length, 1);
  assert.deepEqual([...frames[0]], [1, 2, 3, 4, 5]);

  const f2 = new Uint8Array([9, 8, 7, 6, 5, 4]);
  const p2 = new Uint8Array(4 + f2.length);
  new DataView(p2.buffer).setUint32(0, f2.length);
  p2.set(f2, 4);
  asm.push(p2.subarray(0, 3));
  asm.push(p2.subarray(3, 7));
  asm.push(p2.subarray(7));
  assert.equal(frames.length, 2);
  assert.deepEqual([...frames[1]], [9, 8, 7, 6, 5, 4]);
});

test('parseVideoFrame decodes desktop-video-v1 header, codec string, description, and sample', () => {
  const codecBytes = new TextEncoder().encode('hvc1.1.6.L120.90');
  const desc = new Uint8Array([1, 2, 3, 4]);
  const sample = new Uint8Array([0, 0, 0, 2, 0x26, 0x01]);
  const buf = new Uint8Array(22 + codecBytes.length + desc.length + sample.length);
  const v = new DataView(buf.buffer);
  buf[0] = 1; buf[1] = 2; buf[2] = 3;
  v.setUint16(4, 9); v.setUint16(6, 1920); v.setUint16(8, 1080);
  v.setUint32(10, 42); v.setUint32(14, 16667);
  v.setUint16(18, codecBytes.length); v.setUint16(20, desc.length);
  buf.set(codecBytes, 22); buf.set(desc, 22 + codecBytes.length); buf.set(sample, 22 + codecBytes.length + desc.length);
  const parsed = parseVideoFrame(buf)!;
  assert.equal(parsed.codec, 'hevc');
  assert.equal(parsed.isKeyframe, true);
  assert.equal(parsed.hasConfig, true);
  assert.equal(parsed.generation, 9);
  assert.equal(parsed.width, 1920);
  assert.equal(parsed.height, 1080);
  assert.equal(parsed.frameSeq, 42);
  assert.equal(parsed.codecString, 'hvc1.1.6.L120.90');
  assert.deepEqual([...parsed.description!], [1, 2, 3, 4]);
  assert.deepEqual([...parsed.sample], [0, 0, 0, 2, 0x26, 0x01]);
});

test('viewer negotiates hardware video mode without creating RFB and routes direct input & FPS commands', async () => {
  const decodedConfigs: any[] = [], decodedChunks: any[] = [];
  class MockVideoDecoder {
    state = 'unconfigured';
    decodeQueueSize = 0;
    private out: Function;
    constructor(init: any) { this.out = init.output; }
    configure(cfg: any) { this.state = 'configured'; decodedConfigs.push(cfg); }
    decode(chunk: any) {
      decodedChunks.push(chunk);
      this.out({ displayWidth: 1920, displayHeight: 1080, close() {} });
    }
    close() { this.state = 'closed'; }
  }
  class MockEncodedVideoChunk {
    type: string; timestamp: number; data: Uint8Array;
    constructor(init: any) { this.type = init.type; this.timestamp = init.timestamp; this.data = init.data; }
  }
  (globalThis as any).VideoDecoder = MockVideoDecoder;
  (globalThis as any).EncodedVideoChunk = MockEncodedVideoChunk;
  const origDocument = (globalThis as any).document;
  try {
    const f = fixture(true, { videoCodecs: ['hevc', 'h264'] });
    (globalThis as any).document = { createElement: () => f.element('video-canvas') };
    await f.window.Desktop.start({});
    const id = f.messages.filter(m => m.t === 'desktop_open').at(-1).id;
    f.window.Desktop.receive({ t: 'desktop_ready', id }); await f.flush();

    const startCmds = f.sent.filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    const startCmd = startCmds.find(c => c.op === 'start');
    assert.deepEqual(startCmd.video, ['hevc', 'h264']);
    assert.equal(startCmd.fps, 60);

    // Host accepts hardware HEVC video mode
    f.window.Desktop.receive({ t: 'desktop_data', id, bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({ event: 'backend', mode: 'native', streaming: 1, flowControl: 0, video: 1, codec: 'hevc', fps: 60 }))]) });
    await f.flush();
    assert.equal(f.viewers.length, 0, 'Hardware video mode must not instantiate noVNC RFB');

    // Deliver a kind=2 keyframe
    const codecBytes = new TextEncoder().encode('hvc1.1.6.L120.90');
    const desc = new Uint8Array([1, 1, 96, 0, 0, 0, 144, 0, 0, 0, 0, 0, 120]);
    const sample = new Uint8Array([0, 0, 0, 4, 0x26, 0x01, 0xaf, 0x00]);
    const body = new Uint8Array(22 + codecBytes.length + desc.length + sample.length);
    const dv = new DataView(body.buffer);
    body[0] = 1; body[1] = 2; body[2] = 3;
    dv.setUint16(4, 1); dv.setUint16(6, 1920); dv.setUint16(8, 1080);
    dv.setUint32(10, 1); dv.setUint32(14, 0);
    dv.setUint16(18, codecBytes.length); dv.setUint16(20, desc.length);
    body.set(codecBytes, 22); body.set(desc, 22 + codecBytes.length); body.set(sample, 22 + codecBytes.length + desc.length);
    const packet = new Uint8Array(1 + 4 + body.length);
    packet[0] = 2;
    new DataView(packet.buffer).setUint32(1, body.length);
    packet.set(body, 5);

    f.window.Desktop.receive({ t: 'desktop_data', id, bytes: packet }); await f.flush();
    assert.equal(decodedConfigs.length, 1);
    assert.equal(decodedConfigs[0].codec, 'hvc1.1.6.L120.90');
    assert.equal(decodedChunks.length, 1);
    assert.equal(f.element('empty').hidden, true);
    assert.match(f.element('status').textContent, /HEVC/);

    // Direct pointer & live FPS switch without RFB
    const before = f.sent.length;
    f.element('touch').onpointerdown({ pointerType: 'mouse', pointerId: 1, button: 0, clientX: 206, clientY: 350, preventDefault() {} });
    f.element('touch').onpointerup({ pointerType: 'mouse', pointerId: 1, button: 0, clientX: 206, clientY: 350 });
    f.window.Desktop.ui({ action: 'fps', value: 30 });
    await f.flush();
    const cmds = f.sent.slice(before).filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    assert.ok(cmds.some(c => c.op === 'pointer' && c.action === 'down' && c.button === 0));
    assert.ok(cmds.some(c => c.op === 'pointer' && c.action === 'up' && c.button === 0));
    assert.ok(cmds.some(c => c.op === 'fps' && c.fps === 30));
    f.window.Desktop.disconnected();
  } finally {
    delete (globalThis as any).VideoDecoder;
    delete (globalThis as any).EncodedVideoChunk;
    (globalThis as any).document = origDocument;
  }
});

test('viewer batches cumulative ACKs and automatically downgrades HEVC to H.264 on decoder errors', async () => {
  class FailingHevcDecoder {
    state = 'unconfigured';
    decodeQueueSize = 0;
    private out: Function;
    private err: Function;
    private isHevc = false;
    constructor(init: any) { this.out = init.output; this.err = init.error; }
    configure(cfg: any) { this.state = 'configured'; this.isHevc = String(cfg.codec).startsWith('hvc1.'); }
    decode() {
      if (this.isHevc) { this.err(new Error('HEVC unsupported')); return; }
      this.out({ displayWidth: 1280, displayHeight: 720, close() {} });
    }
    close() { this.state = 'closed'; }
  }
  class MockEncodedVideoChunk {
    init: any;
    constructor(init: any) { this.init = init; }
  }
  (globalThis as any).VideoDecoder = FailingHevcDecoder;
  (globalThis as any).EncodedVideoChunk = MockEncodedVideoChunk;
  const origDocument = (globalThis as any).document;
  try {
    const f = fixture(true, { videoCodecs: ['hevc', 'h264'] });
    (globalThis as any).document = { createElement: () => f.element('video-canvas') };
    await f.window.Desktop.start({});
    const id = f.messages.filter(m => m.t === 'desktop_open').at(-1).id;
    f.window.Desktop.receive({ t: 'desktop_ready', id }); await f.flush();

    // Host advertises cumulativeAck: 1
    f.window.Desktop.receive({
      t: 'desktop_data', id, sequence: 1,
      bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({ event: 'backend', mode: 'native', streaming: 1, flowControl: 1, cumulativeAck: 1, video: 1, codec: 'hevc', fps: 60 }))]),
    });
    await f.flush();

    const makeVideoPacket = (codecId: number, codecStr: string, seq: number) => {
      const codecBytes = new TextEncoder().encode(codecStr);
      const desc = new Uint8Array([1, 1, 96, 0, 0, 0, 144, 0, 0, 0, 0, 0, 120]);
      const sample = new Uint8Array([0, 0, 0, 4, 0x26, 0x01, 0xaf, 0x00]);
      const body = new Uint8Array(22 + codecBytes.length + desc.length + sample.length);
      const dv = new DataView(body.buffer);
      body[0] = 1; body[1] = codecId; body[2] = 3;
      dv.setUint16(4, 1); dv.setUint16(6, 1280); dv.setUint16(8, 720);
      dv.setUint32(10, seq); dv.setUint32(14, seq * 16667);
      dv.setUint16(18, codecBytes.length); dv.setUint16(20, desc.length);
      body.set(codecBytes, 22); body.set(desc, 22 + codecBytes.length); body.set(sample, 22 + codecBytes.length + desc.length);
      const packet = new Uint8Array(1 + 4 + body.length);
      packet[0] = 2;
      new DataView(packet.buffer).setUint32(1, body.length);
      packet.set(body, 5);
      return packet;
    };

    // Deliver 2 failing HEVC keyframes + 1 more packet (total 4 packets including backend)
    f.window.Desktop.receive({ t: 'desktop_data', id, sequence: 2, bytes: makeVideoPacket(2, 'hvc1.1.6.L120.90', 1) });
    f.window.Desktop.receive({ t: 'desktop_data', id, sequence: 3, bytes: makeVideoPacket(2, 'hvc1.1.6.L120.90', 2) });
    f.window.Desktop.receive({ t: 'desktop_data', id, sequence: 4, bytes: makeVideoPacket(1, 'avc1.64002a', 3) });
    await f.flush();

    const cmds = f.sent.filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    assert.ok(cmds.some(c => c.op === 'codec' && c.codec === 'h264'), 'Repeated HEVC decode errors must auto-fallback to H.264');
    const acks = cmds.filter(c => c.op === 'ack');
    assert.equal(acks.length, 1, '4 packets with cumulativeAck=1 must coalesce into 1 ACK');
    assert.equal(acks[0].sequence, 4);
    assert.equal(f.element('empty').hidden, true, 'H.264 fallback frame must render cleanly');
    f.window.Desktop.disconnected();
  } finally {
    delete (globalThis as any).VideoDecoder;
    delete (globalThis as any).EncodedVideoChunk;
    (globalThis as any).document = origDocument;
  }
});

test('missing Accessibility permission shows actionable banner without dropping live video and clears once granted', async () => {
  class SimpleDecoder {
    state = 'unconfigured';
    decodeQueueSize = 0;
    private out: Function;
    constructor(init: any) { this.out = init.output; }
    configure() { this.state = 'configured'; }
    decode() { this.out({ displayWidth: 1280, displayHeight: 720, close() {} }); }
    close() { this.state = 'closed'; }
  }
  class SimpleChunk {
    init: any;
    constructor(init: any) { this.init = init; }
  }
  (globalThis as any).VideoDecoder = SimpleDecoder;
  (globalThis as any).EncodedVideoChunk = SimpleChunk;
  const origDocument = (globalThis as any).document;
  try {
    const f = fixture(true, { videoCodecs: ['hevc'] });
    (globalThis as any).document = { createElement: () => f.element('video-canvas') };
    await f.window.Desktop.start({});
    const id = f.messages.filter(m => m.t === 'desktop_open').at(-1).id;
    f.window.Desktop.receive({ t: 'desktop_ready', id }); await f.flush();

    f.window.Desktop.receive({
      t: 'desktop_data', id, sequence: 1,
      bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({
        event: 'backend', mode: 'native', streaming: 1, flowControl: 0, video: 1, codec: 'hevc', fps: 60, accessibility: 0,
      }))]),
    });
    await f.flush();
    assert.equal(f.element('access-banner').hidden, false);

    // Clicking "去授权" requests macOS Accessibility prompt on Host
    f.element('grant-access').onclick();
    await f.flush();
    const cmds = f.sent.filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    assert.ok(cmds.some(c => c.op === 'permissions' && c.kind === 'input'));

    // Once Host reports permissions granted, banner disappears automatically
    f.window.Desktop.receive({
      t: 'desktop_data', id, sequence: 2,
      bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({ event: 'permissions', accessibility: 1 }))]),
    });
    await f.flush();
    assert.equal(f.element('access-banner').hidden, true);
    f.window.Desktop.disconnected();
  } finally {
    delete (globalThis as any).VideoDecoder;
    delete (globalThis as any).EncodedVideoChunk;
    (globalThis as any).document = origDocument;
  }
});

test('zoomed touch tap after pinch-zoom + dynamic resize emits atomic video click and recovers from dropped pointerup', async () => {
  let activeDecoder: any = null;
  class ResizeDecoder {
    state = 'unconfigured';
    decodeQueueSize = 0;
    private out: Function;
    constructor(init: any) { this.out = init.output; activeDecoder = this; }
    configure() { this.state = 'configured'; }
    decode(chunk: any) {
      const isHiRes = chunk.timestamp >= 20000;
      this.out({ displayWidth: isHiRes ? 2560 : 1440, displayHeight: isHiRes ? 1440 : 810, close() {} });
    }
    close() { this.state = 'closed'; }
  }
  class Chunk { timestamp: number; constructor(init: any) { this.timestamp = init.timestamp; } }
  (globalThis as any).VideoDecoder = ResizeDecoder;
  (globalThis as any).EncodedVideoChunk = Chunk;
  const origDocument = (globalThis as any).document;
  try {
    const f = fixture(true, { videoCodecs: ['hevc'] });
    (globalThis as any).document = { createElement: () => f.element('video-canvas') };
    await f.window.Desktop.start({});
    const id = f.messages.filter(m => m.t === 'desktop_open').at(-1).id;
    f.window.Desktop.receive({ t: 'desktop_ready', id }); await f.flush();
    f.window.Desktop.receive({
      t: 'desktop_data', id, sequence: 1,
      bytes: new Uint8Array([1, ...new TextEncoder().encode(JSON.stringify({ event: 'backend', mode: 'native', streaming: 1, flowControl: 0, video: 1, codec: 'hevc', fps: 60 }))]),
    });
    await f.flush();

    const makePacket = (w: number, h: number, ptsUs: number) => {
      const codecBytes = new TextEncoder().encode('hvc1.1.6.L120.90');
      const desc = new Uint8Array([1, 1, 96, 0, 0, 0, 144, 0, 0, 0, 0, 0, 120]);
      const sample = new Uint8Array([0, 0, 0, 4, 0x26, 0x01, 0xaf, 0x00]);
      const body = new Uint8Array(22 + codecBytes.length + desc.length + sample.length);
      const dv = new DataView(body.buffer);
      body[0] = 1; body[1] = 2; body[2] = 3;
      dv.setUint16(4, 1); dv.setUint16(6, w); dv.setUint16(8, h);
      dv.setUint32(10, 1); dv.setUint32(14, ptsUs);
      dv.setUint16(18, codecBytes.length); dv.setUint16(20, desc.length);
      body.set(codecBytes, 22); body.set(desc, 22 + codecBytes.length); body.set(sample, 22 + codecBytes.length + desc.length);
      const packet = new Uint8Array(1 + 4 + body.length);
      packet[0] = 2;
      new DataView(packet.buffer).setUint32(1, body.length);
      packet.set(body, 5);
      return packet;
    };

    f.window.Desktop.receive({ t: 'desktop_data', id, sequence: 2, bytes: makePacket(1440, 810, 1000) });
    await f.flush();

    const touch = f.element('touch');
    // 1. Two-finger pinch to ~300% zoom, deliberately dropping pointerup for pointerId=11 (iOS WebKit edge-lift bug!)
    touch.onpointerdown({ pointerType: 'touch', pointerId: 10, isPrimary: true, clientX: 160, clientY: 350, preventDefault() {} });
    touch.onpointerdown({ pointerType: 'touch', pointerId: 11, isPrimary: false, clientX: 260, clientY: 350, preventDefault() {} });
    touch.onpointermove({ pointerType: 'touch', pointerId: 10, clientX: 60, clientY: 350 });
    touch.onpointermove({ pointerType: 'touch', pointerId: 11, clientX: 360, clientY: 350 });
    touch.onpointerup({ pointerType: 'touch', pointerId: 10, clientX: 60, clientY: 350 });
    // Note: pointerId 11 never fires pointerup — simulates WKWebView lost pointer after wide pinch!

    // Dynamic 2560x1440 upgrade arrives while zoomed
    f.window.Desktop.receive({ t: 'desktop_data', id, sequence: 3, bytes: makePacket(2560, 1440, 30000) });
    await f.flush();
    assert.ok(activeDecoder);

    // 2. User now taps with a fresh single finger (with 10px thumb roll < 12px tap slop)
    const before = f.sent.length;
    touch.onpointerdown({ pointerType: 'touch', pointerId: 12, isPrimary: true, clientX: 206, clientY: 350, preventDefault() {} });
    touch.onpointermove({ pointerType: 'touch', pointerId: 12, clientX: 214, clientY: 355 });
    touch.onpointerup({ pointerType: 'touch', pointerId: 12, clientX: 214, clientY: 355 });
    await f.flush();

    const cmds = f.sent.slice(before).filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    const clicks = cmds.filter(c => c.op === 'pointer' && c.action === 'click');
    assert.equal(clicks.length, 1, 'Zoomed tap after leaked pinch pointer must emit exactly one atomic left click');
    assert.equal(clicks[0].button, 0);
    assert.equal(cmds.filter(c => c.op === 'pointer' && c.action === 'move').length, 0, 'Atomic video click must not emit spurious move/drag');

    // 3. Real iOS WKWebView event order: pointerdown fires IMMEDIATELY BEFORE touchstart(touches.length=1).
    // touchstart must NEVER clear the live finger or swallow the click!
    const beforeIosTap = f.sent.length;
    const onTouchStart = f.events.get('touch:touchstart')!;
    const onTouchMove = f.events.get('touch:touchmove')!;
    const onTouchEnd = f.events.get('touch:touchend')!;
    touch.onpointerdown({ pointerType: 'touch', pointerId: 20, isPrimary: true, clientX: 206, clientY: 350, preventDefault() {} });
    onTouchStart({ touches: [{ identifier: 20 }], preventDefault() {} });
    touch.onpointermove({ pointerType: 'touch', pointerId: 20, clientX: 208, clientY: 352 });
    onTouchMove({ touches: [{ identifier: 20 }], preventDefault() {} });
    touch.onpointerup({ pointerType: 'touch', pointerId: 20, clientX: 208, clientY: 352 });
    onTouchEnd({ touches: [] });
    await f.flush();

    const iosCmds = f.sent.slice(beforeIosTap).filter(b => b[0] === 1).map(b => JSON.parse(new TextDecoder().decode(new Uint8Array(b.slice(1)))));
    const iosClicks = iosCmds.filter(c => c.op === 'pointer' && c.action === 'click');
    assert.equal(iosClicks.length, 1, 'iOS WKWebView pointerdown->touchstart->pointerup must emit a real click');
    assert.equal(iosClicks[0].button, 0);
    f.window.Desktop.disconnected();
  } finally {
    delete (globalThis as any).VideoDecoder;
    delete (globalThis as any).EncodedVideoChunk;
    (globalThis as any).document = origDocument;
  }
});
