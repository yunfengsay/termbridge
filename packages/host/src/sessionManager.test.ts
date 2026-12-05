import assert from 'node:assert/strict';
import test from 'node:test';
import type { SessionBackend } from './backend.js';
import { BrainCoordinator, MemoryBrainStore } from '@termbridge/brain';
import { SessionManager, TerminalSpawnError } from './sessionManager.js';
import { execFileSync } from 'node:child_process';
import { fstatSync } from 'node:fs';
import { setTimeout as delay } from 'node:timers/promises';

const directBackend: SessionBackend = {
  name: 'direct',
  durable: false,
  wrap: (_key, spec) => spec,
};

test('an immediately exiting direct session reports its exit and is removed', async () => {
  const brain = new BrainCoordinator(new MemoryBrainStore());
  const task = brain.submit({
    requestId: 'fast-exit',
    text: '快速退出',
    requestedAgent: 'codex',
    availableAgents: ['codex'],
  });
  let resolveExit: ((code: number) => void) | undefined;
  const exited = new Promise<number>((resolve) => {
    resolveExit = resolve;
  });
  const manager = new SessionManager(
    () => {},
    (session, exitCode) => {
      brain.finishSession(session.id, exitCode);
      resolveExit?.(exitCode);
    },
    directBackend,
  );

  const session = manager.create({
    command: '/bin/sh',
    args: ['-c', 'exit 7'],
    cols: 80,
    rows: 24,
    durable: false,
    onCreated: (createdSession) => {
      brain.bindSession(task.taskId, createdSession.id);
    },
  });

  const exitCode = await Promise.race([
    exited,
    new Promise<number>((_, reject) => setTimeout(() => reject(new Error('exit event timed out')), 5_000)),
  ]);
  assert.equal(exitCode, 7);
  assert.equal(manager.sessions.has(session.id), false);
  assert.equal(brain.getSnapshot().tasks[0]?.status, 'failed');
});

test('PTY masters close on exit, kill, failed setup and shutdown; detach and restart retain live sessions',
  { skip: process.platform === 'win32', timeout: 15000 }, async () => {
    assert.match(new TerminalSpawnError(new Error('forkpty(3) failed.')).message, /终端句柄耗尽/);
    assert.match(new TerminalSpawnError(new Error('openpty: Device not configured')).message, /PTY handles exhausted/);
    assert.doesNotMatch(new TerminalSpawnError(new Error('private command detail')).message, /private command detail/);
    const ptmxCount = () => process.platform === 'darwin'
      ? execFileSync('lsof', ['-nP', '-p', String(process.pid)], { encoding: 'utf8' })
          .split('\n').filter(line => /\/dev\/(ptmx|ttys)/.test(line)).length
      : 0;
    const baseline = ptmxCount();
    let exits = 0;
    const manager = new SessionManager(() => {}, () => { exits++; }, {
      ...directBackend, restart: () => true,
    });
    const closed = async (fd: number) => {
      for (let i = 0; i < 100; i++) {
        try { fstatSync(fd); } catch { return; }
        await delay(10);
      }
      assert.fail(`PTY master ${fd} is still open`);
    };
    try {
      for (let i = 0; i < 5; i++) {
        const s = manager.create({ command: '/bin/sh', args: ['-c', 'exit 0'], cols: 80, rows: 24 });
        const fd = (s.pty as typeof s.pty & { fd: number }).fd;
        await closed(fd);
        for (let n = 0; manager.sessions.size && n < 500; n++) await delay(10);
        assert.equal(manager.sessions.size, 0);
      }
      const s = manager.create({ command: '/bin/sh', args: ['-c', 'sleep 30'], cols: 80, rows: 24 });
      const fd = (s.pty as typeof s.pty & { fd: number }).fd;
      manager.addViewer(s, 42, 1);
      manager.removeViewersForClient(42);
      assert.equal(s.viewers.length, 0);
      assert.equal(manager.sessions.get(s.id), s, 'disconnect retains the owned live session');
      assert.equal(manager.restart(s), true);
      fstatSync(fd);
      manager.kill(s);
      manager.kill(s);
      await closed(fd);
      assert.equal(manager.sessions.size, 0);
      assert.equal(exits, 6, 'kill and a late exit must notify exactly once');
      let failedFd = -1;
      assert.throws(() => manager.create({ command: '/bin/sh', args: ['-c', 'sleep 30'], cols: 80, rows: 24,
        onCreated: s => { failedFd = (s.pty as typeof s.pty & { fd: number }).fd; throw new Error('setup failed'); },
      }), /setup failed/);
      await closed(failedFd);
      const live = manager.create({ command: '/bin/sh', args: ['-c', 'sleep 30'], cols: 80, rows: 24 });
      const liveFd = (live.pty as typeof live.pty & { fd: number }).fd;
      // Force posix_spawn(E2BIG), including native allocation failure cleanup.
      assert.throws(() => manager.create({ command: '/bin/echo', args: ['x'.repeat(1024 * 1024)], cols: 80, rows: 24 }),
        /Cannot start terminal/);
      manager.dispose();
      manager.dispose();
      await closed(liveFd);
      assert.equal(manager.sessions.size, 0);
      assert.throws(() => manager.create({ cols: 80, rows: 24 }), /closed/);
      await delay(100);
      assert.equal(ptmxCount(), baseline, 'native spare master/slave FDs must also return to baseline');
    } finally { manager.dispose(); }
  });

test('PTY sessions answer OSC 7501 probe, strip 7501 from viewer bytes, and track OSC 7 / 133 live',
  { skip: process.platform === 'win32', timeout: 15000 }, async () => {
    const outputChunks: Buffer[] = [];
    const statusEvents: string[] = [];
    const manager = new SessionManager(
      (_session, data) => outputChunks.push(data),
      () => {},
      directBackend,
      (_session, snap) => statusEvents.push(`${snap.status}:${snap.statusKind ?? ''}:${snap.progress ?? ''}:${snap.statusTitle ?? ''}`),
    );
    const titleB64 = Buffer.from('Allow pnpm db:migrate?', 'utf8').toString('base64');
    const msgB64 = Buffer.from('Apply pending migration', 'utf8').toString('base64');
    const script = [
      'stty -echo raw 2>/dev/null || true',
      'printf "\\033]7501;?\\033\\\\"',
      'reply=$(dd bs=1 count=10 2>/dev/null)',
      'printf "PROBE=%s\\n" "$reply"',
      `printf "\\033]7501;state=working:app=codex:progress=42\\033\\\\"`,
      `printf "\\033]7501;state=blocked:kind=permission:app=codex:title=${titleB64}:msg=${msgB64}\\007"`,
      'printf "\\033]7;file://localhost/tmp/osc7-demo\\007"',
      'printf "VISIBLE_OK\\n"',
      'sleep 0.4',
    ].join('; ');
    try {
      const session = manager.create({
        command: '/bin/sh',
        args: ['-c', script],
        cols: 80,
        rows: 24,
        durable: false,
      });
      for (let i = 0; i < 150; i++) {
        if (session.tracker.getSnapshot().status === 'waiting_approval' && session.cwd === '/tmp/osc7-demo') break;
        await delay(20);
      }
      const snap = session.tracker.getSnapshot();
      assert.equal(snap.status, 'waiting_approval');
      assert.equal(snap.statusKind, 'permission');
      assert.equal(snap.statusApp, 'codex');
      assert.equal(snap.statusTitle, 'Allow pnpm db:migrate?');
      assert.equal(snap.preview, 'Apply pending migration');
      assert.equal(session.cwd, '/tmp/osc7-demo');
      assert.equal(snap.workspace, 'osc7-demo');
      assert.ok(statusEvents.some((e) => e.includes('waiting_approval:permission::Allow pnpm db:migrate?')));

      // Wait briefly for visible markers to flush
      for (let i = 0; i < 100; i++) {
        if (Buffer.concat(outputChunks).toString('utf8').includes('VISIBLE_OK')) break;
        await delay(20);
      }
      const viewerText = Buffer.concat(outputChunks).toString('utf8');
      assert.match(viewerText, /VISIBLE_OK/);
      assert.match(viewerText, /PROBE=/);
      assert.equal(viewerText.includes('7501;state='), false, 'OSC 7501 status sequences must be stripped from viewer output');
    } finally {
      manager.dispose();
    }
  });
