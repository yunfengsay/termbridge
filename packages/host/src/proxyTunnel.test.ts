import assert from 'node:assert/strict';
import { createServer, type AddressInfo } from 'node:net';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import type { ProxyTunnelMessage, ProxyTunnelPolicy } from '@termbridge/protocol';
import {
  isLoopbackTunnelHost,
  normalizeTunnelHost,
  ProxyTunnelManager,
  proxyTunnelFramePriority,
} from './proxyTunnel.js';
import { PriorityRelaySender, type PrioritySink } from './priorityQueue.js';

function waitFor<T>(fn: () => T | undefined, timeoutMs = 3000): Promise<T> {
  const start = Date.now();
  return new Promise((resolve, reject) => {
    const tick = () => {
      const value = fn();
      if (value !== undefined) return resolve(value);
      if (Date.now() - start > timeoutMs) return reject(new Error('timed out waiting for condition'));
      setTimeout(tick, 10);
    };
    tick();
  });
}

test('normalizeTunnelHost and isLoopbackTunnelHost handle IPv4/IPv6/0.0.0.0 safely', () => {
  assert.equal(normalizeTunnelHost('0.0.0.0'), '127.0.0.1');
  assert.equal(normalizeTunnelHost('[::]'), '127.0.0.1');
  assert.equal(normalizeTunnelHost('[::1]'), '::1');
  assert.equal(normalizeTunnelHost('app.localhost'), '127.0.0.1');
  assert.equal(normalizeTunnelHost('127-0-1-5.loopback.localhost'), '127.0.1.5');
  assert.equal(normalizeTunnelHost('ip6.loopback.localhost'), '::1');
  assert.equal(normalizeTunnelHost('bad host/path'), undefined);
  assert.equal(isLoopbackTunnelHost('127.0.0.1'), true);
  assert.equal(isLoopbackTunnelHost('127.0.1.5'), true);
  assert.equal(isLoopbackTunnelHost('localhost'), true);
  assert.equal(isLoopbackTunnelHost('foo.localhost'), true);
  assert.equal(isLoopbackTunnelHost('::1'), true);
  assert.equal(isLoopbackTunnelHost('192.168.0.177'), false);
  assert.equal(isLoopbackTunnelHost('example.com'), false);
});

test('ProxyTunnelManager tunnels full-duplex HTTP bytes and writes metadata audit log', async () => {
  const auditDir = mkdtempSync(join(tmpdir(), 'tb-tunnel-audit-'));
  const server = createServer((socket) => {
    socket.on('data', (chunk) => {
      if (chunk.toString('utf8').includes('GET /ping')) {
        socket.end('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\npong');
      }
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as AddressInfo).port;

  const sent: ProxyTunnelMessage[] = [];
  const mgr = new ProxyTunnelManager({
    send: (_client, msg) => sent.push(msg),
    policy: () => 'full',
    auditDir,
  });

  try {
    mgr.handle(7, { t: 'proxy_tunnel', id: 't1', kind: 'open', host: '0.0.0.0', port });
    await waitFor(() => sent.find((m) => m.kind === 'opened'));

    const req = Buffer.from('GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
    mgr.handle(7, { t: 'proxy_tunnel', id: 't1', kind: 'data', data: req.toString('base64') });

    await waitFor(() => sent.find((m) => m.kind === 'close'));
    const payload = Buffer.concat(
      sent.filter((m) => m.kind === 'data' && m.data).map((m) => Buffer.from(m.data!, 'base64')),
    ).toString('utf8');
    assert.match(payload, /HTTP\/1\.1 200 OK/);
    assert.match(payload, /pong$/);

    const auditText = readFileSync(join(auditDir, 'audit.log'), 'utf8');
    assert.match(auditText, /"op":"proxy_tunnel"/);
    assert.match(auditText, /"host":"127\.0\.0\.1"/);
    assert.doesNotMatch(auditText, /GET \/ping/);
    assert.doesNotMatch(auditText, /pong/);
  } finally {
    mgr.dispose();
    server.close();
    rmSync(auditDir, { recursive: true, force: true });
  }
});

test('ProxyTunnelManager enforces policy off/loopback and flow-control window', async () => {
  const auditDir = mkdtempSync(join(tmpdir(), 'tb-tunnel-policy-'));
  let policy: ProxyTunnelPolicy = 'off';
  const sent: ProxyTunnelMessage[] = [];
  const mgr = new ProxyTunnelManager({
    send: (_client, msg) => sent.push(msg),
    policy: () => policy,
    auditDir,
  });

  const big = Buffer.alloc(700 * 1024, 0x41);
  const server = createServer((socket) => {
    socket.end(big);
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as AddressInfo).port;

  try {
    mgr.handle(1, { t: 'proxy_tunnel', id: 'off1', kind: 'open', host: '127.0.0.1', port });
    assert.equal(sent.at(-1)?.kind, 'close');
    assert.match(sent.at(-1)?.reason ?? '', /disabled/i);

    policy = 'loopback';
    mgr.handle(1, { t: 'proxy_tunnel', id: 'lan1', kind: 'open', host: '192.168.0.177', port: 80 });
    assert.equal(sent.at(-1)?.kind, 'close');
    assert.match(sent.at(-1)?.reason ?? '', /loopback/i);

    sent.length = 0;
    mgr.handle(2, { t: 'proxy_tunnel', id: 'stream1', kind: 'open', host: '127.0.0.1', port });
    await waitFor(() => sent.find((m) => m.kind === 'opened'));

    // Wait until initial window pauses upstream reads before sending all 700 KiB.
    await waitFor(() => {
      const received = sent
        .filter((m) => m.kind === 'data' && m.data)
        .reduce((sum, m) => sum + Buffer.from(m.data!, 'base64').length, 0);
      return received >= 512 * 1024 ? received : undefined;
    });
    // Send ack credits so the remaining bytes finish streaming.
    mgr.handle(2, { t: 'proxy_tunnel', id: 'stream1', kind: 'ack', bytes: 512 * 1024 });
    await waitFor(() => sent.find((m) => m.kind === 'close'));
    const total = sent
      .filter((m) => m.kind === 'data' && m.data)
      .reduce((sum, m) => sum + Buffer.from(m.data!, 'base64').length, 0);
    assert.equal(total, big.length);
  } finally {
    mgr.dispose();
    server.close();
    rmSync(auditDir, { recursive: true, force: true });
  }
});

test('proxyTunnelFramePriority prevents close from overtaking queued data under backpressure', () => {
  const sent: string[] = [];
  const sink: PrioritySink = {
    readyState: 1,
    bufferedAmount: 512 * 1024, // Simulate congested WAN relay socket
    send(data) {
      sent.push(data.toString('utf8'));
    },
  };
  const sender = new PriorityRelaySender(() => sink);

  const opened: ProxyTunnelMessage = { t: 'proxy_tunnel', id: 's1', kind: 'opened' };
  const chunk1: ProxyTunnelMessage = { t: 'proxy_tunnel', id: 's1', kind: 'data', data: 'YQ==' };
  const chunk2: ProxyTunnelMessage = { t: 'proxy_tunnel', id: 's1', kind: 'data', data: 'Yg==' };
  const closed: ProxyTunnelMessage = { t: 'proxy_tunnel', id: 's1', kind: 'close' };

  sender.enqueue(Buffer.from('opened'), proxyTunnelFramePriority(opened));
  sender.enqueue(Buffer.from('data-1'), proxyTunnelFramePriority(chunk1));
  sender.enqueue(Buffer.from('data-2'), proxyTunnelFramePriority(chunk2));
  sender.enqueue(Buffer.from('close'), proxyTunnelFramePriority(closed));
  sender.flush();

  // Only `opened` (high) jumps ahead; `close` stays strictly behind `data-1` and `data-2` in bulk.
  assert.deepEqual(sent, ['opened']);
  assert.equal(sender.pendingBulk, 3);

  (sink as { bufferedAmount: number }).bufferedAmount = 0;
  sender.flush();
  assert.deepEqual(sent, ['opened', 'data-1', 'data-2', 'close']);
  sender.clear();
});

test('ProxyTunnelManager delivers complete bytes across 20 concurrent HTTP/1.0 immediate-close streams', async () => {
  const auditDir = mkdtempSync(join(tmpdir(), 'tb-tunnel-http10-'));
  const server = createServer((socket) => {
    socket.once('data', (req) => {
      const m = /GET \/asset-(\d+)\.js/.exec(req.toString('utf8'));
      const idx = m ? Number(m[1]) : 0;
      const body = `/* asset-${idx} */` + 'x'.repeat(24 * 1024 + idx * 137) + `/* end-${idx} */`;
      const resp =
        `HTTP/1.0 200 OK\r\nConnection: close\r\nContent-Type: application/javascript\r\nContent-Length: ${Buffer.byteLength(body)}\r\n\r\n` +
        body;
      socket.end(resp);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as AddressInfo).port;

  const framesById = new Map<string, ProxyTunnelMessage[]>();
  const mgr = new ProxyTunnelManager({
    send: (_client, msg) => {
      const arr = framesById.get(msg.id) ?? [];
      arr.push(msg);
      framesById.set(msg.id, arr);
    },
    policy: () => 'full',
    auditDir,
  });

  try {
    const count = 20;
    for (let i = 0; i < count; i++) {
      const id = `a${i}`;
      mgr.handle(9, { t: 'proxy_tunnel', id, kind: 'open', host: '127.0.0.1', port });
      const req = Buffer.from(`GET /asset-${i}.js HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n`);
      mgr.handle(9, { t: 'proxy_tunnel', id, kind: 'data', data: req.toString('base64') });
    }

    await waitFor(() => {
      for (let i = 0; i < count; i++) {
        const frames = framesById.get(`a${i}`);
        if (!frames || !frames.some((m) => m.kind === 'close')) return undefined;
      }
      return true;
    }, 5000);

    for (let i = 0; i < count; i++) {
      const frames = framesById.get(`a${i}`) ?? [];
      assert.equal(frames.at(-1)?.kind, 'close');
      const payload = Buffer.concat(
        frames.filter((m) => m.kind === 'data' && m.data).map((m) => Buffer.from(m.data!, 'base64')),
      ).toString('utf8');
      assert.ok(payload.includes(`/* asset-${i} */`), `missing header for asset-${i}`);
      assert.ok(payload.endsWith(`/* end-${i} */`), `truncated body for asset-${i}`);
    }
  } finally {
    mgr.dispose();
    server.close();
    rmSync(auditDir, { recursive: true, force: true });
  }
});
