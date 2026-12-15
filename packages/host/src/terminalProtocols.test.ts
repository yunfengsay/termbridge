import assert from 'node:assert/strict';
import test from 'node:test';
import {
  computeOsc7577Mac,
  generateOsc7577Token,
  parseOsc7Directory,
  TerminalProtocolTracker,
  type Osc7577Record,
  type TerminalNotification,
} from './terminalProtocols.js';

const b64 = (text: string) => Buffer.from(text, 'utf8').toString('base64');

test('OSC 7501 capability query replies with spec 0.4 capabilities and strips sequence from viewer bytes', () => {
  const replies: string[] = [];
  const tracker = new TerminalProtocolTracker('/Users/demo/project', {
    onQueryReply: (reply) => replies.push(reply),
  });

  const out1 = tracker.feed(Buffer.from('hello \x1b]7501;?\x1b\\world', 'utf8'));
  assert.equal(out1.toString('utf8'), 'hello world');
  assert.deepEqual(replies, ['\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\']);

  const out2 = tracker.feed(Buffer.from('\x1b]7501;?\x07ok', 'utf8'));
  assert.equal(out2.toString('utf8'), 'ok');
  assert.deepEqual(replies, [
    '\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\',
    '\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x07',
  ]);
});

test('OSC 7501 parses chunk-split states, blocked kinds, progress, title/msg, and hierarchical clear', () => {
  let clock = 1_000;
  const changes: string[] = [];
  const tracker = new TerminalProtocolTracker('/tmp/repo', {
    now: () => (clock += 100),
    onStatusChange: (s) => changes.push(`${s.status}:${s.progress ?? ''}:${s.statusTitle ?? ''}`),
  });

  // Split one OSC 7501 sequence across 3 chunks
  const seq = `\x1b]7501;state=working:app=codex:progress=45:title=${b64('Running tests')}:msg=${b64('45/100 specs passed')}\x1b\\`;
  const part1 = tracker.feed(Buffer.from('A' + seq.slice(0, 12), 'utf8'));
  const part2 = tracker.feed(Buffer.from(seq.slice(12, 35), 'utf8'));
  const part3 = tracker.feed(Buffer.from(seq.slice(35) + 'B', 'utf8'));
  assert.equal(Buffer.concat([part1, part2, part3]).toString('utf8'), 'AB');

  let snap = tracker.getSnapshot();
  assert.equal(snap.status, 'working');
  assert.equal(snap.statusApp, 'codex');
  assert.equal(snap.progress, 45);
  assert.equal(snap.statusTitle, 'Running tests');
  assert.equal(snap.statusMessage, '45/100 specs passed');
  assert.equal(snap.preview, '45/100 specs passed');

  // Blocked permission on a child subtask overrides working in priority
  tracker.feed(
    Buffer.from(
      `\x1b]7501;state=blocked:id=task/migrate:kind=permission:app=claude:title=${b64('Allow pnpm db:migrate?')}:msg=${b64('Run migration on local DB')}\x07`,
      'utf8',
    ),
  );
  snap = tracker.getSnapshot();
  assert.equal(snap.status, 'waiting_approval');
  assert.equal(snap.statusKind, 'permission');
  assert.equal(snap.statusTitle, 'Allow pnpm db:migrate?');
  assert.equal(snap.preview, 'Run migration on local DB');

  // Clearing parent id `task` removes `task/migrate`, falling back to root working record
  tracker.feed(Buffer.from('\x1b]7501;state=clear:id=task\x1b\\', 'utf8'));
  snap = tracker.getSnapshot();
  assert.equal(snap.status, 'working');
  assert.equal(snap.progress, 45);

  // Done transitions record completedAt
  tracker.feed(Buffer.from(`\x1b]7501;state=done:app=codex:msg=${b64('All tests passed')}\x1b\\`, 'utf8'));
  snap = tracker.getSnapshot();
  assert.equal(snap.status, 'done');
  assert.ok(snap.completedAt && snap.completedAt > 0);
  assert.equal(snap.preview, 'All tests passed');
  assert.ok(changes.length >= 3);
});

test('OSC 7501 enforces size limits and discards malformed payloads without dropping unrelated OSCs', () => {
  const tracker = new TerminalProtocolTracker('/tmp/repo');
  const hugeMsg = b64('x'.repeat(2500)); // exceeds 2048 decoded bytes limit
  tracker.feed(Buffer.from(`\x1b]7501;state=blocked:msg=${hugeMsg}\x1b\\`, 'utf8'));
  assert.equal(tracker.getSnapshot().hasProtocolStatus, false);

  // Oversized sequence > 4096 bytes is safely discarded
  const over4k = `\x1b]7501;state=error:msg=${'A'.repeat(4200)}\x1b\\after`;
  assert.equal(tracker.feed(Buffer.from(over4k, 'utf8')).toString('utf8'), 'after');
  assert.equal(tracker.getSnapshot().hasProtocolStatus, false);

  // OSC 8 hyperlink and large OSC 52 pass through byte-for-byte intact
  const osc8 = '\x1b]8;;https://example.com\x07link\x1b]8;;\x07';
  assert.equal(tracker.feed(Buffer.from(osc8, 'utf8')).toString('utf8'), osc8);
  const osc52 = `\x1b]52;c;${'A'.repeat(4500)}\x07tail`;
  assert.equal(tracker.feed(Buffer.from(osc52, 'utf8')).toString('utf8'), osc52);
});

test('OSC 133 clears stale transient working/blocked records on prompt return and tracks exit errors', () => {
  const tracker = new TerminalProtocolTracker('/tmp/repo');
  tracker.feed(Buffer.from(`\x1b]7501;state=blocked:kind=question:title=${b64('Continue?')}\x1b\\`, 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'blocked');

  // Agent crashes / Ctrl-C returns to shell prompt (OSC 133;A) -> transient blocked cleared!
  const out = tracker.feed(Buffer.from('\x1b]133;A\x07$ ', 'utf8'));
  assert.equal(out.toString('utf8'), '\x1b]133;A\x07$ ');
  assert.equal(tracker.getSnapshot().status, 'idle');

  // Plain shell command starts (133;C) and exits non-zero (133;D;1)
  tracker.feed(Buffer.from('\x1b]133;C\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'working');
  tracker.feed(Buffer.from('\x1b]133;D;1\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'error');
});

test('OSC 7 updates live cwd and workspace while preserving sequence for viewers', () => {
  const cwds: string[] = [];
  const tracker = new TerminalProtocolTracker('/Users/demo/old', {
    onCwdChange: (cwd) => cwds.push(cwd),
  });
  const seq = '\x1b]7;file://Mac.local/Users/demo/code/my%20project/\x07';
  const out = tracker.feed(Buffer.from(seq, 'utf8'));
  assert.equal(out.toString('utf8'), seq);
  assert.deepEqual(cwds, ['/Users/demo/code/my project']);
  assert.equal(tracker.getSnapshot().cwd, '/Users/demo/code/my project');
  assert.equal(tracker.getSnapshot().workspace, 'my project');
  assert.equal(parseOsc7Directory('https://evil.example/path'), undefined);
});

test('OSC 7501 inherits app from ancestor records and clears on RIS full reset', () => {
  const tracker = new TerminalProtocolTracker('/tmp/repo');
  tracker.feed(Buffer.from(`\x1b]7501;state=working:app=deploy:msg=${b64('Deploying')}\x1b\\`, 'utf8'));
  tracker.feed(Buffer.from(`\x1b]7501;state=blocked:id=eu-west:kind=permission:title=${b64('EU West')}:msg=${b64('Approve?')}\x1b\\`, 'utf8'));

  let snap = tracker.getSnapshot();
  assert.equal(snap.status, 'waiting_approval');
  assert.equal(snap.statusApp, 'deploy');

  // RIS (`ESC c`) resets OSC 7501 records per spec
  const out = tracker.feed(Buffer.from('\x1bc', 'utf8'));
  assert.equal(out.toString('utf8'), '\x1bc');
  snap = tracker.getSnapshot();
  assert.equal(snap.hasProtocolStatus, false);
  assert.equal(snap.statusApp, undefined);
});

test('OSC 7577 validates official Superlogical test vectors, rejects spoofed/stale/unsupported reports, and survives RIS', () => {
  const token = 'dummy-token-replace-me';
  let nowMs = 1795543205 * 1_000; // within 60s of official vector time=1795543200
  const updates: Array<readonly Osc7577Record[]> = [];
  const tracker = new TerminalProtocolTracker('/tmp/start', {
    osc7577Token: token,
    now: () => nowMs,
    onResumeChange: (records) => updates.push(records),
  });

  // Official vector 1: Neovim resume report
  const nvimSeq = '\x1b]7577;pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\x1b\\';
  assert.equal(tracker.feed(Buffer.from(`A${nvimSeq}B`, 'utf8')).toString('utf8'), 'AB');
  assert.equal(tracker.getResumeRecords().length, 1);
  assert.deepEqual(tracker.getResumeRecords()[0]?.argv, [
    'nvim',
    '-S',
    '/home/user/.local/state/nvim/sessions/8f2c1d.vim',
  ]);
  assert.equal(tracker.getSnapshot().resumeProgram, 'nvim');
  assert.equal(tracker.getSnapshot().statusApp, 'nvim');

  // Bad MAC must be silently ignored and MUST NOT disturb existing records
  const spoofed = '\x1b]7577;pid=74877:time=1795543205:clear=1:mac=' + '0'.repeat(64) + '\x1b\\';
  assert.equal(tracker.feed(Buffer.from(spoofed, 'utf8')).toString('utf8'), '');
  assert.equal(tracker.getResumeRecords().length, 1);

  // RIS (`ESC c`) and OSC 133 MUST NOT clear OSC 7577 records per spec
  tracker.feed(Buffer.from('\x1bc\x1b]133;A\x07', 'utf8'));
  assert.equal(tracker.getResumeRecords().length, 1);

  // Official vector 2: Neovim clear report
  const clearSeq = '\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\';
  tracker.feed(Buffer.from(clearSeq, 'utf8'));
  assert.equal(tracker.getResumeRecords().length, 0);

  // Official vector 3: lazygit with cwd
  const lazygitSeq = '\x1b]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\x1b\\';
  tracker.feed(Buffer.from(lazygitSeq, 'utf8'));
  assert.equal(tracker.getResumeRecords().length, 1);
  assert.deepEqual(tracker.getResumeRecords()[0]?.argv, ['lazygit']);
  assert.equal(tracker.getResumeRecords()[0]?.cwd, '/home/user/src/project');
  assert.equal(tracker.getSnapshot().cwd, '/home/user/src/project');

  // Post-MAC rejection (`need=futurekey`) removes the owner's previous record per spec
  const body = 'pid=74877:time=1795543205:need=futurekey:argv=bGF6eWdpdA==';
  const mac = computeOsc7577Mac(body, token);
  tracker.feed(Buffer.from(`\x1b]7577;${body}:mac=${mac}\x1b\\`, 'utf8'));
  assert.equal(tracker.getResumeRecords().length, 0);
  assert.ok(updates.length >= 4);

  // Stale timestamp (>60s away) is ignored
  nowMs = (1795543200 + 120) * 1_000;
  tracker.feed(Buffer.from(lazygitSeq, 'utf8'));
  assert.equal(tracker.getResumeRecords().length, 0);

  // Generated tokens meet spec length & charset (22..64 of [A-Za-z0-9_-])
  const generated = generateOsc7577Token();
  assert.match(generated, /^[A-Za-z0-9_-]{22,64}$/);
});

test('OSC 9;4 maps progress until OSC 7501 takes over, and OSC 9 / 777 / 633 / 0-2 work in priority order', () => {
  const notifications: TerminalNotification[] = [];
  const tracker = new TerminalProtocolTracker('/tmp/repo', {
    onNotification: (n) => notifications.push(n),
  });

  // OSC 9;4 progress bar (normal, paused, error, clear)
  const p1 = '\x1b]9;4;1;42\x07';
  assert.equal(tracker.feed(Buffer.from(p1, 'utf8')).toString('utf8'), p1);
  assert.equal(tracker.getSnapshot().status, 'working');
  assert.equal(tracker.getSnapshot().progress, 42);

  tracker.feed(Buffer.from('\x1b]9;4;4;60\x1b\\', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'blocked');
  assert.equal(tracker.getSnapshot().progress, 60);

  tracker.feed(Buffer.from('\x1b]9;4;2\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'error');

  // Once OSC 7501 arrives, OSC 9;4 stops overwriting until full reset (RIS)
  tracker.feed(Buffer.from(`\x1b]7501;state=blocked:kind=permission:app=claude:msg=${b64('Allow tool?')}\x1b\\`, 'utf8'));
  tracker.feed(Buffer.from('\x1b]9;4;1;99\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'waiting_approval');
  assert.equal(tracker.getSnapshot().progress, undefined);
  assert.equal(tracker.getSnapshot().preview, 'Allow tool?');

  // RIS re-enables OSC 9;4 mapping
  tracker.feed(Buffer.from('\x1bc\x1b]9;4;3\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().status, 'working');

  // OSC 777 & OSC 9 notifications + OSC 633 shell integration + OSC 2 title
  tracker.feed(Buffer.from('\x1b]633;P;Cwd=/Users/demo/workspace/\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().cwd, '/Users/demo/workspace');
  tracker.feed(Buffer.from('\x1b]2;Claude Code · Fix tests\x07', 'utf8'));
  assert.equal(tracker.getSnapshot().terminalTitle, 'Claude Code · Fix tests');
  tracker.feed(Buffer.from('\x1b]777;notify;Build Ready;All 12 packages compiled\x07', 'utf8'));
  assert.equal(notifications.length, 1);
  assert.equal(tracker.getSnapshot().statusTitle, 'Build Ready');
  assert.equal(tracker.getSnapshot().preview, 'All 12 packages compiled');
  tracker.feed(Buffer.from('\x1b]9;Tests finished\x07', 'utf8'));
  assert.equal(notifications.length, 2);
  assert.equal(tracker.getSnapshot().preview, 'Tests finished');
});
