import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';
import net from 'node:net';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { HerdrScrollback } from './herdrScrollback.js';

describe('compatible terminal scroll lifecycle', () => {
  const tick = () => new Promise<void>(resolve => setImmediate(resolve));
  function deferred<T>() {
    let resolve!: (value: T) => void;
    const promise = new Promise<T>(done => { resolve = done; });
    return { promise, resolve };
  }
  const history = Array.from({ length: 100 }, (_, n) => `ROW_${n + 1}`).join('\n');

  it('coalesces a pending gesture, caches history, clamps boundaries and resumes live output', async () => {
    const pending = deferred<string>(), frames: string[] = [];
    let reads = 0;
    const viewer = new HerdrScrollback({ rows: () => 5,
      readHistory: async limit => { reads++; assert.equal(limit, 2000); return pending.promise; },
      readLive: async () => Buffer.from('LIVE'), output: data => frames.push(data.toString()), error: () => assert.fail('read error'),
    });
    viewer.scroll('up', 3); viewer.scroll('up', 4); viewer.scroll('down', 2);
    pending.resolve(history); await tick();
    assert.equal(reads, 1); assert.equal(frames.length, 1);
    assert.match(frames[0]!, /ROW_91\r\n/); assert.match(frames[0]!, /ROW_95$/);
    viewer.scroll('up', 100); await tick();
    assert.match(frames.at(-1)!, /ROW_1\r\n/); assert.match(frames.at(-1)!, /ROW_5$/);
    assert.equal(reads, 1, 'a frozen reading position must not trigger more API reads');
    viewer.scroll('down', 100); await tick();
    assert.equal(viewer.active, false); assert.equal(frames.at(-1), 'LIVE');
    viewer.close();
  });

  for (const action of ['close', 'resume'] as const) {
    it(`discards a history reply after ${action}`, async () => {
      const pending = deferred<string>(), frames: string[] = [];
      const viewer = new HerdrScrollback({ rows: () => 5, readHistory: () => pending.promise,
        readLive: async () => Buffer.from('LIVE'), output: data => frames.push(data.toString()), error: () => assert.fail('stale error'),
      });
      viewer.scroll('up', 3); viewer[action](); pending.resolve(history); await tick();
      assert.deepEqual(frames, action === 'close' ? [] : ['LIVE']);
      viewer.close();
    });
  }

  it('does not deliver an older live read over a newer scroll gesture', async () => {
    const pending = deferred<Buffer>(), frames: string[] = [];
    const viewer = new HerdrScrollback({ rows: () => 5, readHistory: async () => history,
      readLive: () => pending.promise, output: data => frames.push(data.toString()), error: () => assert.fail('read error'),
    });
    viewer.scroll('up', 3); await tick();
    viewer.scroll('down', 3); viewer.scroll('up', 2);
    pending.resolve(Buffer.from('STALE_LIVE')); await tick();
    assert.equal(frames.some(frame => frame === 'STALE_LIVE'), false);
    assert.match(frames.at(-1)!, /ROW_98$/);
    viewer.close();
  });

  it('bounds failed reads and allows an explicit retry without closing the session', async () => {
    let reads = 0, errors = 0;
    const frames: string[] = [];
    const viewer = new HerdrScrollback({ rows: () => 5,
      readHistory: async () => ++reads === 1 ? 'x'.repeat(1024 * 1024 + 1) : history,
      readLive: async () => Buffer.from('LIVE'), output: data => frames.push(data.toString()), error: () => { errors++; },
    });
    viewer.scroll('up', 3); await tick();
    assert.equal(errors, 1); assert.equal(viewer.active, false); assert.equal(frames.length, 0);
    viewer.scroll('up', 3); await tick();
    assert.equal(reads, 2); assert.match(frames.at(-1)!, /ROW_97$/);
    viewer.close();
  });
});
import {
  applyAgyHookStates,
  decodeTerminalInput,
  detectPaneWorkingStatus,
  effectiveHerdrStatus,
  extractPanePreview,
  extractAgentSessionFromProcesses,
  HerdrBridge,
  HerdrCreateUnavailableError,
  pasteAndSubmit,
  renderMobilePaneText,
  shouldUseNativeHerdrOnCreate,
  TERMBRIDGE_HERDR_WORKSPACE,
  TerminalInputDecoder,
  type HerdrSession,
} from './herdr.js';

describe('HerdrBridge', () => {
  const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-'));
  const socketPath = join(dir, 'herdr.sock');
  const requests: Array<{ id: string; method: string; params: Record<string, unknown> }> = [];
  let agentStatus = 'idle';
  let paneText = '• 已完成。\n\n  这是最后一句回复。\n\n─ Worked for 1m ─';
  let paneRevision = 7;
  let rejectEventWait = false;
  let alternateScreenRows: number | undefined;
  let historyScrolls = 0;
  let historyText: string | undefined;
  let snapshotProtocol = 19;
  let agentSession = { agent: 'codex', kind: 'id', source: 'herdr:codex', value: 'codex-session-1234567890' };
  const server = net.createServer((connection) => {
    let input = '';
    connection.on('data', (chunk) => {
      input += chunk.toString('utf8');
      const newline = input.indexOf('\n');
      if (newline === -1) return;
      const request = JSON.parse(input.slice(0, newline)) as (typeof requests)[number];
      requests.push(request);
      // Herdr can recover missing alt-screen history by scrolling the running
      // application and restoring its position. This is not a passive read.
      if (request.method === 'pane.read' && alternateScreenRows !== undefined &&
          request.params.source !== 'visible' &&
          Number(request.params.lines) > alternateScreenRows) {
        historyScrolls++;
        paneRevision++;
      }
      if (request.method === 'events.wait' && rejectEventWait) {
        connection.end(JSON.stringify({
          id: request.id,
          error: { code: 'unsupported_event_wait_match', message: 'unsupported_event_wait_match' },
        }) + '\n');
        return;
      }
      const result = request.method === 'session.snapshot'
        ? {
            type: 'session_snapshot',
            snapshot: {
              version: '0.8.0',
              protocol: snapshotProtocol,
              workspaces: [{ workspace_id: 'w1', label: 'project' }],
              tabs: [],
              layouts: [{ panes: [{ pane_id: 'w1:p1', rect: { width: 120, height: 40 } }] }],
              panes: [{
                pane_id: 'w1:p1', workspace_id: 'w1', tab_id: 'w1:t1', terminal_id: 'term-1',
                terminal_title_stripped: 'project shell', agent: 'codex', agent_status: agentStatus, revision: 7,
                cwd: '/code/project', foreground_cwd: '/code/project/packages/app',
              }],
              agents: [{
                pane_id: 'w1:p1', name: 'builder', agent: 'codex', agent_status: agentStatus,
                agent_session: agentSession,
              }],
            },
          }
        : request.method === 'pane.read'
          ? {
              type: 'pane_read',
              read: {
                text: request.params.source === 'recent' && historyText !== undefined
                  ? historyText.split('\n').slice(-Number(request.params.lines)).join('\n') : paneText,
                revision: paneRevision,
              },
            }
          : { type: 'ok' };
      connection.end(JSON.stringify({ id: request.id, result }) + '\n');
    });
  });

  before(async () => {
    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });
  });

  after(async () => {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(dir, { recursive: true, force: true });
  });

  it('discovers and maps every pane from the Herdr snapshot', async () => {
    agentStatus = 'idle';
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    const sessions = await bridge.refresh();

    assert.equal(sessions.length, 1);
    assert.deepEqual(
      {
        id: sessions[0].id,
        paneId: sessions[0].paneId,
        name: sessions[0].name,
        workspace: sessions[0].workspace,
        agent: sessions[0].agent,
        agentSessionId: sessions[0].agentSessionId,
        cwd: sessions[0].cwd,
        command: sessions[0].command,
        status: sessions[0].status,
        cols: sessions[0].cols,
        rows: sessions[0].rows,
      },
      {
        id: 'herdr:w1:p1',
        paneId: 'w1:p1',
        name: 'builder',
        workspace: 'project',
        agent: 'codex',
        agentSessionId: 'codex-session-1234567890',
        cwd: '/code/project/packages/app',
        command: 'project · builder',
        status: 'idle',
        cols: 120,
        rows: 40,
      },
    );
  });

  it('lists panes for every checked Herdr protocol and rejects a newer one', async () => {
    try {
      for (const protocol of [19, 22]) {
        snapshotProtocol = protocol;
        const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
        assert.deepEqual((await bridge.refresh()).map(session => session.id), ['herdr:w1:p1']);
      }
      snapshotProtocol = 23;
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      await assert.rejects(bridge.refresh(), /Herdr protocol 23 is not supported \(supported 19-22\)/);
    } finally {
      snapshotProtocol = 19;
    }
  });

  it('keeps the live session object when refreshing an attached pane', async () => {
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    const attached = (await bridge.refresh())[0];
    attached.viewers.push({ clientId: 9, sid: 4, presentation: 'mobile' });
    attached.watching = true;

    const refreshed = (await bridge.refresh())[0];

    assert.equal(refreshed, attached);
    assert.deepEqual(refreshed.viewers, [{ clientId: 9, sid: 4, presentation: 'mobile' }]);
    assert.equal(refreshed.watching, true);
  });

  it('keeps polling an attached pane after a session-list refresh', async () => {
    rejectEventWait = true;
    paneText = 'first screen';
    paneRevision = 7;
    let resolveUpdate: (() => void) | undefined;
    const update = new Promise<void>((resolve) => { resolveUpdate = resolve; });
    const bridge = new HerdrBridge({
      socketPath,
      onOutput(_session, screens) {
        if (screens.mobile?.includes('second screen')) resolveUpdate?.();
      },
      onExit() {},
    });

    try {
      const attached = (await bridge.refresh())[0];
      await bridge.addViewer(attached, 12, 6, 'mobile');
      await bridge.refresh();
      paneText = 'second screen';
      paneRevision = 8;

      let deadline: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([
        update,
        new Promise<never>((_resolve, reject) => {
          deadline = setTimeout(() => reject(new Error('attached pane stopped refreshing')), 2_500);
        }),
      ]);
      if (deadline) clearTimeout(deadline);
    } finally {
      bridge.removeViewersForClient(12);
      rejectEventWait = false;
      paneText = '• 已完成。\n\n  这是最后一句回复。\n\n─ Worked for 1m ─';
      paneRevision = 7;
    }
  });

  it('records the observed completion time and preserves it while done', async () => {
    agentStatus = 'working';
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();

    const beforeCompletion = Date.now();
    agentStatus = 'done';
    const completed = (await bridge.refresh())[0];
    const afterCompletion = Date.now();

    assert.ok(completed.completedAt !== undefined);
    assert.ok(completed.completedAt >= beforeCompletion);
    assert.ok(completed.completedAt <= afterCompletion);
    assert.equal((await bridge.refresh())[0].completedAt, completed.completedAt);
    agentStatus = 'idle';
  });

  it('sends terminal text and logical keys through pane.send_input in order', async () => {
    requests.length = 0;
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    await bridge.write(session, Buffer.from('你好\x03\x1b[Aok\r', 'utf8'));

    assert.deepEqual(
      requests.filter((request) => request.method === 'pane.send_input').map((request) => request.params),
      [
        { pane_id: 'w1:p1', text: '你好' },
        { pane_id: 'w1:p1', keys: ['ctrl+c', 'up'] },
        { pane_id: 'w1:p1', text: 'ok' },
        { pane_id: 'w1:p1', keys: ['enter'] },
      ],
    );
  });

  it('closes a pane through Herdr and removes the bridged session', async () => {
    requests.length = 0;
    let exited: string | undefined;
    const bridge = new HerdrBridge({
      socketPath,
      onOutput() {},
      onExit(session) { exited = session.id; },
    });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    await bridge.close(session);

    assert.deepEqual(requests.find((request) => request.method === 'pane.close')?.params, { pane_id: 'w1:p1' });
    assert.equal(bridge.sessions.has(session.id), false);
    assert.equal(exited, session.id);
  });

  it('reads and caches the latest reply at the current pane revision', async () => {
    requests.length = 0;
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    assert.equal(await bridge.getPreview(session), '这是最后一句回复。');
    await bridge.refresh();
    assert.equal(await bridge.getPreview(bridge.sessions.get('herdr:w1:p1')!), '这是最后一句回复。');
    assert.equal(requests.filter((request) => request.method === 'pane.read').length, 1);
    assert.deepEqual(requests.find((request) => request.method === 'pane.read')?.params, {
      pane_id: 'w1:p1',
      source: 'visible',
      format: 'text',
      strip_ansi: true,
    });
  });

  it('captures and caches visible context for Global', async () => {
    requests.length = 0;
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    assert.match(await bridge.getContext(session) || '', /这是最后一句回复/);
    await bridge.getContext(session);
    assert.equal(requests.filter((request) => request.method === 'pane.read').length, 1);
    assert.deepEqual(requests.find((request) => request.method === 'pane.read')?.params, {
      pane_id: 'w1:p1',
      source: 'visible',
      format: 'text',
      strip_ansi: true,
    });
  });

  it('re-checks idle panes after 4s or right after input even when revision and Herdr status stay flat', async () => {
    const previousScreen = paneText;
    const previousStatus = agentStatus;
    try {
      agentStatus = 'idle';
      paneText = '● 上一轮已完成。\n────────────────────────────────────\n>\n────────────────────────────────────\nctx 27.4%\n';
      requests.length = 0;
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      await bridge.refresh();
      const session = bridge.sessions.get('herdr:w1:p1')!;
      await bridge.getPreview(session);
      assert.equal(effectiveHerdrStatus(session), 'idle');
      assert.equal(requests.filter((r) => r.method === 'pane.read').length, 1);

      // In-place spinner starts while Herdr keeps revision and status='idle'.
      paneText = '⣿  Implementing a debounce... 20s\n>\nctx 27.4% · 74 tok/s\n';
      session.lastScreenCheckAt = Date.now() - 5_000;
      await bridge.getPreview(session);
      assert.equal(session.liveWorking, true);
      assert.equal(effectiveHerdrStatus(session), 'working');
      assert.equal(requests.filter((r) => r.method === 'pane.read').length, 2);

      // Back to idle, then user sends input: cache must invalidate immediately (<4s).
      paneText = '● 这一轮完成了。\n────────────────────────────────────\n>\n────────────────────────────────────\nctx 28.0%\n';
      await bridge.getPreview(session);
      assert.equal(effectiveHerdrStatus(session), 'idle');
      paneText = '⣿  Working...\n>\nctx 28.0%\n';
      await bridge.write(session, Buffer.from('test\r'));
      await bridge.getPreview(session);
      assert.equal(session.liveWorking, true);
      assert.equal(effectiveHerdrStatus(session), 'working');
    } finally {
      paneText = previousScreen;
      agentStatus = previousStatus;
    }
  });

  for (const consumer of ['preview', 'context', 'mobile'] as const) {
    it(`observes an alternate-screen ${consumer} without scrolling the running application`, async () => {
      const previousRevision = paneRevision;
      alternateScreenRows = 12;
      historyScrolls = 0;
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      try {
        await bridge.refresh();
        const session = bridge.sessions.get('herdr:w1:p1')!;
        // The last discovery snapshot says 40 rows. The actual viewport has
        // since shrunk to 12, so clamping to cached geometry is not sufficient.
        assert.equal(session.rows, 40);
        if (consumer === 'preview') {
          assert.match(await bridge.getPreview(session) || '', /这是最后一句回复/);
        } else if (consumer === 'context') {
          assert.match(await bridge.getContext(session) || '', /这是最后一句回复/);
        } else {
          const initial = await bridge.addViewer(session, 91, 1, 'mobile', true);
          assert.ok(initial.mobileTranscript?.lines.length);
          assert.ok((await bridge.resyncMobileViewer(session, 91, 1))?.lines.length);
        }
        assert.equal(historyScrolls, 0, 'observation must not invoke Herdr app-history scrolling');
        assert.equal(paneRevision, previousRevision, 'observation must not change the pane revision');
      } finally {
        bridge.removeViewersForClient(91);
        alternateScreenRows = undefined;
        paneRevision = previousRevision;
      }
    });
  }

  it('scrolls a compatible viewer only on demand and returns to the live viewport before input', async () => {
    requests.length = 0;
    historyText = Array.from({ length: 100 }, (_, i) => `HISTORY_${i + 1}`).join('\n');
    const frames: Buffer[] = [];
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {},
      onTerminalOutput: (_session, viewer, data) => { if (viewer.clientId === 92) frames.push(data); } });
    try {
      const [session] = await bridge.refresh();
      await bridge.addViewer(session!, 92, 9);
      assert.equal(requests.some(r => r.params.source === 'recent'), false, 'attach must remain passive');
      assert.equal(bridge.scrollViewer(session!, 93, 9, 'up', 3), false, 'another client cannot scroll this viewer');
      assert.equal(bridge.scrollViewer(session!, 92, 9, 'up', 3), true);
      for (let n = 0; n < 100 && frames.length === 0; n++) await new Promise(r => setTimeout(r, 10));
      assert.match(frames.at(-1)!.toString(), /HISTORY_58\r\n/);
      assert.match(frames.at(-1)!.toString(), /HISTORY_97/);
      assert.doesNotMatch(frames.at(-1)!.toString(), /HISTORY_100/);
      assert.equal(requests.filter(r => r.params.source === 'recent').length, 1);
      await bridge.writeViewer(session!, 92, 9, Buffer.from('hello'));
      assert.match(frames.at(-1)!.toString(), /这是最后一句回复/);
      assert.equal(requests.filter(r => r.method === 'pane.send_input').length, 1, 'wheel must not send keys');
      await bridge.writeViewer(session!, 92, 9, Buffer.from('\x1bOB'));
      assert.deepEqual(requests.filter(r => r.method === 'pane.send_input').at(-1)?.params,
        { pane_id: 'w1:p1', keys: ['down'] }, 'the application receives Down, not Alt+O and B');
    } finally { bridge.removeViewersForClient(92); historyText = undefined; }
  });

  it('renders a passive viewport read for a mobile viewer', async () => {
    requests.length = 0;
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    const initial = await bridge.addViewer(session, 7, 3, 'mobile');
    bridge.removeViewersForClient(7);

    const read = requests.find((request) => request.method === 'pane.read');
    assert.deepEqual(read?.params, {
      pane_id: 'w1:p1',
      source: 'visible',
      format: 'ansi',
      strip_ansi: false,
    });
    assert.match(initial.screen.toString('utf8'), /^\x1b\[3J\x1b\[2J\x1b\[H/);
    assert.match(initial.screen.toString('utf8'), /• 已完成。\r\n\r\n  这是最后一句回复。/);
  });

  it('negotiates a structured mobile snapshot without breaking legacy viewers', async () => {
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    await bridge.refresh();
    const session = bridge.sessions.get('herdr:w1:p1')!;

    const initial = await bridge.addViewer(session, 7, 3, 'mobile', true);

    assert.equal(initial.mobileTranscript?.revision, 7);
    assert.ok(initial.mobileTranscript?.lines.length);
    assert.equal(session.viewers[0].mobilePatches, true);
    assert.equal(session.viewers[0].mobileSnapshot, initial.mobileTranscript);
    bridge.removeViewersForClient(7);
  });

  it('reads a path-valued Agent reference through the real resolver for mobile links', async () => {
    const previousText = paneText, previousSession = agentSession;
    const path = join(dir, 'link-record.jsonl');
    const href = 'https://example.com/downloads';
    writeFileSync(path, [
      JSON.stringify({ type: 'session_meta', payload: { id: '77777777-7777-4777-8777-777777777777' } }),
      JSON.stringify({ type: 'response_item', payload: { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: `[余页 Folio 官网与下载页](${href})` }] } }),
    ].join('\n') + '\n');
    agentSession = { agent: 'codex', kind: 'path', source: 'herdr:codex', value: path };
    paneText = '已发布：\x1b[34;4m余页 Folio 官网与下载页\x1b[0m';
    const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
    try {
      await bridge.refresh();
      const initial = await bridge.addViewer(bridge.sessions.get('herdr:w1:p1')!, 88, 4, 'mobile', true);
      assert.equal(initial.mobileTranscript?.lines.flatMap(line => line.spans).find(span => span.href)?.href, href);
    } finally {
      bridge.removeViewersForClient(88);
      paneText = previousText; agentSession = previousSession;
    }
  });

  it('restores an original Agent Markdown link in the structured mobile snapshot', async () => {
    const href = 'https://example.com/original';
    const bridge = new HerdrBridge({
      socketPath,
      onOutput() {},
      onExit() {},
      async resolveTranscriptLinks(session) {
        assert.equal(session.agentSessionId, 'codex-session-1234567890');
        return [{ text: '这是最后一句回复。', href }];
      },
    });
    await bridge.refresh();

    const initial = await bridge.addViewer(bridge.sessions.get('herdr:w1:p1')!, 8, 4, 'mobile', true);
    const linked = initial.mobileTranscript?.lines.flatMap((line) => line.spans).find((span) => span.href);

    assert.deepEqual(linked, { text: '这是最后一句回复。', href });
    bridge.removeViewersForClient(8);
  });
});

describe('renderMobilePaneText', () => {
  it('preserves ANSI colors while removing colored separator-only rows', () => {
    const rendered = renderMobilePaneText(
      '\x1b[0m\x1b[2m────────────\x1b[0m\n' +
      '\x1b[48;2;45;57;66m                    \x1b[0m\n' +
      '\x1b[38;5;6mcolored text ────────────\x1b[0m',
    ).toString('utf8');

    assert.match(rendered, /\x1b\[38;5;6mcolored text\x1b\[0m/);
    assert.doesNotMatch(rendered, /────────────/);
    assert.doesNotMatch(rendered, /48;2;45;57;66/);
  });
});

describe('decodeTerminalInput', () => {
  it('forwards the mobile Codex question shortcut as Shift+Left, never as text', () => {
    assert.deepEqual(decodeTerminalInput(Buffer.from('\x1b[1;2D')), [{ keys: ['shift+left'] }]);
  });

  it('composes Shift, Alt and Ctrl for all cursor keys', () => {
    const names = { A: 'up', B: 'down', C: 'right', D: 'left', H: 'home', F: 'end' };
    for (let mask = 1; mask <= 7; mask += 1) {
      const modifiers = [mask & 4 ? 'ctrl' : '', mask & 2 ? 'alt' : '', mask & 1 ? 'shift' : ''].filter(Boolean);
      for (const [final, name] of Object.entries(names)) {
        assert.deepEqual(decodeTerminalInput(Buffer.from(`\x1b[1;${mask + 1}${final}`)), [{ keys: [[...modifiers, name].join('+')] }]);
      }
    }
  });

  it('holds an unambiguous modified cursor prefix across frames without delaying Escape', () => {
    const decoder = new TerminalInputDecoder();
    assert.deepEqual(decoder.decode(Buffer.from('\x1b[1;')), []);
    assert.deepEqual(decoder.decode(Buffer.from('2')), []);
    assert.deepEqual(decoder.decode(Buffer.from('D')), [{ keys: ['shift+left'] }]);
    assert.deepEqual(decoder.decode(Buffer.from('\x1b')), [{ keys: ['esc'] }]);
    assert.deepEqual(decodeTerminalInput(Buffer.from('\x1b[200~\x1b[1;2D\x1b[201~')), [{ text: '\x1b[1;2D' }]);
  });

  it('preserves application-cursor arrows from native desktop terminals', () => {
    assert.deepEqual(decodeTerminalInput(Buffer.from('\x1bOA\x1bOB\x1bOC\x1bOD')), [
      { keys: ['up', 'down', 'right', 'left'] },
    ]);
  });

  it('removes bracketed-paste wrappers without losing Unicode text', () => {
    assert.deepEqual(
      decodeTerminalInput(Buffer.from('\x1b[200~中文 paste\x1b[201~', 'utf8')),
      [{ text: '中文 paste' }],
    );
  });

  it('treats CRLF as one Enter key', () => {
    assert.deepEqual(decodeTerminalInput(Buffer.from('command\r\n', 'utf8')), [
      { text: 'command' },
      { keys: ['enter'] },
    ]);
  });

  it('does not delay a standalone Escape key while looking for paste markers', () => {
    assert.deepEqual(decodeTerminalInput(Buffer.from('\x1b', 'utf8')), [{ keys: ['esc'] }]);
  });

  it('keeps newlines inside bracketed paste as text instead of Enter keys', () => {
    assert.deepEqual(
      decodeTerminalInput(Buffer.from('\x1b[200~first\r\nsecond\nthird\x1b[201~', 'utf8')),
      [{ text: 'first\nsecond\nthird' }],
    );
  });

  it('pastes a multi-line Agent prompt and submits it only once', () => {
    assert.deepEqual(decodeTerminalInput(pasteAndSubmit('first\nsecond\nthird')), [
      { text: 'first\nsecond\nthird' },
      { keys: ['enter'] },
    ]);
  });

  it('preserves paste mode when wrappers and Unicode text cross input frames', () => {
    const decoder = new TerminalInputDecoder();

    assert.deepEqual(decoder.decode(Buffer.from('\x1b[20', 'utf8')), []);
    assert.deepEqual(decoder.decode(Buffer.from('0~first\r\n\xe4\xb8', 'binary')), [{ text: 'first\n' }]);
    assert.deepEqual(decoder.decode(Buffer.from('\xadsecond\x1b[2', 'binary')), [{ text: '中second' }]);
    assert.deepEqual(decoder.decode(Buffer.from('01~next\r', 'utf8')), [
      { text: 'next' },
      { keys: ['enter'] },
    ]);
  });
});

describe('extractPanePreview', () => {
  it('keeps Claude prose and ignores its following tool and task UI', () => {
    assert.equal(
      extractPanePreview(`
⏺ 修法：在纹理退休的唯一入口打上死亡标记，异步 finalize 回来时先检查。

⏺ Update(packages/renderer-three/src/renderer/core/rendererCore.ts)
  ⎿ Added 6 lines
  10 tasks (9 done, 1 open)
  ◻ Reuse baked textures on zoom rebuild
────────────────────────────────────────
❯
`),
      '修法：在纹理退休的唯一入口打上死亡标记，异步 finalize 回来时先检查。',
    );
  });

  it('extracts Agy CLI indented prose above the composer box and detects live running state', () => {
    const doneScreen = `
● Ran (bl --version && npm view bailian-cli version 2>&1 || true) (ctrl+o to expand)
▸ Thought for 10s, 542 tokens
  在调用百炼 CLI 生成中文旁白前做了版本预检：
  • 当前已安装 bl CLI：2.14.0（本地 skill：2.10.4）
  • npm 最新版本：2.15.0
  有新版本的 bl 可用（当前 2.14.0，最新 2.15.0），要先升级（bl update 会一并刷新
  skill）再继续生成配音，还是直接用当前版本 2.14.0 开跑？
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
ctx ██████▒········ 44.4% · 32 tok/s · gemini-weekly 89.5% (6d6h)
`;
    assert.equal(
      extractPanePreview(doneScreen),
      '有新版本的 bl 可用（当前 2.14.0，最新 2.15.0），要先升级（bl update 会一并刷新 skill）再继续生成配音，还是直接用当前版本 2.14.0 开跑？',
    );
    assert.equal(detectPaneWorkingStatus(doneScreen), false);

    const workingScreen = `
○ Running (python3 - <<'PY' import hashlib) (ctrl+o to expand)
⢿  4/6 steps · Running command... 11s
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
  ● [15:24:11] python3 - <<'PY' import hashlib... running
────────────────────────────────────────────────────────────────────────────────
ctx █████░········· 35.1% · -- tok/s · gemini-weekly 88.9% (6d6h)
`;
    assert.equal(detectPaneWorkingStatus(workingScreen), true);

    const idleWithDaemonScreen = `
  要不要我现在顺手把上面 4 个小尾巴一并收干净？
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
  ● [02:13:25] ./apps/ipad-host/.build/mac-companion-server running
────────────────────────────────────────────────────────────────────────────────
ctx ██████········· 40.0% · -- tok/s · gemini-weekly 38.8% (1d15h)
`;
    assert.equal(detectPaneWorkingStatus(idleWithDaemonScreen), false);

    // 12-step update_steps checklist pushes the active spinner >10 lines above the composer.
    const longChecklistWorkingScreen = `
⣻  11/12 steps · Running command... 18s
  ⎿  ✓ Step 1
     ✓ Step 2
     ✓ Step 3
     ✓ Step 4
     ✓ Step 5
     ✓ Step 6
     ✓ Step 7
     ✓ Step 8
     ✓ Step 9
     ✓ Step 10
     ● Step 11 in progress
     ○ Step 12 pending
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
ctx ███████░······· 49.7% · -- tok/s · gemini-weekly 9.7% (10h35m)
`;
    assert.equal(detectPaneWorkingStatus(longChecklistWorkingScreen), true);

    const activeToolOnlyScreen = `
● Using McpAgy-fastFastRunChecks (Executing final macOS Swift typecheck...) (ctrl+o to expand)
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
ctx ████··········· 27.6% · -- tok/s · gemini-weekly 9.7% (10h36m)
`;
    assert.equal(detectPaneWorkingStatus(activeToolOnlyScreen), true);

    // Narrow mobile-wrapped Agy braille spinner (`⣿` + wrapped ctx/weekly footer)
    const wrappedAgySpinnerScreen = `
> 自己测试一下，是不是 FIM 模式的？
⣿  Implementing a debounce and in-flight
cancellation mechanism prevents prediction
request queu... 20s

>

ctx ████············ 27.4% · 74 tok/s · gemini-
weekly 78% (5d9h)
`;
    assert.equal(detectPaneWorkingStatus(wrappedAgySpinnerScreen), true);

    // Codex working line sits 5+ lines from bottom above Tip, composer, model and warnings.
    const codexWorkingScreen = `
• Ran ps -p 34559 -o pid=,ppid=,etime=,comm= …
  └ before=13.64 GB after=10.38 GB
• Working (6m 30s • esc to interrupt)
  └ Tip: For models with adjustable reasoning, press ⌥. to increase reasoning effort.
› Ask Codex to do anything
  GPT-6.2-Sol high · ~/code/canvas-three-gpu · 清理磁盘
  ← for agents · ? for shortcuts                       ⚠ 5 warnings · f2 to view
`;
    assert.equal(detectPaneWorkingStatus(codexWorkingScreen), true);

    const codexIdleScreen = `
• 发布完成，所有测试均已通过。
─ Worked for 3m 52s ────────────────────
› Ask Codex to do anything
  GPT-6.2-Sol high · ~/code/canvas-three-gpu · 清理磁盘
  ← for agents · ? for shortcuts
`;
    assert.equal(detectPaneWorkingStatus(codexIdleScreen), false);

    // Prose mentioning "esc to cancel" on an idle/done screen must not false-positive.
    const proseMentioningEscScreen = `
  说明：用户可按 Tab / Esc to cancel 取消幽灵补全。
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
ctx ████··········· 28.0% · -- tok/s · gemini-weekly 78% (5d9h)
`;
    assert.equal(detectPaneWorkingStatus(proseMentioningEscScreen), false);

    assert.equal(effectiveHerdrStatus({ status: 'done', liveWorking: true }), 'working');
    assert.equal(effectiveHerdrStatus({ status: 'done', liveWorking: false }), 'done');
    assert.equal(effectiveHerdrStatus({ status: 'idle', liveWorking: true }), 'working');
    assert.equal(effectiveHerdrStatus({ status: 'working', liveWorking: false }), 'working');
    // Protocol-first Agy lifecycle hook priority matrix
    assert.equal(effectiveHerdrStatus({ status: 'idle', liveWorking: false, hookStatus: 'working' }), 'working');
    assert.equal(effectiveHerdrStatus({ status: 'done', liveWorking: false, hookStatus: 'working' }), 'working');
    assert.equal(effectiveHerdrStatus({ status: 'idle', liveWorking: false, hookStatus: 'blocked' }), 'blocked');
    assert.equal(effectiveHerdrStatus({ status: 'blocked', liveWorking: false, hookStatus: 'working' }), 'blocked');
    assert.equal(effectiveHerdrStatus({ status: 'waiting_approval', liveWorking: false, hookStatus: 'working' }), 'waiting_approval');
    assert.equal(effectiveHerdrStatus({ status: 'working', liveWorking: true, hookStatus: 'done' }), 'done');
    assert.equal(effectiveHerdrStatus({ status: 'idle', liveWorking: false, hookStatus: 'done', hookStatusUpdatedAt: 100_000 }, 130_000), 'done');
    assert.equal(effectiveHerdrStatus({ status: 'idle', liveWorking: false, hookStatus: 'done', hookStatusUpdatedAt: 100_000 }, 300_000), 'idle');
    assert.equal(effectiveHerdrStatus({ status: 'working', liveWorking: true, hookStatus: 'idle' }), 'idle');
    assert.equal(effectiveHerdrStatus({ status: 'working', liveWorking: false, hookStatus: 'error' }), 'error');

    // applyAgyHookStates binds only agy sessions and respects conversationId isolation
    const mockSessions: HerdrSession[] = [
      {
        id: 'herdr:w36:p3', paneId: 'w36:p3', workspaceId: 'w36', workspace: 'TermBridge',
        name: 'GhostTab', command: 'agy', agent: 'agy', agentSessionId: 'conv-parent',
        status: 'idle', cols: 80, rows: 24, createdAt: 1, revision: 1, viewers: [], watching: false,
      },
      {
        id: 'herdr:w36:p8', paneId: 'w36:p8', workspaceId: 'w36', workspace: 'TermBridge',
        name: 'motif-auditor', command: 'codex', agent: 'codex',
        status: 'idle', cols: 80, rows: 24, createdAt: 1, revision: 1, viewers: [], watching: false,
      },
    ];
    const mockRecords = [{
      version: 1 as const, agent: 'agy' as const, conversationId: 'conv-parent', paneId: 'w36:p3',
      agentPid: process.pid, event: 'PreInvocation', state: 'working' as const, updatedAt: 123_456,
    }];
    applyAgyHookStates(mockSessions, {
      load: () => mockRecords,
      resolve: (q, recs) => (recs ?? mockRecords).find((r) => q.conversationId ? r.conversationId === q.conversationId : r.paneId === q.paneId),
    });
    assert.equal(mockSessions[0]?.hookStatus, 'working');
    assert.equal(effectiveHerdrStatus(mockSessions[0]!), 'working');
    assert.equal(mockSessions[1]?.hookStatus, undefined);
    assert.equal(
      extractPanePreview(`
  正在处理请求。
  … 31 more actions (24 reads, 3 edits, 4 tools) …
────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────
ctx ██████········· 40.0% · -- tok/s · gemini-weekly 38.8% (1d15h)
`),
      '正在处理请求。',
    );
  });

  it('ignores Agy CLI tool call and running-progress bullet lines', () => {
    assert.equal(
      extractPanePreview(`
● 两个问题已定位，正在验证构建。

● Used McpAgy-fastFastBatchSearch (Executed locate Android Brain files) (ctrl+o to expand)
● Ran (bl --version && npm view bailian-cli version 2>&1 || true) (ctrl+o to expand)
● Agent(research: Visual QA Inspector) · Gemini 4 Neon Reading file · 12s
● [15:08:59] ls -la ~/Library/Application\\ Support/Canvas... running
`),
      '两个问题已定位，正在验证构建。',
    );
    assert.equal(
      extractPanePreview(`
● Used 3 tools (McpAgy-fastFastBatchSearch ×3) (ctrl+o to expand)
`),
      undefined,
    );
  });

  it('returns the final wrapped line from a Codex response block', () => {
    assert.equal(
      extractPanePreview(`
• Ran npm view bytespost-canvas version
  └ 0.1.3

────────────────────────────────────────

• 发布完成。

  - bytespost-canvas@0.1.3 已发布
  - Registry 全新安装成功

  普通 npm 登录不用重复，但受 npm 2FA 策略影响，今后直接发布仍可能要求安全密钥确认；彻底免交互发布需要配置 GitHub Actions
  OIDC trusted publishing。

─ Worked for 3m 52s ────────────────────

› Find and fix a bug in @filename
`),
      'OIDC trusted publishing。',
    );
  });
});

describe('HerdrBridge.createSession', () => {
  it('creates a background TermBridge workspace on first create, reuses it as tabs, launches commands, and survives bridge restart', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-create-'));
    const socketPath = join(dir, 'herdr.sock');
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const workspaces: Array<{ workspace_id: string; label: string }> = [
      { workspace_id: 'w1', label: 'existing-project' },
    ];
    const panes = new Map<string, {
      pane_id: string; workspace_id: string; tab_id: string; label?: string;
      cwd?: string; text: string; revision: number; inputs: Array<{ text?: string; keys?: string[] }>;
    }>();
    let wsSeq = 1;
    let tabSeq = 0;
    let paneSeq = 0;

    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string; params: Record<string, unknown> };
        calls.push({ method: req.method, params: req.params });
        const reply = (result: Record<string, unknown>) =>
          connection.end(JSON.stringify({ id: req.id, result }) + '\n');

        if (req.method === 'session.snapshot') {
          return reply({
            type: 'session_snapshot',
            snapshot: {
              version: '0.9.3',
              protocol: 22,
              workspaces,
              tabs: [],
              layouts: [{
                panes: [...panes.values()].map((p) => ({ pane_id: p.pane_id, rect: { width: 100, height: 30 } })),
              }],
              panes: [...panes.values()].map((p) => ({
                pane_id: p.pane_id, workspace_id: p.workspace_id, tab_id: p.tab_id,
                label: p.label, cwd: p.cwd, agent_status: 'idle', revision: p.revision,
              })),
              agents: [],
            },
          });
        }
        if (req.method === 'workspace.create') {
          const wid = `w${++wsSeq}`;
          const tid = `${wid}:t${++tabSeq}`;
          const pid = `${wid}:p${++paneSeq}`;
          workspaces.push({ workspace_id: wid, label: String(req.params.label || wid) });
          panes.set(pid, {
            pane_id: pid, workspace_id: wid, tab_id: tid,
            cwd: typeof req.params.cwd === 'string' ? req.params.cwd : undefined,
            text: '% ', revision: 1, inputs: [],
          });
          return reply({
            type: 'workspace_created',
            workspace: { workspace_id: wid, label: req.params.label },
            tab: { tab_id: tid, workspace_id: wid, label: '1' },
            root_pane: { pane_id: pid, workspace_id: wid, tab_id: tid, agent_status: 'idle', revision: 1 },
          });
        }
        if (req.method === 'tab.create') {
          const wid = String(req.params.workspace_id);
          const tid = `${wid}:t${++tabSeq}`;
          const pid = `${wid}:p${++paneSeq}`;
          panes.set(pid, {
            pane_id: pid, workspace_id: wid, tab_id: tid,
            label: typeof req.params.label === 'string' ? req.params.label : undefined,
            cwd: typeof req.params.cwd === 'string' ? req.params.cwd : undefined,
            text: '% ', revision: 1, inputs: [],
          });
          return reply({
            type: 'tab_created',
            tab: { tab_id: tid, workspace_id: wid, label: req.params.label },
            root_pane: { pane_id: pid, workspace_id: wid, tab_id: tid, agent_status: 'idle', revision: 1 },
          });
        }
        if (req.method === 'pane.rename') {
          const pane = panes.get(String(req.params.pane_id));
          if (pane && typeof req.params.label === 'string') pane.label = req.params.label;
          return reply({ type: 'ok' });
        }
        if (req.method === 'pane.read') {
          const pane = panes.get(String(req.params.pane_id));
          return reply({ type: 'pane_read', read: { text: pane?.text ?? '', revision: pane?.revision ?? 1 } });
        }
        if (req.method === 'pane.send_input') {
          const pane = panes.get(String(req.params.pane_id));
          if (pane) {
            pane.inputs.push({
              text: typeof req.params.text === 'string' ? req.params.text : undefined,
              keys: Array.isArray(req.params.keys) ? req.params.keys as string[] : undefined,
            });
            pane.revision++;
          }
          return reply({ type: 'ok' });
        }
        return reply({ type: 'ok' });
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });

    try {
      const bridge = new HerdrBridge({
        socketPath,
        onOutput() {},
        onExit() {},
        shellReadyTimeoutMs: 200,
        shellReadyPollMs: 5,
        shellReadySettleMs: 5,
      });

      // Concurrent creates must serialize so only ONE TermBridge workspace is created.
      const [first, second] = await Promise.all([
        bridge.createSession({
          label: 'agy',
          cwd: '/tmp/project-a',
          shellCommand: 'unset DASHSCOPE_API_KEY; proxy && agy',
        }),
        bridge.createSession({
          label: 'shell',
          cwd: '/tmp/project-b',
        }),
      ]);

      assert.equal(first.workspace, TERMBRIDGE_HERDR_WORKSPACE);
      assert.equal(first.name, 'agy');
      assert.equal(second.workspace, TERMBRIDGE_HERDR_WORKSPACE);
      assert.equal(second.name, 'shell');
      assert.equal(first.workspaceId, second.workspaceId, 'second session must reuse the TermBridge workspace');

      const wsCreates = calls.filter((c) => c.method === 'workspace.create');
      const tabCreates = calls.filter((c) => c.method === 'tab.create');
      assert.equal(wsCreates.length, 1);
      assert.equal(wsCreates[0]!.params.focus, false, 'workspace.create must never steal desktop focus');
      assert.equal(wsCreates[0]!.params.label, TERMBRIDGE_HERDR_WORKSPACE);
      assert.equal(tabCreates.length, 1);
      assert.equal(tabCreates[0]!.params.focus, false, 'tab.create must never steal desktop focus');
      assert.equal(tabCreates[0]!.params.workspace_id, first.workspaceId);

      // Flush launch queue by issuing a follow-up write on the first session; launch must precede it.
      await bridge.write(first, Buffer.from('after', 'utf8'));
      const firstPane = panes.get(first.paneId)!;
      assert.equal(firstPane.inputs[0]?.text, ' unset DASHSCOPE_API_KEY; proxy && agy');
      assert.deepEqual(firstPane.inputs[1]?.keys, ['enter']);
      assert.equal(firstPane.inputs[2]?.text, 'after');

      const secondPane = panes.get(second.paneId)!;
      assert.equal(secondPane.inputs.length, 0, 'shell sessions must not send a launch command');

      // Simulated Host restart: a brand-new HerdrBridge rediscovers both sessions cleanly.
      const restarted = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      const rediscovered = await restarted.refresh();
      assert.deepEqual(
        rediscovered.map((s) => ({ id: s.id, workspace: s.workspace, name: s.name })).sort((a, b) => a.id.localeCompare(b.id)),
        [
          { id: first.id, workspace: TERMBRIDGE_HERDR_WORKSPACE, name: 'agy' },
          { id: second.id, workspace: TERMBRIDGE_HERDR_WORKSPACE, name: 'shell' },
        ].sort((a, b) => a.id.localeCompare(b.id)),
      );
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('throws HerdrCreateUnavailableError when Herdr lacks workspace.create support', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-fallback-'));
    const socketPath = join(dir, 'herdr.sock');
    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string };
        if (req.method === 'session.snapshot') {
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'session_snapshot',
              snapshot: { version: '0.8.0', protocol: 19, workspaces: [], tabs: [], layouts: [], panes: [], agents: [] },
            },
          }) + '\n');
          return;
        }
        connection.end(JSON.stringify({
          id: req.id,
          error: { code: 'method_not_found', message: 'unknown method workspace.create' },
        }) + '\n');
      });
    });
    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });
    try {
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      await assert.rejects(
        () => bridge.createSession({ label: 'agy', shellCommand: 'agy' }),
        HerdrCreateUnavailableError,
      );
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('uses native HerdrTerminal on desktop session_create and preserves phone non-resizing', () => {
    assert.equal(shouldUseNativeHerdrOnCreate('macos'), true);
    assert.equal(shouldUseNativeHerdrOnCreate('darwin'), true);
    assert.equal(shouldUseNativeHerdrOnCreate('linux'), true);
    assert.equal(shouldUseNativeHerdrOnCreate('win32'), true);
    assert.equal(shouldUseNativeHerdrOnCreate(undefined), true);
    assert.equal(shouldUseNativeHerdrOnCreate('android'), false);
    assert.equal(shouldUseNativeHerdrOnCreate('ios'), false);
    assert.equal(shouldUseNativeHerdrOnCreate('iOS'), false);
  });
});

describe('HerdrBridge pane.process_info session identity fallback', () => {
  const CODEX_UUID = '01a1feec-413f-79b2-8b4b-f1bb95372ebd';
  const CLAUDE_UUID = '11111111-2222-4333-8444-555555555555';
  const AGY_UUID = 'b65f80e2-6203-4df1-b12e-a87d526d3abb';

  it('extracts explicit resumed session ids for codex, claude, and agy without guessing flags or prompts', () => {
    assert.deepEqual(
      extractAgentSessionFromProcesses('codex', [
        { name: 'codex', argv: ['codex', '--yolo', 'resume', CODEX_UUID] },
      ]),
      { agent: 'codex', kind: 'id', source: 'herdr:process_info', value: CODEX_UUID },
    );

    assert.deepEqual(
      extractAgentSessionFromProcesses('codex', [
        { name: 'codex', argv: ['/opt/homebrew/bin/codex', 'resume', '--all', '-m', 'gpt-5', CODEX_UUID] },
      ]),
      { agent: 'codex', kind: 'id', source: 'herdr:process_info', value: CODEX_UUID },
    );

    assert.equal(
      extractAgentSessionFromProcesses('codex', [
        { name: 'codex', argv: ['codex', '--yolo', 'resume', '--last'] },
      ]),
      undefined,
    );

    assert.deepEqual(
      extractAgentSessionFromProcesses('claude', [
        { name: 'claude', argv: ['claude', '--resume', CLAUDE_UUID] },
      ]),
      { agent: 'claude', kind: 'id', source: 'herdr:process_info', value: CLAUDE_UUID },
    );

    assert.deepEqual(
      extractAgentSessionFromProcesses('claude', [
        { name: 'claude', argv: ['claude', `-r`, CLAUDE_UUID] },
      ]),
      { agent: 'claude', kind: 'id', source: 'herdr:process_info', value: CLAUDE_UUID },
    );

    assert.deepEqual(
      extractAgentSessionFromProcesses('claude', [
        { name: 'claude', argv: ['claude', `--session-id=${CLAUDE_UUID}`] },
      ]),
      { agent: 'claude', kind: 'id', source: 'herdr:process_info', value: CLAUDE_UUID },
    );

    assert.equal(
      extractAgentSessionFromProcesses('claude', [
        { name: 'claude', argv: ['claude', '--continue'] },
      ]),
      undefined,
    );

    assert.deepEqual(
      extractAgentSessionFromProcesses('agy', [
        { name: 'agy', argv: ['agy', '--dangerously-skip-permissions', '--conversation', AGY_UUID] },
      ]),
      { agent: 'agy', kind: 'id', source: 'herdr:process_info', value: AGY_UUID },
    );

    // Rejects mismatched process binaries and non-UUID tokens.
    assert.equal(
      extractAgentSessionFromProcesses('codex', [
        { name: 'node', argv: ['node', '/tmp/other.js', 'resume', CODEX_UUID] },
      ]),
      undefined,
    );
    assert.equal(
      extractAgentSessionFromProcesses('codex', [
        { name: 'codex', argv: ['codex', 'resume', '../etc/passwd'] },
      ]),
      undefined,
    );
  });

  it('probes pane.process_info when snapshot omits agent_session and yields to hook agent_session once reported', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-procinfo-'));
    const socketPath = join(dir, 'herdr.sock');
    let hookSession: { agent: string; kind: string; source: string; value: string } | undefined;
    let processInfoCalls = 0;

    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string; params: Record<string, unknown> };
        if (req.method === 'session.snapshot') {
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'session_snapshot',
              snapshot: {
                version: '0.9.3',
                protocol: 22,
                workspaces: [{ workspace_id: 'w2Q', label: '清理磁盘' }],
                tabs: [],
                layouts: [{ panes: [{ pane_id: 'w2Q:p1', rect: { width: 120, height: 40 } }] }],
                panes: [{
                  pane_id: 'w2Q:p1', workspace_id: 'w2Q', tab_id: 'w2Q:t1',
                  agent: 'codex', agent_status: 'done', revision: 4, cwd: '/code/app',
                }],
                agents: [{
                  pane_id: 'w2Q:p1', agent: 'codex', agent_status: 'done',
                  ...(hookSession ? { agent_session: hookSession } : {}),
                }],
              },
            },
          }) + '\n');
          return;
        }
        if (req.method === 'pane.process_info') {
          processInfoCalls += 1;
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'pane_process_info',
              process_info: {
                pane_id: 'w2Q:p1',
                foreground_processes: [
                  { pid: 20117, name: 'codex', argv: ['codex', '--yolo', 'resume', CODEX_UUID] },
                ],
              },
            },
          }) + '\n');
          return;
        }
        connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });

    try {
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      const first = await bridge.refresh();
      assert.equal(processInfoCalls, 1);
      assert.equal(first[0]?.agentSessionId, CODEX_UUID);
      assert.deepEqual(first[0]?.agentSessionRef, {
        agent: 'codex',
        kind: 'id',
        source: 'herdr:process_info',
        value: CODEX_UUID,
      });

      // Second refresh within TTL reuses cached process_info without extra RPC.
      const second = await bridge.refresh();
      assert.equal(processInfoCalls, 1);
      assert.equal(second[0]?.agentSessionId, CODEX_UUID);

      // Once Herdr's own hook reports agent_session, it takes authority immediately.
      hookSession = { agent: 'codex', kind: 'path', source: 'herdr:codex', value: '/tmp/rollout.jsonl' };
      const third = await bridge.refresh();
      assert.equal(processInfoCalls, 1);
      assert.equal(third[0]?.agentSessionId, '/tmp/rollout.jsonl');
      assert.deepEqual(third[0]?.agentSessionRef, hookSession);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('disables pane.process_info probing gracefully on older Herdr servers without the RPC', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-no-procinfo-'));
    const socketPath = join(dir, 'herdr.sock');
    let processInfoCalls = 0;

    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string };
        if (req.method === 'session.snapshot') {
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'session_snapshot',
              snapshot: {
                version: '0.8.0',
                protocol: 19,
                workspaces: [{ workspace_id: 'w1', label: 'old' }],
                tabs: [],
                layouts: [{ panes: [{ pane_id: 'w1:p1', rect: { width: 80, height: 24 } }] }],
                panes: [{ pane_id: 'w1:p1', workspace_id: 'w1', tab_id: 'w1:t1', agent: 'codex', agent_status: 'idle', revision: 1 }],
                agents: [{ pane_id: 'w1:p1', agent: 'codex', agent_status: 'idle' }],
              },
            },
          }) + '\n');
          return;
        }
        if (req.method === 'pane.process_info') {
          processInfoCalls += 1;
          connection.end(JSON.stringify({
            id: req.id,
            error: { code: 'method_not_found', message: 'unknown method pane.process_info' },
          }) + '\n');
          return;
        }
        connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });

    try {
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      const first = await bridge.refresh();
      assert.equal(first[0]?.agentSessionId, undefined);
      assert.equal(processInfoCalls, 1);

      await bridge.refresh();
      assert.equal(processInfoCalls, 1, 'must stop probing after method_not_found');
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('heals daemon-hijacked Codex hook sessions and resolves fresh codex panes via session_index.jsonl', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-codex-daemon-'));
    const home = join(dir, 'home');
    const repo = join(home, 'code', 'canvas-three-gpu');
    const socketPath = join(dir, 'herdr.sock');
    const UUID_CLEANUP = '01a1feec-413f-79b2-8b4b-f1bb95372ebd';
    const UUID_GLASS = '01a268e2-cccd-7f91-8704-b9be3793563e';
    const UUID_NEW = '01a268f5-0000-7000-8000-000000000005';

    mkdirSync(repo, { recursive: true });
    mkdirSync(join(home, '.codex', 'sessions', '2026', '11', '21'), { recursive: true });
    mkdirSync(join(home, '.codex', 'sessions', '2026', '12', '11'), { recursive: true });
    writeFileSync(
      join(home, '.codex', 'sessions', '2026', '11', '21', `rollout-2026-11-21T08-24-18-${UUID_CLEANUP}.jsonl`),
      `${JSON.stringify({ type: 'session_meta', payload: { id: UUID_CLEANUP, cwd: repo } })}\n`,
    );
    writeFileSync(
      join(home, '.codex', 'sessions', '2026', '12', '11', `rollout-2026-12-11T22-13-43-${UUID_GLASS}.jsonl`),
      `${JSON.stringify({ type: 'session_meta', payload: { id: UUID_GLASS, cwd: repo } })}\n`,
    );
    writeFileSync(
      join(home, '.codex', 'sessions', '2026', '12', '11', `rollout-2026-12-11T23-00-00-${UUID_NEW}.jsonl`),
      `${JSON.stringify({ type: 'session_meta', payload: { id: UUID_NEW, cwd: repo } })}\n`,
    );
    writeFileSync(join(home, '.codex', 'session_index.jsonl'), [
      JSON.stringify({ id: UUID_CLEANUP, thread_name: '清理磁盘', updated_at: '2026-11-21T16:24:40Z' }),
      JSON.stringify({ id: UUID_GLASS, thread_name: 'Review macOS 玻璃体验', updated_at: '2026-12-12T06:14:40Z' }),
      JSON.stringify({ id: UUID_NEW, thread_name: '新开的会话', updated_at: '2026-12-12T07:00:00Z' }),
    ].join('\n') + '\n');

    let pane1Title = '清理磁盘 | canvas-three-gpu';
    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string; params?: { pane_id?: string } };
        if (req.method === 'session.snapshot') {
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'session_snapshot',
              snapshot: {
                version: '0.9.3',
                protocol: 22,
                workspaces: [
                  { workspace_id: 'w1', label: '清理磁盘' },
                  { workspace_id: 'w2', label: '产品设计' },
                ],
                tabs: [],
                layouts: [{ panes: [
                  { pane_id: 'w1:p1', rect: { width: 120, height: 40 } },
                  { pane_id: 'w2:p3', rect: { width: 120, height: 40 } },
                ] }],
                panes: [
                  {
                    pane_id: 'w1:p1', workspace_id: 'w1', tab_id: 'w1:t1',
                    agent: 'codex', agent_status: 'idle', cwd: repo, revision: 12,
                    terminal_title_stripped: pane1Title,
                    agent_session: { agent: 'codex', kind: 'id', source: 'herdr:codex', value: UUID_GLASS },
                  },
                  {
                    pane_id: 'w2:p3', workspace_id: 'w2', tab_id: 'w2:t1',
                    agent: 'codex', agent_status: 'working', cwd: repo, revision: 480,
                    terminal_title_stripped: 'Review macOS 玻璃体验 | canvas-three-gpu',
                  },
                ],
                agents: [
                  {
                    pane_id: 'w1:p1', agent: 'codex', agent_status: 'idle', cwd: repo,
                    agent_session: { agent: 'codex', kind: 'id', source: 'herdr:codex', value: UUID_GLASS },
                  },
                  { pane_id: 'w2:p3', agent: 'codex', agent_status: 'working', cwd: repo },
                ],
              },
            },
          }) + '\n');
          return;
        }
        if (req.method === 'pane.process_info') {
          const isPane1 = req.params?.pane_id === 'w1:p1';
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'pane_process_info',
              process_info: {
                pane_id: req.params?.pane_id,
                foreground_processes: isPane1
                  ? [{ pid: 20117, name: 'codex', argv: ['codex', '--yolo', 'resume', UUID_CLEANUP] }]
                  : [{ pid: 78437, name: 'codex', argv: ['codex', '--yolo'] }],
              },
            },
          }) + '\n');
          return;
        }
        connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });

    try {
      const bridge = new HerdrBridge({ socketPath, home, onOutput() {}, onExit() {} });
      await bridge.refresh();

      const p1 = bridge.sessions.get('herdr:w1:p1')!;
      const p2 = bridge.sessions.get('herdr:w2:p3')!;
      assert.equal(p1.agentSessionId, UUID_CLEANUP, 'hijacked w1:p1 must heal back to its real resumed session');
      assert.equal(p2.agentSessionId, UUID_GLASS, 'fresh w2:p3 must bind to its verified session_index thread');
      assert.equal(p2.agentSessionRef?.source, 'herdr:codex_index');

      // If w1:p1 switches threads via `/new`, its stale `resume UUID_CLEANUP` argv is ignored in favor of the new title.
      pane1Title = '新开的会话 | canvas-three-gpu';
      await bridge.refresh();
      assert.equal(bridge.sessions.get('herdr:w1:p1')?.agentSessionId, UUID_NEW);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('renames a Herdr pane via agent.rename and pane.rename and refreshes the session name', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'termbridge-herdr-rename-'));
    const socketPath = join(dir, 'herdr.sock');
    let currentName = 'agy';
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    const server = net.createServer((connection) => {
      let input = '';
      connection.on('data', (chunk) => {
        input += chunk.toString('utf8');
        const newline = input.indexOf('\n');
        if (newline === -1) return;
        const req = JSON.parse(input.slice(0, newline)) as { id: string; method: string; params?: Record<string, unknown> };
        calls.push({ method: req.method, params: req.params ?? {} });
        if (req.method === 'agent.rename' && typeof req.params?.name === 'string') {
          currentName = req.params.name;
          connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
          return;
        }
        if (req.method === 'pane.rename' && typeof req.params?.label === 'string') {
          currentName = req.params.label;
          connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
          return;
        }
        if (req.method === 'session.snapshot') {
          connection.end(JSON.stringify({
            id: req.id,
            result: {
              type: 'session_snapshot',
              snapshot: {
                version: '0.9.3',
                protocol: 22,
                workspaces: [{ workspace_id: 'w1', label: 'TermBridge' }],
                tabs: [],
                layouts: [{ panes: [{ pane_id: 'w1:p7', rect: { width: 100, height: 40 } }] }],
                panes: [{ pane_id: 'w1:p7', workspace_id: 'w1', tab_id: 'w1:t1', agent: 'agy', agent_status: 'idle', label: currentName, revision: 2 }],
                agents: [{ pane_id: 'w1:p7', name: currentName, agent: 'agy', agent_status: 'idle' }],
              },
            },
          }) + '\n');
          return;
        }
        connection.end(JSON.stringify({ id: req.id, result: { type: 'ok' } }) + '\n');
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once('error', reject);
      server.listen(socketPath, resolve);
    });

    try {
      const bridge = new HerdrBridge({ socketPath, onOutput() {}, onExit() {} });
      await bridge.refresh();
      const session = bridge.sessions.get('herdr:w1:p7')!;
      const renamed = await bridge.rename(session, '相机拍照');
      assert.equal(renamed, '相机拍照');
      assert.equal(bridge.sessions.get('herdr:w1:p7')?.name, '相机拍照');
      assert.deepEqual(
        calls.filter((c) => c.method === 'agent.rename' || c.method === 'pane.rename'),
        [
          { method: 'agent.rename', params: { target: 'w1:p7', name: '相机拍照' } },
          { method: 'pane.rename', params: { pane_id: 'w1:p7', label: '相机拍照' } },
        ],
      );
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('decodes Kitty CSI-u keys (including Shift+Enter and chunk splits) cleanly without alt+[ corruption', () => {
    const decoder = new TerminalInputDecoder();
    assert.deepEqual(decoder.decode(Buffer.from('\x1b[13;2u', 'utf8')), [{ keys: ['shift+enter'] }]);
    assert.deepEqual(decoder.decode(Buffer.from('\x1b[13u\x1b[27u\x1b[127u', 'utf8')), [
      { keys: ['enter', 'esc', 'backspace'] },
    ]);
    // Release events (:3) are ignored cleanly
    assert.deepEqual(decoder.decode(Buffer.from('\x1b[13;1:3u', 'utf8')), []);
    // Split CSI-u sequence across two chunks
    assert.deepEqual(decoder.decode(Buffer.from('\x1b[13;', 'utf8')), []);
    assert.deepEqual(decoder.decode(Buffer.from('2u', 'utf8')), [{ keys: ['shift+enter'] }]);
  });

  it('wakes compatible polling immediately after writeViewer so keystroke echo arrives well under 1s', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'tb-herdr-echo-'));
    const socketPath = join(dir, 'herdr.sock');
    let typed = '';
    const server = net.createServer((socket) => {
      let buf = '';
      socket.on('data', (chunk) => {
        buf += chunk.toString('utf8');
        let idx: number;
        while ((idx = buf.indexOf('\n')) >= 0) {
          const req = JSON.parse(buf.slice(0, idx));
          buf = buf.slice(idx + 1);
          if (req.method === 'session.snapshot') {
            socket.write(JSON.stringify({
              id: req.id,
              result: {
                snapshot: {
                  version: '0.9.3',
                  protocol: 22,
                  workspaces: [{ workspace_id: 'w1', label: 'EchoWS' }],
                  panes: [{ pane_id: 'w1:p1', workspace_id: 'w1', tab_id: 't1', label: 'EchoPane', agent: 'agy', agent_status: 'idle', revision: 1 }],
                  agents: [],
                  layouts: [{ panes: [{ pane_id: 'w1:p1', rect: { width: 80, height: 24 } }] }],
                },
              },
            }) + '\n');
          } else if (req.method === 'events.wait') {
            socket.write(JSON.stringify({
              id: req.id,
              error: { code: 'unsupported_event_wait_match', message: 'events.wait currently supports pane agent status matches' },
            }) + '\n');
          } else if (req.method === 'pane.send_input') {
            if (typeof req.params?.text === 'string') typed += req.params.text;
            socket.write(JSON.stringify({ id: req.id, result: { ok: true } }) + '\n');
          } else if (req.method === 'pane.read') {
            socket.write(JSON.stringify({
              id: req.id,
              result: { read: { text: `> ${typed}`, revision: 1 + typed.length } },
            }) + '\n');
          } else {
            socket.write(JSON.stringify({ id: req.id, result: {} }) + '\n');
          }
        }
      });
    });
    await new Promise<void>((resolve) => server.listen(socketPath, resolve));
    const outputs: string[] = [];
    const bridge = new HerdrBridge({
      socketPath,
      onOutput: (_session, screens) => outputs.push(screens.terminal.toString('utf8')),
      onExit: () => {},
    });
    try {
      await bridge.refresh();
      const session = bridge.sessions.get('herdr:w1:p1')!;
      await bridge.addViewer(session, 1, 1, 'terminal', false, undefined, 24);
      // Let events.wait switch outputMode -> 'poll' and enter the 1000ms idle poll sleep.
      await new Promise((resolve) => setTimeout(resolve, 60));

      const startedAt = Date.now();
      await bridge.writeViewer(session, 1, 1, Buffer.from('hello', 'utf8'));
      const deadline = Date.now() + 500;
      while (!outputs.some((o) => o.includes('> hello')) && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
      const elapsedMs = Date.now() - startedAt;
      assert.equal(outputs.some((o) => o.includes('> hello')), true, 'typed text should echo rapidly');
      assert.equal(elapsedMs < 450, true, `expected fast post-input echo (<450ms), got ${elapsedMs}ms`);
      bridge.removeViewer(session, 1, 1);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('inserts enterSettleDelayMs between pasted text and Enter and rejects unattached writeViewer', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'tb-herdr-settle-'));
    const socketPath = join(dir, 'herdr.sock');
    const sendTimestamps: Array<{ params: Record<string, unknown>; at: number }> = [];
    const server = net.createServer((socket) => {
      let buf = '';
      socket.on('data', (chunk) => {
        buf += chunk.toString('utf8');
        let idx = buf.indexOf('\n');
        while (idx !== -1) {
          const req = JSON.parse(buf.slice(0, idx)) as { id: string; method: string; params: Record<string, unknown> };
          buf = buf.slice(idx + 1);
          if (req.method === 'session.snapshot') {
            socket.write(JSON.stringify({
              id: req.id,
              result: {
                snapshot: {
                  version: '0.9.3',
                  protocol: 22,
                  workspaces: [{ workspace_id: 'w1', label: 'Work' }],
                  panes: [{ pane_id: 'w1:p1', workspace_id: 'w1', tab_id: 't1', agent: 'codex', agent_status: 'idle', revision: 7 }],
                  agents: [],
                  layouts: [],
                },
              },
            }) + '\n');
          } else if (req.method === 'pane.send_input') {
            sendTimestamps.push({ params: req.params, at: Date.now() });
            socket.write(JSON.stringify({ id: req.id, result: { ok: true } }) + '\n');
          } else if (req.method === 'pane.read') {
            socket.write(JSON.stringify({
              id: req.id,
              result: { read: { text: 'Checked https://x.com/FDoctor00 in scrollback', revision: 7 } },
            }) + '\n');
          }
          idx = buf.indexOf('\n');
        }
      });
    });
    await new Promise<void>((resolve) => server.listen(socketPath, resolve));
    try {
      const bridge = new HerdrBridge({
        socketPath,
        enterSettleDelayMs: 50,
        onOutput: () => {},
        onExit: () => {},
      });
      const sessions = await bridge.refresh();
      const session = sessions[0]!;

      // Unattached writeViewer must reject instead of silently swallowing bytes.
      await assert.rejects(
        () => bridge.writeViewer(session, 99, 1, Buffer.from('hi\r', 'utf8')),
        /not attached/i,
      );

      // pasteAndSubmit must wait >= ~40ms between text and Enter.
      await bridge.write(session, pasteAndSubmit('first prompt'), 'agent-chat');
      assert.equal(sendTimestamps.length, 2);
      assert.deepEqual(sendTimestamps[0]!.params, { pane_id: 'w1:p1', text: 'first prompt' });
      assert.deepEqual(sendTimestamps[1]!.params, { pane_id: 'w1:p1', keys: ['enter'] });
      const gapMs = sendTimestamps[1]!.at - sendTimestamps[0]!.at;
      assert.equal(gapMs >= 35, true, `expected >=35ms settle gap between text and enter, got ${gapMs}ms`);

      // readRecentText returns recent scrollback text for Cmd+Shift+P corpus search.
      const recent = await bridge.readRecentText(session, 300, 12_000);
      assert.equal(recent?.includes('x.com/FDoctor00'), true);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
