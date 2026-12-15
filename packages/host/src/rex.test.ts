import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { WebSocketServer, type WebSocket } from 'ws';
import {
  RexBridge,
  defaultRexSocketPath,
  detectRexAgent,
  effectiveRexStatus,
  extractRexResumeIdentity,
  normalizeRexProgramStatus,
  rexSessionId,
  type RexSession,
} from './rex.js';

interface MockRexBlock {
  block_id: string;
  label?: string;
  creator_name: string;
  cwd?: string;
  title?: string;
  columns?: number;
  rows?: number;
  process?: Record<string, unknown>;
  programStatus?: Array<Record<string, unknown>>;
  programResume?: Array<Record<string, unknown>>;
  vtScreen?: string;
  textScreen?: string;
  writes: string[];
  resizes: Array<{ columns: number; rows: number }>;
}

interface MockRexSession {
  session_id: string;
  label: string;
  revision: number;
  blocks: MockRexBlock[];
}

async function startMockRexServer(initialSessions: MockRexSession[]): Promise<{
  socketPath: string;
  sessions: MockRexSession[];
  pushEvent: (payload: Record<string, unknown>) => void;
  close: () => Promise<void>;
}> {
  const dir = mkdtempSync(join(tmpdir(), 'tb-rex-test-'));
  const socketPath = join(dir, 'server.sock');
  const sessions = initialSessions;
  const sockets = new Set<WebSocket>();
  let seq = 1;

  const server = http.createServer();
  const wss = new WebSocketServer({
    server,
    path: '/api/control',
    handleProtocols: (protocols) => (protocols.has('rex.control.v1') ? 'rex.control.v1' : false),
  });

  wss.on('connection', (ws) => {
    sockets.add(ws);
    ws.on('close', () => sockets.delete(ws));
    ws.on('message', (raw) => {
      const msg = JSON.parse(raw.toString('utf8')) as {
        type: string;
        id?: string;
        method?: string;
        payload?: Record<string, unknown>;
      };
      if (msg.type === 'hello') {
        ws.send(JSON.stringify({
          type: 'welcome',
          protocol: 'rex.control.v1',
          api_revision: 31,
          min_api_revision: 0,
          max_api_revision: 31,
          server_instance_id: 'mock-rex',
        }));
        return;
      }
      if (msg.type !== 'request') return;
      const reply = (payload: Record<string, unknown>) => {
        ws.send(JSON.stringify({ type: 'response', id: msg.id, seq: ++seq, payload }));
      };
      const fail = (code: string, message: string) => {
        ws.send(JSON.stringify({ type: 'error', id: msg.id, payload: { code, message } }));
      };
      const p = msg.payload || {};
      const method = msg.method || '';

      if (method === 'server.version') {
        reply({ rex_version: '1.0.1-mock', api_revision: 31 });
        return;
      }
      if (method === 'session.attach_all') {
        reply({ attached: true });
        return;
      }
      if (method === 'session.list') {
        reply({
          sessions: sessions.map((s) => ({ session_id: s.session_id, label: s.label })),
        });
        return;
      }
      if (method === 'session.view') {
        const found = sessions.find((s) => s.session_id === p.session_id);
        if (!found) { fail('session_not_found', 'session not found'); return; }
        reply({
          revision: found.revision,
          session_id: found.session_id,
          label: found.label,
          active_window_id: 'window:w1',
          windows: [{
            window_id: 'window:w1',
            label: 'Main',
            layers: [{
              layer_id: 'layer:l1',
              blocks: found.blocks.map((b) => ({
                block_id: b.block_id,
                label: b.label,
                creator_name: b.creator_name,
              })),
            }],
          }],
        });
        return;
      }
      if (method === 'session.set_block_label') {
        const s = sessions.find((item) => item.session_id === p.session_id);
        const b = s?.blocks.find((item) => item.block_id === p.block_id);
        if (!b) { fail('not_found', 'block not found'); return; }
        b.label = String(p.label ?? '');
        s!.revision += 1;
        reply({});
        return;
      }
      if (method === 'block.close') {
        const s = sessions.find((item) => item.session_id === p.session_id);
        if (!s) { fail('session_not_found', 'session not found'); return; }
        const before = s.blocks.length;
        s.blocks = s.blocks.filter((item) => item.block_id !== p.block_id);
        if (s.blocks.length === before) { fail('not_found', 'block not found'); return; }
        s.revision += 1;
        reply({});
        return;
      }

      const s = sessions.find((item) => item.session_id === p.session_id);
      const b = s?.blocks.find((item) => item.block_id === p.block_id);
      if (!s || !b) { fail('not_found', 'block not found'); return; }
      const args = (p.args as Record<string, unknown> | undefined) || {};

      if (method === 'com.superlogical.terminal.process') {
        reply(b.process ?? { foreground: { pid: 999999, name: 'zsh', cwd: b.cwd } });
        return;
      }
      if (method === 'com.superlogical.terminal.pwd') {
        reply({ path: b.cwd ?? '/tmp' });
        return;
      }
      if (method === 'com.superlogical.terminal.title') {
        reply({ title: b.title ?? '' });
        return;
      }
      if (method === 'com.superlogical.terminal.program_status') {
        reply({ records: b.programStatus ?? [] });
        return;
      }
      if (method === 'com.superlogical.terminal.program_resume_records') {
        if (b.programResume === undefined) {
          fail('method_not_found', 'program_resume_records unsupported on older Rex server');
          return;
        }
        reply({ records: b.programResume });
        return;
      }
      if (method === 'com.superlogical.terminal.size') {
        reply({ columns: b.columns ?? 100, rows: b.rows ?? 30 });
        return;
      }
      if (method === 'com.superlogical.terminal.format') {
        const content = args.format === 'text'
          ? (b.textScreen ?? b.vtScreen ?? '')
          : (b.vtScreen ?? b.textScreen ?? '');
        reply({ content, eof: true, total: content.length });
        return;
      }
      if (method === 'com.superlogical.terminal.write') {
        const text = String(args.data ?? '');
        b.writes.push(text);
        reply({});
        return;
      }
      if (method === 'com.superlogical.terminal.resize') {
        b.resizes.push({ columns: Number(args.columns), rows: Number(args.rows) });
        b.columns = Number(args.columns);
        b.rows = Number(args.rows);
        reply({});
        return;
      }
      fail('unknown_method', `unknown method ${method}`);
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(socketPath, () => resolve());
  });

  return {
    socketPath,
    sessions,
    pushEvent: (payload) => {
      const frame = JSON.stringify({ type: 'event', payload });
      for (const ws of sockets) {
        if (ws.readyState === ws.OPEN) ws.send(frame);
      }
    },
    close: async () => {
      for (const ws of sockets) ws.terminate();
      await new Promise<void>((resolve) => wss.close(() => resolve()));
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

describe('Rex helpers', () => {
  it('resolves default socket path per platform and env override', () => {
    assert.equal(
      defaultRexSocketPath('darwin', '/Users/test', {}),
      '/Users/test/Library/Application Support/rex/server.sock',
    );
    assert.equal(
      defaultRexSocketPath('darwin', '/Users/test', { TB_REX_SOCKET: '/custom/rex.sock' }),
      '/custom/rex.sock',
    );
    assert.equal(rexSessionId('block:01abc'), 'rex:block:01abc');
  });

  it('normalizes OSC 7501 program_status records with priority and blocked kind', () => {
    const blocked = normalizeRexProgramStatus([
      { state: 'working', app: 'codex', progress: 42, title: 'Running tests', updated_at: '2026-12-14T00:00:01Z' },
      { state: 'blocked', kind: 'permission', app: 'codex', title: 'Approve write', msg: 'Allow editing foo.ts?', updated_at: '2026-12-14T00:00:02Z' },
    ]);
    assert.equal(blocked.status, 'waiting_approval');
    assert.equal(blocked.statusKind, 'permission');
    assert.equal(blocked.statusApp, 'codex');
    assert.equal(blocked.preview, 'Allow editing foo.ts?');

    const done = normalizeRexProgramStatus([
      { state: 'done', effective_app: 'claude', title: 'All tests passed', updated_at: '2026-12-14T00:01:00Z' },
    ]);
    assert.equal(done.status, 'done');
    assert.equal(done.statusApp, 'claude');
    assert.ok(typeof done.completedAt === 'number' && done.completedAt > 0);
    assert.equal(effectiveRexStatus({ status: 'done', liveWorking: true }), 'working');
    assert.equal(effectiveRexStatus({ status: 'waiting_approval', liveWorking: true }), 'waiting_approval');
  });

  it('detects agents from status app, resume program, foreground process, ancestors, and title', () => {
    assert.equal(detectRexAgent({ statusApp: 'claude-code' }), 'claude');
    assert.equal(detectRexAgent({ resumeProgram: 'claude' }), 'claude');
    assert.equal(detectRexAgent({ process: { foreground: { name: 'codex' } } }), 'codex');
    assert.equal(detectRexAgent({ process: { foreground: { name: 'node' }, ancestors: [{ name: 'agy' }] } }), 'agy');
    assert.equal(detectRexAgent({ terminalTitle: 'Fix tests · Claude Code' }), 'claude');
    assert.equal(detectRexAgent({ blockLabel: 'shell', terminalTitle: '~/code' }), undefined);
  });

  it('extracts authoritative Agent identity and session ID from Rex OSC 7577 program_resume_records', () => {
    const resolved = extractRexResumeIdentity([
      {
        owner: { pid: 1001, name: 'nvim' },
        program: 'nvim',
        cwd: '/Users/demo/other',
        command: ['nvim', '-S', '/tmp/session.vim'],
      },
      {
        owner: { pid: 74877, name: 'claude' },
        program: 'claude',
        cwd: '/Users/demo/termbridge',
        chosen: true,
        trusted: true,
        rule: 'claude',
        command: ['claude', '--resume', '015d3962-6f9e-45c3-92bc-c7cef5068215', '--model', 'opus'],
      },
    ]);
    assert.equal(resolved?.program, 'claude');
    assert.equal(resolved?.agent, 'claude');
    assert.equal(resolved?.cwd, '/Users/demo/termbridge');
    assert.deepEqual(resolved?.sessionRef, {
      agent: 'claude',
      kind: 'id',
      source: 'rex:osc7577',
      value: '015d3962-6f9e-45c3-92bc-c7cef5068215',
    });
  });
});

describe('RexBridge over Unix socket', () => {
  it('returns empty list cleanly when Rex socket does not exist', async () => {
    const bridge = new RexBridge({
      socketPath: join(tmpdir(), `missing-rex-${Date.now()}.sock`),
      onOutput: () => {},
      onExit: () => {},
    });
    assert.equal(bridge.available, false);
    assert.deepEqual(await bridge.refresh(), []);
    bridge.closeConnection();
  });

  it('discovers only terminal blocks, streams updates, writes/resizes/scrolls/renames/closes cleanly', async (t) => {
    const block: MockRexBlock = {
      block_id: 'block:01testterm',
      label: 'codex-main',
      creator_name: 'com.superlogical.terminal',
      cwd: '/Users/yunfeng/code/termbridge-oss',
      title: 'TermBridge Rex Integration',
      columns: 120,
      rows: 36,
      process: {
        foreground: { pid: 999991, name: 'codex', cwd: '/Users/yunfeng/code/termbridge-oss' },
      },
      programStatus: [{
        state: 'working',
        progress: 65,
        effective_app: 'codex',
        title: 'Building RexBridge',
        msg: 'Running typecheck',
        updated_at: '2026-12-14T01:00:00Z',
      }],
      vtScreen: '\x1b[32mREADY\x1b[0m\r\nhello rex',
      textScreen: 'line1\nline2\nREADY\nhello rex',
      writes: [],
      resizes: [],
    };

    const mock = await startMockRexServer([
      {
        session_id: 'session:01onboard',
        label: 'Onboarding',
        revision: 1,
        blocks: [{
          block_id: 'block:01onboard',
          label: 'Welcome',
          creator_name: 'com.superlogical.onboarding',
          writes: [],
          resizes: [],
        }],
      },
      {
        session_id: 'session:01work',
        label: 'termbridge-oss',
        revision: 3,
        blocks: [block],
      },
    ]);
    t.after(() => mock.close());

    const outputs: Array<{ id: string; terminal: string; mobileLines?: number }> = [];
    const terminalOutputs: string[] = [];
    const exited: RexSession[] = [];
    let activityCount = 0;

    const fakeHome = mkdtempSync(join(tmpdir(), 'tb-rex-home-'));
    t.after(() => rmSync(fakeHome, { recursive: true, force: true }));

    const bridge = new RexBridge({
      socketPath: mock.socketPath,
      home: fakeHome,
      watchPollIntervalMs: 80,
      onOutput: (session, screens) => {
        outputs.push({
          id: session.id,
          terminal: screens.terminal.toString('utf8'),
          mobileLines: screens.mobileTranscript?.lines.length,
        });
      },
      onTerminalOutput: (_session, _viewer, data) => {
        terminalOutputs.push(data.toString('utf8'));
      },
      onExit: (session) => exited.push(session),
      onActivity: () => { activityCount += 1; },
      resolveTranscriptLinks: async () => [],
    });
    t.after(() => bridge.closeConnection());

    const discovered = await bridge.refresh();
    assert.equal(discovered.length, 1, 'onboarding block must be ignored');
    const session = discovered[0]!;
    assert.equal(session.id, 'rex:block:01testterm');
    assert.equal(session.workspace, 'termbridge-oss');
    assert.equal(session.name, 'codex-main');
    assert.equal(session.agent, 'codex');
    assert.equal(session.cwd, '/Users/yunfeng/code/termbridge-oss');
    assert.equal(session.status, 'working');
    assert.equal(session.progress, 65);
    assert.equal(session.statusTitle, 'Building RexBridge');
    assert.equal(session.statusApp, 'codex');
    assert.equal(session.cols, 120);
    assert.equal(session.rows, 36);
    assert.equal(await bridge.getPreview(session), 'Running typecheck');

    // Attach terminal viewer + mobile viewer (rows=2 so 4-line textScreen has scrollback)
    const termInitial = await bridge.addViewer(session, 1, 10, 'terminal', false, 2);
    assert.ok(termInitial.screen.toString('utf8').includes('hello rex'));
    const mobileInitial = await bridge.addViewer(session, 2, 20, 'mobile', true, 36);
    assert.ok(mobileInitial.mobileTranscript);
    assert.ok(mobileInitial.mobileTranscript!.lines.length >= 2);

    // Write & resize
    await bridge.writeViewer(session, 1, 10, Buffer.from('echo ok\r'));
    assert.deepEqual(block.writes, ['echo ok\r']);
    bridge.resizeViewer(session, 1, 10, 140, 2);
    await new Promise((r) => setTimeout(r, 50));
    assert.deepEqual(block.resizes, [{ columns: 140, rows: 2 }]);

    // Update screen and nudge via push event
    block.vtScreen = '\x1b[32mUPDATED\x1b[0m\r\nok';
    mock.pushEvent({
      type: 'session_event',
      payload: {
        session_id: 'session:01work',
        event: {
          type: 'block_event',
          payload: { block_id: 'block:01testterm', name: 'title_changed' },
        },
      },
    });
    await new Promise((r) => setTimeout(r, 320));
    assert.ok(outputs.some((o) => o.terminal.includes('UPDATED') && (o.mobileLines ?? 0) >= 2));
    assert.ok(activityCount >= 1);

    // Scroll history on terminal viewer
    assert.equal(bridge.scrollViewer(session, 1, 10, 'up', 2), true);
    await new Promise((r) => setTimeout(r, 60));
    assert.ok(terminalOutputs.some((chunk) => chunk.includes('line1')));

    // Rename block
    const renamed = await bridge.rename(session, 'Rex Worker');
    assert.equal(renamed, 'Rex Worker');
    assert.equal(block.label, 'Rex Worker');
    assert.equal(session.name, 'Rex Worker');

    // Close block emits onExit and removes from registry
    await bridge.close(session);
    assert.equal(bridge.sessions.size, 0);
    assert.equal(exited.length, 1);
    assert.equal(exited[0]!.id, 'rex:block:01testterm');
  });

  it('prefers Rex OSC 7577 program_resume_records for session binding and reacts to program_resume_changed', async (t) => {
    const block: MockRexBlock = {
      block_id: 'block:01resume',
      label: 'claude-work',
      creator_name: 'com.superlogical.terminal',
      cwd: '/Users/yunfeng/code/termbridge-oss',
      title: 'shell',
      columns: 100,
      rows: 30,
      process: { foreground: { pid: 88881, name: 'node' } },
      programStatus: [],
      programResume: [{
        owner: { pid: 88881, name: 'claude' },
        program: 'claude',
        cwd: '/Users/yunfeng/code/termbridge-oss',
        chosen: true,
        trusted: true,
        rule: 'claude',
        command: ['claude', '--resume', '0195aaaa-bbbb-cccc-dddd-eeeeeeeeeeee'],
      }],
      vtScreen: 'ready',
      textScreen: 'ready',
      writes: [],
      resizes: [],
    };
    const mock = await startMockRexServer([
      { session_id: 'session:01resume', label: 'termbridge', revision: 1, blocks: [block] },
    ]);
    t.after(() => mock.close());

    let activityCount = 0;
    const bridge = new RexBridge({
      socketPath: mock.socketPath,
      home: join(mock.socketPath, '..'),
      watchPollIntervalMs: 40,
      onOutput: () => {},
      onExit: () => {},
      onActivity: () => { activityCount += 1; },
    });
    t.after(() => bridge.closeConnection());

    const sessions = await bridge.refresh();
    assert.equal(sessions.length, 1);
    const session = sessions[0]!;
    assert.equal(session.agent, 'claude');
    assert.equal(session.resumeProgram, 'claude');
    assert.equal(session.agentSessionId, '0195aaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
    assert.equal(session.agentSessionRef?.source, 'rex:osc7577');

    mock.pushEvent({
      type: 'session_event',
      payload: {
        session_id: 'session:01resume',
        event: {
          type: 'block_event',
          payload: { block_id: 'block:01resume', name: 'program_resume_changed' },
        },
      },
    });
    await new Promise((r) => setTimeout(r, 320));
    assert.ok(activityCount >= 1);
  });
});
