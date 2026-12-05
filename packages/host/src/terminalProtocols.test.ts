import assert from 'node:assert/strict';
import test from 'node:test';
import { parseOsc7Directory, TerminalProtocolTracker } from './terminalProtocols.js';

const b64 = (text: string) => Buffer.from(text, 'utf8').toString('base64');

test('OSC 7501 capability query replies with matching terminator and strips sequence from viewer bytes', () => {
  const replies: string[] = [];
  const tracker = new TerminalProtocolTracker('/Users/demo/project', {
    onQueryReply: (reply) => replies.push(reply),
  });

  const out1 = tracker.feed(Buffer.from('hello \x1b]7501;?\x1b\\world', 'utf8'));
  assert.equal(out1.toString('utf8'), 'hello world');
  assert.deepEqual(replies, ['\x1b]7501;?\x1b\\']);

  const out2 = tracker.feed(Buffer.from('\x1b]7501;?\x07ok', 'utf8'));
  assert.equal(out2.toString('utf8'), 'ok');
  assert.deepEqual(replies, ['\x1b]7501;?\x1b\\', '\x1b]7501;?\x07']);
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
