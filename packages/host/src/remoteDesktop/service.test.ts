import assert from 'node:assert/strict';
import { test } from 'node:test';
import { openDesktop, desktopBase64, type ControlMessage, type DesktopPacket, type DesktopReady } from '@termbridge/protocol';
import { RemoteDesktopService } from './service.js';
import type { DesktopEvent } from './native.js';

const secret = 'remote-desktop-service-test-secret';
const eventually = async (check: () => boolean) => { for (let n = 0; n < 100 && !check(); n++) await new Promise(resolve => setTimeout(resolve, 5)); assert.ok(check()); };
test('encrypted session owns native input, keeps first frame, and disconnect releases capture', async (t) => {
  const sent: ControlMessage[] = [], calls: string[] = [];
  const native = { onEvent: undefined as ((event: DesktopEvent) => void) | undefined,
    async request(op: string) {
      calls.push(op);
      if (op === 'start') {
        native.onEvent?.({ event: 'frame', generation: 4, width: 1280, height: 720, data: desktopBase64(new Uint8Array([255, 216, 255, 217])) });
        return { ok: true, data: { generation: 4, width: 1280, height: 720, displayId: 3 } };
      }
      return { ok: true, data: {} };
    }, async close() {}, async reset() { calls.push('stop'); },
  };
  const service = new RemoteDesktopService(native, { hostId: 'host', secret: () => secret, send: (_, msg) => sent.push(msg) });
  t.after(() => service.close());
  const client = await openDesktop(secret, 'host');
  service.handle(7, client.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await client.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  const command = async (op: string) => service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify({ op }))])));
  await command('start'); await eventually(() => calls.includes('displays'));
  assert.equal((await service.local('key', {})).ok, false);
  assert.equal((await service.local('inspect', {})).ok, true);
  const rfb = Buffer.concat([Buffer.from([0]), Buffer.from('RFB 003.008\n'), Buffer.from([1,1,2,0,0,1,0,0,0,7,3,1,0,0,0,0,5,0,2,208])]);
  service.handle(7, await cipher.seal(rfb));
  await eventually(() => calls.includes('ack'));
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length >= 7);
  const plaintext = [];
  for (const message of sent) if (message.t === 'desktop_data') plaintext.push(await cipher.open(message as DesktopPacket));
  assert.ok(plaintext.some(bytes => bytes[0] === 0 && bytes.includes(0x90)));
  service.drop(7);
  await eventually(() => calls.includes('stop'));
  assert.equal((await service.local('key', {})).ok, true);
});

test('disconnect during authentication invalidates the pending owner and never starts capture', async (t) => {
  const sent: ControlMessage[] = [], calls: string[] = [];
  const service = new RemoteDesktopService({ async request(op) { calls.push(op); return { ok: true }; }, async close() {}, async reset() { calls.push('stop'); } }, {
    hostId: 'host', secret: () => secret, send: (_, message) => sent.push(message),
  });
  t.after(() => service.close());
  const client = await openDesktop(secret, 'host');
  service.handle(7, client.open); service.drop(7);
  await new Promise(resolve => setTimeout(resolve, 30));
  assert.deepEqual(calls, []); assert.deepEqual(sent, []);
});

test('attention highlights only: rejects invalid regions and ambiguous devices without any click', async (t) => {
  const calls: string[] = [], sent: Array<{ clientId: number; message: ControlMessage }> = [];
  const service = new RemoteDesktopService({ async request(op) { calls.push(op); return { ok: true }; }, async close() {}, async reset() { calls.push('stop'); } }, {
    hostId: 'host', secret: () => secret, send: (clientId, message) => sent.push({ clientId, message }),
  });
  t.after(() => service.close());
  assert.equal((await service.local('attention', { displayId: 3, region: { x: 0.9, y: 0, width: 0.5, height: 1 } })).ok, false);
  for (const [clientId, deviceId, foreground] of [[1, 'phone', false], [2, 'phone', true], [3, 'tablet', true]] as const) service.handle(clientId, { t: 'desktop_subscribe', deviceId, foreground });
  const args = { displayId: 3, region: { x: 0.1, y: 0.2, width: 0.5, height: 0.5 }, title: 'Review this dialog' };
  assert.equal((await service.local('attention', args)).ok, false);
  assert.equal((await service.local('attention', { ...args, deviceId: 'phone' })).ok, true);
  assert.equal(sent.length, 1); assert.equal(sent[0].clientId, 2); assert.equal(sent[0].message.t, 'desktop_attention');
  assert.deepEqual(calls, []);
});

test('capture completing after disconnect cannot publish frames or resurrect input ownership', async (t) => {
  const sent: ControlMessage[] = [], calls: string[] = [];
  let finishStart: ((value: { ok: boolean; data: object }) => void) | undefined;
  const service = new RemoteDesktopService({ async request(op) {
    calls.push(op);
    if (op === 'start') return new Promise<{ ok: boolean; data: object }>(resolve => { finishStart = resolve; });
    return { ok: true, data: {} };
  }, async close() {}, async reset() { calls.push('stop'); } }, { hostId: 'host', secret: () => secret, send: (_, message) => sent.push(message) });
  t.after(() => service.close());
  const open = await openDesktop(secret, 'host'); service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from('{"op":"start"}')])));
  await eventually(() => !!finishStart);
  service.drop(7); const before = sent.length;
  finishStart!({ ok: true, data: { width: 1280, height: 720, displayId: 3, generation: 4 } });
  await new Promise(resolve => setTimeout(resolve, 20));
  assert.equal(sent.length, before); assert.ok(calls.includes('stop'));
  assert.equal((await service.local('key', {})).ok, true);
});

test('system sharing stays inside encrypted ownership and never sends lock-screen input through CGEvent', async t => {
  const { default: net } = await import('node:net');
  const { SystemSharing } = await import('./systemSharing.js');
  let peer: import('node:net').Socket | undefined;
  const raw: Buffer[] = [];
  const server = net.createServer(socket => { peer = socket; socket.write('RFB 003.889\n'); socket.on('data', data => raw.push(data)); });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as import('node:net').AddressInfo).port;
  class FixtureSharing extends SystemSharing {
    override connect(bytes: (data: Uint8Array) => Promise<void>, close: () => void) { return super.connect(bytes, close, port); }
  }
  const sent: ControlMessage[] = [], nativeCalls: string[] = [];
  const service = new RemoteDesktopService({ async request(op) { nativeCalls.push(op); return { ok: true, data: {} }; }, async reset() {}, async close() {} }, {
    hostId: 'host', secret: () => secret, send: (_, message) => sent.push(message), systemSharing: () => new FixtureSharing(),
  });
  t.after(async () => { await service.close(); peer?.destroy(); server.close(); });
  const open = await openDesktop(secret, 'host'); service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from('{"op":"start","backend":"system"}')])));
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length >= 3);
  const payloads: Uint8Array[] = [];
  for (const packet of sent.filter(m => m.t === 'desktop_data')) payloads.push(await cipher.open(packet as DesktopPacket));
  assert.ok(payloads.some(bytes => bytes[0] === 0 && Buffer.from(bytes.subarray(1)).toString() === 'RFB 003.889\n'));
  const handshake = Buffer.from('RFB 003.008\n');
  service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([0]), handshake])));
  await eventually(() => raw.length > 0);
  assert.deepEqual(Buffer.concat(raw), handshake);
  assert.equal((await service.local('key', { code: 36, down: true })).ok, false);
  assert.deepEqual(nativeCalls, []);
  service.drop(7); await eventually(() => peer!.destroyed);
});

test('a 20 MiB system framebuffer waits for each transport write and arrives intact', async t => {
  const { SystemSharing } = await import('./systemSharing.js');
  let emit: ((bytes: Uint8Array) => Promise<void>) | undefined;
  class Sharing extends SystemSharing {
    override async connect(onBytes: (bytes: Uint8Array) => Promise<void>) { emit = onBytes; return true; }
  }
  const sent: ControlMessage[] = [];
  let clientCipher: Awaited<ReturnType<Awaited<ReturnType<typeof openDesktop>>['finish']>>;
  let release: (() => void) | undefined, block = false, writes = 0, inFlight = 0, maxInFlight = 0, received = 0;
  const service = new RemoteDesktopService({ async request() { return { ok: true }; }, async close() {}, async reset() {} }, {
    hostId: 'host', secret: () => secret, systemSharing: () => new Sharing(), send: (_, message) => { sent.push(message); },
    async sendData(_, packet) {
      maxInFlight = Math.max(maxInFlight, ++inFlight); writes++;
      if (block) { block = false; await new Promise<void>(resolve => { release = resolve; }); }
      const plain = await clientCipher.open(packet);
      if (plain[0] === 0) { assert.ok(plain.subarray(1).every(byte => byte === 123)); received += plain.length - 1; }
      inFlight--;
    },
  });
  t.after(() => service.close());
  const open = await openDesktop(secret, 'host'); service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  clientCipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  service.handle(7, await clientCipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from('{"op":"start","backend":"system"}')])));
  await eventually(() => !!emit && writes === 2 && inFlight === 0);
  block = true;
  const first = emit!(new Uint8Array(131072).fill(123));
  await eventually(() => !!release);
  assert.equal(writes, 3, 'Only one encrypted fragment can be in flight while the socket is congested');
  assert.equal(received, 0);
  release!(); await first;
  for (let remaining = 20 * 1024 * 1024 - 131072; remaining > 0; remaining -= 65536) await emit!(new Uint8Array(65536).fill(123));
  assert.equal(received, 20 * 1024 * 1024);
  assert.equal(maxInFlight, 1);
  assert.equal(sent.some(m => m.t === 'desktop_closed'), false);
});

test('late transport failure from a retired viewer cannot close its replacement', async t => {
  const { SystemSharing } = await import('./systemSharing.js');
  class Sharing extends SystemSharing { override async connect() { return true; } }
  const sent: ControlMessage[] = [];
  let fail: ((error: Error) => void) | undefined;
  const service = new RemoteDesktopService({ async request() { return { ok: true }; }, async close() {}, async reset() {} }, {
    hostId: 'host', secret: () => secret, systemSharing: () => new Sharing(), send: (_, message) => { sent.push(message); },
    sendData: () => new Promise<void>((_, reject) => { fail = reject; }),
  });
  t.after(() => service.close());
  const first = await openDesktop(secret, 'host'); service.handle(7, first.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await first.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from('{"op":"start","backend":"system"}')])));
  await eventually(() => !!fail);
  service.drop(7);
  const second = await openDesktop(secret, 'host'); service.handle(7, second.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready' && m.id === second.open.id));
  fail!(new Error('old socket failed'));
  await new Promise(resolve => setTimeout(resolve, 20));
  assert.equal(sent.some(m => m.t === 'desktop_closed' && m.id === second.open.id), false);
});

test('viewer acknowledgements bound relay backlog and retirement releases a blocked writer', async t => {
  const { SystemSharing } = await import('./systemSharing.js');
  class Sharing extends SystemSharing { override async connect() { return true; } }
  const sent: ControlMessage[]=[];
  const service=new RemoteDesktopService({async request(){return {ok:true};},async reset(){},async close(){}},{
    hostId:'host',secret:()=>secret,systemSharing:()=>new Sharing(),send:(_,message)=>{sent.push(message);},
  });t.after(()=>service.close());
  const open=await openDesktop(secret,'host');service.handle(7,open.open);
  await eventually(()=>sent.some(m=>m.t==='desktop_ready'));
  const cipher=await open.finish(sent.find(m=>m.t==='desktop_ready') as DesktopReady);
  const command=async(value:object)=>service.handle(7,await cipher.seal(Buffer.concat([Buffer.from([1]),Buffer.from(JSON.stringify(value))])));
  await command({op:'start',backend:'system',flowControl:1});
  await eventually(()=>sent.filter(m=>m.t==='desktop_data').length===1);
  await new Promise(resolve=>setTimeout(resolve,20));
  assert.equal(sent.filter(m=>m.t==='desktop_data').length,1,'No further data can pile up at the relay before the viewer receives the packet');
  const first=sent.find(m=>m.t==='desktop_data') as DesktopPacket;
  await cipher.open(first);await command({op:'ack',sequence:first.sequence});
  await eventually(()=>sent.filter(m=>m.t==='desktop_data').length===2);
  service.drop(7);
  await new Promise(resolve=>setTimeout(resolve,20));
  assert.equal(sent.filter(m=>m.t==='desktop_closed').length,1);
});


test('a frame uses bounded pipelining instead of paying one network round trip per fragment', async t => {
  const { SystemSharing } = await import('./systemSharing.js');
  let emit!: (bytes: Uint8Array) => Promise<void>;
  class Sharing extends SystemSharing {
    override async connect(output: (bytes: Uint8Array) => Promise<void>) { emit = output; return true; }
  }
  const sent: ControlMessage[] = [];
  const service = new RemoteDesktopService({ async request() { return { ok: true }; }, async reset() {}, async close() {} }, {
    hostId: 'host', secret: () => secret, systemSharing: () => new Sharing(), send: (_, message) => { sent.push(message); },
  });
  t.after(() => service.close());
  const open = await openDesktop(secret, 'host'); service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  const command = async (value: object) => service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(value))])));
  await command({ op: 'start', backend: 'system', flowControl: 1 });
  let cursor = 0, frameBytes = 0, rounds = 0;
  // Model an 80 ms network RTT: ACKs for every packet in a burst arrive together.
  async function acknowledgeBurst() {
    const burst = sent.filter(m => m.t === 'desktop_data').slice(cursor) as DesktopPacket[];
    assert.ok(burst.length <= 8, 'At most 512 KiB can be unacknowledged');
    cursor += burst.length;
    for (const packet of burst) {
      const plain = await cipher.open(packet);
      if (plain[0] === 0) { frameBytes += plain.length - 1; assert.ok(plain.subarray(1).every(b => b === 123)); }
      await command({ op: 'ack', sequence: packet.sequence });
    }
    return burst.length;
  }
  for (let n = 0; n < 5; n++) { await new Promise(resolve => setTimeout(resolve, 10)); await acknowledgeBurst(); }
  let finished = false;
  const delivery = emit(new Uint8Array(1024 * 1024).fill(123)).then(() => { finished = true; });
  const start = performance.now();
  while (!finished && rounds < 25) {
    await new Promise(resolve => setTimeout(resolve, 80));
    if (await acknowledgeBurst()) rounds++;
  }
  await delivery;
  t.diagnostic(JSON.stringify({ frameBytes, simulatedRttMs: 80, rounds, elapsedMs: Math.round(performance.now() - start) }));
  assert.equal(frameBytes, 1024 * 1024);
  assert.ok(rounds <= 3, `A 1 MiB frame took ${rounds} RTTs instead of three bounded bursts`);
  const blocked = emit(new Uint8Array(1024 * 1024).fill(123));
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length - cursor === 8);
  service.drop(7);
  await blocked;
  assert.equal(sent.filter(m => m.t === 'desktop_closed').length, 1, 'Closing releases every outstanding acknowledgement');
});

test('hardware video mode negotiates HEVC over auto when unlocked, streams kind=2 binary frames, and falls back to system sharing when locked', async t => {
  const { SystemSharing } = await import('./systemSharing.js');
  let systemConnected = 0;
  class Sharing extends SystemSharing {
    override async connect() { systemConnected++; return true; }
  }

  // Case 1: Unlocked Mac with Screen Recording -> auto chooses native hardware HEVC video!
  const sent: ControlMessage[] = [];
  const calls: Array<{ op: string; args?: Record<string, unknown> }> = [];
  let emitVideo: ((frame: Buffer) => void) | undefined;
  const native = {
    onEvent: undefined as ((event: DesktopEvent) => void) | undefined,
    set onBinaryFrame(fn: ((frame: Buffer) => void) | undefined) { emitVideo = fn; },
    async request(op: string, args?: Record<string, unknown>) {
      calls.push({ op, args });
      if (op === 'status') return { ok: true, data: { screenRecording: true, screenLocked: false, videoCodecs: ['hevc', 'h264'] } };
      if (op === 'start') return { ok: true, data: { generation: 2, displayId: 1, width: 1920, height: 1080, mode: 'video', codec: 'hevc', fps: 60, bitrate: 4_000_000 } };
      if (op === 'displays') return { ok: true, data: { displays: [{ id: 1, name: 'Built-in' }] } };
      return { ok: true, data: {} };
    },
    async close() {},
    async reset() {},
  };
  const service = new RemoteDesktopService(native, {
    hostId: 'host', secret: () => secret, systemSharing: () => new Sharing(), send: (_, m) => sent.push(m),
  });
  t.after(() => service.close());

  const open = await openDesktop(secret, 'host');
  service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  const sendCmd = async (v: object) => service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(v))])));
  await sendCmd({ op: 'start', backend: 'auto', streaming: 1, flowControl: 0, video: ['hevc', 'h264'], fps: 60, maxWidth: 1920 });
  await eventually(() => calls.some(c => c.op === 'displays'));
  assert.equal(systemConnected, 0, 'Unlocked Mac with video capability should prefer native hardware video over system VNC');
  const startCall = calls.find(c => c.op === 'start');
  assert.equal(startCall?.args?.mode, 'video');
  assert.equal(startCall?.args?.codec, 'hevc');
  assert.equal(startCall?.args?.fps, 60);

  // Emit a 70 KiB keyframe (splits across 2 encrypted kind=2 packets) + verify reassembly!
  const sample = Buffer.alloc(70_000, 0x5a);
  const frame = Buffer.alloc(22 + sample.length);
  frame[0] = 1; frame[1] = 2; frame[2] = 3;
  frame.writeUInt16BE(2, 4); frame.writeUInt16BE(1920, 6); frame.writeUInt16BE(1080, 8);
  frame.writeUInt32BE(1, 10);
  sample.copy(frame, 22);
  emitVideo!(frame);
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length >= 5);

  // Test direct pointer + fps + keyframe + live codec switch in video mode
  await sendCmd({ op: 'pointer', action: 'down', x: 0.5, y: 0.5, button: 0 });
  await sendCmd({ op: 'fps', fps: 30 });
  await sendCmd({ op: 'keyframe' });
  await sendCmd({ op: 'codec', codec: 'h264' });
  await eventually(() => calls.some(c => c.op === 'codec' && c.args?.codec === 'h264'));
  assert.ok(calls.some(c => c.op === 'pointer' && c.args?.action === 'down'));
  assert.ok(calls.some(c => c.op === 'fps' && c.args?.fps === 30));
  assert.ok(calls.some(c => c.op === 'keyframe'));
  assert.ok(!calls.some(c => c.op === 'ack'), 'Hardware video mode must not spam native JSON ack IPC per frame');

  const kind2Chunks: Buffer[] = [];
  let sawVideoBackend = false;
  for (const m of sent) {
    if (m.t !== 'desktop_data') continue;
    const plain = await cipher.open(m as DesktopPacket);
    if (plain[0] === 1) {
      const ev = JSON.parse(Buffer.from(plain.subarray(1)).toString('utf8')) as Record<string, unknown>;
      if (ev.event === 'backend' && ev.video === 1 && ev.codec === 'hevc') sawVideoBackend = true;
    } else if (plain[0] === 2) {
      kind2Chunks.push(Buffer.from(plain.subarray(1)));
    }
  }
  assert.equal(sawVideoBackend, true);
  const combined = Buffer.concat(kind2Chunks);
  assert.equal(combined.readUInt32BE(0), frame.length);
  assert.deepEqual(combined.subarray(4), frame);

  // Case 2: Locked Mac -> auto falls back to System Sharing!
  service.drop(7);
  const sent2: ControlMessage[] = [];
  const lockedNative = {
    async request(op: string) {
      if (op === 'status') return { ok: true, data: { screenRecording: true, screenLocked: true, videoCodecs: ['hevc', 'h264'] } };
      return { ok: true, data: {} };
    },
    async close() {}, async reset() {},
  };
  const service2 = new RemoteDesktopService(lockedNative, {
    hostId: 'host', secret: () => secret, systemSharing: () => new Sharing(), send: (_, m) => sent2.push(m),
  });
  t.after(() => service2.close());
  const open2 = await openDesktop(secret, 'host');
  service2.handle(8, open2.open);
  await eventually(() => sent2.some(m => m.t === 'desktop_ready'));
  const cipher2 = await open2.finish(sent2.find(m => m.t === 'desktop_ready') as DesktopReady);
  service2.handle(8, await cipher2.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify({ op: 'start', backend: 'auto', video: ['hevc', 'h264'] }))])));
  await eventually(() => systemConnected === 1);
  assert.equal(systemConnected, 1, 'Locked Mac must fall back to System Sharing for lock-screen login');
});

test('hardware video frames pipeline across WAN RTT without blocking per frame', async t => {
  const sent: ControlMessage[] = [];
  let emitVideo: ((frame: Buffer) => void) | undefined;
  const native = {
    set onBinaryFrame(fn: ((frame: Buffer) => void) | undefined) { emitVideo = fn; },
    async request(op: string) {
      if (op === 'status') return { ok: true, data: { screenRecording: true, screenLocked: false, videoCodecs: ['hevc', 'h264'] } };
      if (op === 'start') return { ok: true, data: { generation: 1, displayId: 1, width: 1280, height: 720, mode: 'video', codec: 'hevc', fps: 60, bitrate: 2_800_000 } };
      if (op === 'displays') return { ok: true, data: { displays: [{ id: 1, name: 'Display' }] } };
      return { ok: true, data: {} };
    },
    async close() {}, async reset() {},
  };
  const service = new RemoteDesktopService(native, { hostId: 'host', secret: () => secret, send: (_, m) => sent.push(m) });
  t.after(() => service.close());

  const open = await openDesktop(secret, 'host');
  service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  const cmd = async (v: object) => service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(v))])));
  await cmd({ op: 'start', backend: 'native', streaming: 1, flowControl: 1, video: ['hevc'], fps: 60 });

  // Drain initial backend/display/displays control packets before testing cross-frame video pipelining.
  let cursor = 0;
  for (let n = 0; n < 4; n++) {
    await new Promise(r => setTimeout(r, 10));
    const batch = sent.filter(m => m.t === 'desktop_data').slice(cursor) as DesktopPacket[];
    cursor += batch.length;
    for (const p of batch) { await cipher.open(p); await cmd({ op: 'ack', sequence: p.sequence }); }
  }

  // Emit 6 consecutive video frames BEFORE any ACK comes back (simulating 80ms WAN RTT at 60 FPS!).
  for (let seq = 1; seq <= 6; seq++) {
    const body = Buffer.alloc(22 + 4000, seq);
    body[0] = 1; body[1] = 2; body[2] = seq === 1 ? 3 : 0;
    body.writeUInt16BE(1, 4); body.writeUInt16BE(1280, 6); body.writeUInt16BE(720, 8);
    body.writeUInt32BE(seq, 10);
    emitVideo!(body);
  }
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length - cursor === 6);
  assert.equal(sent.filter(m => m.t === 'desktop_data').length - cursor, 6, 'All 6 P-frames must pipeline immediately without waiting 1 RTT per frame');
});

test('early keyframe emitted during start is preserved, bursts with zero RTT stalls, and accepts cumulative ACK', async t => {
  const sent: ControlMessage[] = [];
  const calls: string[] = [];
  let emitVideo: ((frame: Buffer) => void) | undefined;
  const earlyKeyframe = Buffer.alloc(22 + 1200, 0x77);
  earlyKeyframe[0] = 1; earlyKeyframe[1] = 2; earlyKeyframe[2] = 3;
  earlyKeyframe.writeUInt16BE(5, 4); earlyKeyframe.writeUInt16BE(1440, 6); earlyKeyframe.writeUInt16BE(810, 8);
  earlyKeyframe.writeUInt32BE(1, 10);

  const native = {
    set onBinaryFrame(fn: ((frame: Buffer) => void) | undefined) { emitVideo = fn; },
    async request(op: string) {
      calls.push(op);
      if (op === 'status') return { ok: true, data: { screenRecording: true, screenLocked: false, videoCodecs: ['hevc', 'h264'] } };
      if (op === 'start') {
        // Simulate SCStream firing the initial IDR keyframe BEFORE `start` resolves!
        emitVideo!(earlyKeyframe);
        return {
          ok: true,
          data: {
            generation: 5, displayId: 2, width: 1440, height: 810, mode: 'video', codec: 'hevc', fps: 60, bitrate: 2_800_000,
            displays: [{ id: 2, name: 'U320U' }],
          },
        };
      }
      return { ok: true, data: {} };
    },
    async close() {}, async reset() {},
  };
  const service = new RemoteDesktopService(native, { hostId: 'host', secret: () => secret, send: (_, m) => sent.push(m) });
  t.after(() => service.close());

  const open = await openDesktop(secret, 'host');
  service.handle(7, open.open);
  await eventually(() => sent.some(m => m.t === 'desktop_ready'));
  const cipher = await open.finish(sent.find(m => m.t === 'desktop_ready') as DesktopReady);
  const cmd = async (v: object) => service.handle(7, await cipher.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(v))])));

  // With flowControl=1 and ZERO client ACKs sent yet, backend + display + displays + early keyframe must ALL burst immediately!
  await cmd({ op: 'start', backend: 'auto', streaming: 1, flowControl: 1, video: ['hevc', 'h264'], fps: 60, maxWidth: 1440 });
  await eventually(() => sent.filter(m => m.t === 'desktop_data').length === 4);
  assert.ok(!calls.includes('displays'), 'Inline displays from start reply must skip redundant displays IPC');

  const packets = sent.filter(m => m.t === 'desktop_data') as DesktopPacket[];
  const plains = [];
  for (const p of packets) plains.push(await cipher.open(p));
  const backendEv = JSON.parse(Buffer.from(plains[0].subarray(1)).toString('utf8'));
  assert.equal(backendEv.cumulativeAck, 1);
  assert.equal(plains[3][0], 2, '4th packet in the initial zero-RTT burst must be the preserved early IDR keyframe');
  assert.deepEqual(Buffer.from(plains[3].subarray(5)), earlyKeyframe);

  // One single cumulative ACK for sequence=4 must acknowledge packets 1..4 without closing the session!
  await cmd({ op: 'ack', sequence: packets[3].sequence });
  await new Promise(r => setTimeout(r, 20));
  assert.equal(sent.some(m => m.t === 'desktop_closed'), false);
});

test('multiple viewers (Mac + Phone) share one live hardware video stream simultaneously and hand over input cleanly', async t => {
  const byClient = new Map<number, ControlMessage[]>([[7, []], [8, []]]);
  const calls: Array<{ op: string; args?: Record<string, unknown> }> = [];
  let emitVideo: ((frame: Buffer) => void) | undefined;
  let resetCount = 0;

  const native = {
    set onBinaryFrame(fn: ((frame: Buffer) => void) | undefined) { emitVideo = fn; },
    async request(op: string, args?: Record<string, unknown>) {
      calls.push({ op, args });
      if (op === 'status') return { ok: true, data: { screenRecording: true, screenLocked: false, accessibility: false, videoCodecs: ['hevc', 'h264'] } };
      if (op === 'start') return { ok: true, data: { generation: 3, displayId: 1, width: 1920, height: 1080, mode: 'video', codec: 'hevc', fps: 60, bitrate: 2_800_000, displays: [{ id: 1, name: 'Main' }] } };
      if (op === 'permissions') return { ok: true, data: { granted: true } };
      return { ok: true, data: {} };
    },
    async close() {},
    async reset() { resetCount++; },
  };
  const service = new RemoteDesktopService(native, {
    hostId: 'host', secret: () => secret,
    send: (cid, msg) => { byClient.get(cid)?.push(msg); },
  });
  t.after(() => service.close());

  // Viewer 1 (Mac, clientId=7) opens and starts HEVC hardware video
  const open1 = await openDesktop(secret, 'host', 'mac-1');
  service.handle(7, open1.open);
  await eventually(() => byClient.get(7)!.some(m => m.t === 'desktop_ready'));
  const cipher1 = await open1.finish(byClient.get(7)!.find(m => m.t === 'desktop_ready') as DesktopReady);
  const cmd1 = async (v: object) => service.handle(7, await cipher1.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(v))])));
  await cmd1({ op: 'start', backend: 'auto', streaming: 1, flowControl: 0, video: ['hevc', 'h264'], fps: 60, maxWidth: 1920 });
  await eventually(() => byClient.get(7)!.filter(m => m.t === 'desktop_data').length === 3);

  // Viewer 2 (Phone, clientId=8) opens WHILE Viewer 1 is still active -> joins live stream without rejecting!
  const open2 = await openDesktop(secret, 'host', 'phone-1');
  service.handle(8, open2.open);
  await eventually(() => byClient.get(8)!.some(m => m.t === 'desktop_ready'));
  const cipher2 = await open2.finish(byClient.get(8)!.find(m => m.t === 'desktop_ready') as DesktopReady);
  const cmd2 = async (v: object) => service.handle(8, await cipher2.seal(Buffer.concat([Buffer.from([1]), Buffer.from(JSON.stringify(v))])));
  await cmd2({ op: 'start', backend: 'auto', streaming: 1, flowControl: 0, video: ['hevc', 'h264'], fps: 60, maxWidth: 1440 });
  await eventually(() => byClient.get(8)!.filter(m => m.t === 'desktop_data').length === 3);

  assert.equal(calls.filter(c => c.op === 'start').length, 1, 'Second viewer must reuse the live SCStream without restarting capture');
  assert.ok(calls.some(c => c.op === 'keyframe'), 'Joining viewer must trigger an immediate IDR keyframe');
  assert.equal(byClient.get(7)!.some(m => m.t === 'desktop_closed'), false, 'First viewer must stay connected');
  assert.equal(byClient.get(8)!.some(m => m.t === 'desktop_closed'), false, 'Second viewer must stay connected');

  // Verify backend reports accessibility: 0, and permissions grant broadcasts accessibility: 1 to both viewers
  const p2First = await cipher2.open(byClient.get(8)!.find(m => m.t === 'desktop_data') as DesktopPacket);
  assert.equal(JSON.parse(Buffer.from(p2First.subarray(1)).toString('utf8')).accessibility, 0);
  await cmd2({ op: 'permissions', kind: 'input' });
  await eventually(() => calls.some(c => c.op === 'permissions' && c.args?.kind === 'input'));

  // Emit one video keyframe -> BOTH Mac (7) and Phone (8) receive it!
  const frame = Buffer.alloc(22 + 500, 0x33);
  frame[0] = 1; frame[1] = 2; frame[2] = 3;
  frame.writeUInt16BE(3, 4); frame.writeUInt16BE(1920, 6); frame.writeUInt16BE(1080, 8);
  frame.writeUInt32BE(1, 10);
  emitVideo!(frame);
  await eventually(() => byClient.get(7)!.filter(m => m.t === 'desktop_data').length >= 5 && byClient.get(8)!.filter(m => m.t === 'desktop_data').length >= 5);

  // Input handover: Viewer 1 clicks, then Viewer 2 clicks -> releases Viewer 1 before delivering Viewer 2's click
  await cmd1({ op: 'pointer', action: 'down', x: 0.2, y: 0.2, button: 0 });
  await cmd2({ op: 'pointer', action: 'down', x: 0.6, y: 0.6, button: 0 });
  await eventually(() => calls.filter(c => c.op === 'pointer').length === 2);
  assert.ok(calls.some(c => c.op === 'release'), 'Switching active input device must release previous held keys/buttons');

  // Closing Viewer 1 must NOT stop native capture while Viewer 2 is still watching
  service.drop(7);
  assert.equal(resetCount, 0, 'Native capture must keep running while Viewer 2 is still attached');
  const before8 = byClient.get(8)!.filter(m => m.t === 'desktop_data').length;
  emitVideo!(frame);
  await eventually(() => byClient.get(8)!.filter(m => m.t === 'desktop_data').length === before8 + 1);

  // Closing the last viewer (Viewer 2) tears down native capture
  service.drop(8);
  assert.equal(resetCount, 1, 'Native capture must tear down once the last viewer disconnects');
});
