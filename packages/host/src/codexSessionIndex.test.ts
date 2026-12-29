import assert from 'node:assert/strict';
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, it } from 'node:test';
import {
  CodexSessionIndex,
  codexThreadNamesMatch,
  extractCodexThreadName,
  extractCodexThreadNameCandidates,
} from './codexSessionIndex.js';

const UUID_GLASS = '01a268e2-cccd-7f91-8704-b9be3793563e';
const UUID_CLEANUP = '01a1feec-413f-79b2-8b4b-f1bb95372ebd';
const UUID_CINE = '01a268d8-b147-7702-a51f-163b3f7201c6';
const UUID_DUP_1 = '01a268f1-1111-7000-8000-000000000001';
const UUID_DUP_2 = '01a268f2-2222-7000-8000-000000000002';

async function writeRollout(home: string, day: string, id: string, cwd: string): Promise<void> {
  const dir = join(home, '.codex', 'sessions', ...day.split('/'));
  await mkdir(dir, { recursive: true });
  await writeFile(
    join(dir, `rollout-2026-12-11T22-13-43-${id}.jsonl`),
    `${JSON.stringify({ type: 'session_meta', payload: { id, session_id: id, cwd } })}\n`,
  );
}

describe('extractCodexThreadName', () => {
  it('extracts thread_name from standard and spinner-prefixed Codex terminal titles', () => {
    assert.equal(extractCodexThreadName('Review macOS 玻璃体验 | canvas-three-gpu'), 'Review macOS 玻璃体验');
    assert.equal(extractCodexThreadName('⠦ Review macOS 玻璃体验 | canvas-three-gpu'), 'Review macOS 玻璃体验');
    assert.equal(extractCodexThreadName('A | B | repo'), 'A | B');
    assert.deepEqual(
      extractCodexThreadNameCandidates('[ ! ] Action Required | 审查 CineForge 核心代码 | yunfeng'),
      ['[ ! ] Action Required | 审查 CineForge 核心代码', '审查 CineForge 核心代码'],
    );
  });

  it('returns undefined for empty, generic, or shell-path titles', () => {
    assert.equal(extractCodexThreadName(undefined), undefined);
    assert.equal(extractCodexThreadName('codex'), undefined);
    assert.equal(extractCodexThreadName('zsh'), undefined);
    assert.equal(extractCodexThreadName('~/code/app'), undefined);
    assert.equal(extractCodexThreadName('/Users/me/code'), undefined);
    assert.equal(extractCodexThreadName('yunfeng@host:~/code'), undefined);
  });
});

describe('CodexSessionIndex', () => {
  it('resolves unique title + cwd verified rollouts and detects daemon-hijacked hook contradictions', async () => {
    const home = await mkdtemp(join(tmpdir(), 'tb-codex-index-'));
    try {
      const repoA = join(home, 'code', 'canvas-three-gpu');
      const repoB = join(home, 'code', 'other');
      await mkdir(repoA, { recursive: true });
      await mkdir(repoB, { recursive: true });

      await writeRollout(home, '2026/12/11', UUID_GLASS, repoA);
      await writeRollout(home, '2026/11/21', UUID_CLEANUP, repoA);
      await writeRollout(home, '2026/12/11', UUID_CINE, home);
      await writeRollout(home, '2026/12/11', UUID_DUP_1, repoA);
      await writeRollout(home, '2026/12/11', UUID_DUP_2, repoA);

      await writeFile(join(home, '.codex', 'session_index.jsonl'), [
        JSON.stringify({ id: UUID_CLEANUP, thread_name: '清理磁盘', updated_at: '2026-11-21T16:24:40Z' }),
        JSON.stringify({ id: UUID_CINE, thread_name: '审查 CineForge 核心代码', updated_at: '2026-12-12T06:04:11Z' }),
        JSON.stringify({ id: UUID_GLASS, thread_name: 'Old Name', updated_at: '2026-12-12T06:14:00Z' }),
        JSON.stringify({ id: UUID_GLASS, thread_name: 'Review macOS 玻璃体验', updated_at: '2026-12-12T06:14:40Z' }),
        JSON.stringify({ id: UUID_DUP_1, thread_name: '继续处理', updated_at: '2026-12-12T06:20:00Z' }),
        JSON.stringify({ id: UUID_DUP_2, thread_name: '继续处理', updated_at: '2026-12-12T06:21:00Z' }),
      ].join('\n') + '\n');

      const index = new CodexSessionIndex(home);

      assert.equal(
        await index.resolveUniqueByTitle({ terminalTitle: 'Review macOS 玻璃体验 | canvas-three-gpu', cwd: repoA }),
        UUID_GLASS,
      );
      assert.equal(
        await index.resolveUniqueByTitle({ terminalTitle: '审查 CineForge 核心代码 | home', cwd: home }),
        UUID_CINE,
      );
      assert.equal(
        await index.resolveUniqueByTitle({ terminalTitle: '[ ! ] Action Required | 审查 CineForge 核心代码 | home', cwd: home }),
        UUID_CINE,
      );
      assert.equal(
        await index.contradictsPaneTitle(UUID_CINE, '[ ! ] Action Required | 审查 CineForge 核心代码 | home'),
        false,
      );

      assert.equal(
        await index.resolveUniqueByTitle({ terminalTitle: 'Review macOS 玻璃体验 | other', cwd: repoB }),
        undefined,
      );

      assert.equal(
        await index.resolveUniqueByTitle({ terminalTitle: '继续处理 | canvas-three-gpu', cwd: repoA }),
        undefined,
      );
      assert.equal(
        await index.resolveUniqueByTitle({
          terminalTitle: '继续处理 | canvas-three-gpu',
          cwd: repoA,
          excludeIds: new Set([UUID_DUP_1]),
        }),
        UUID_DUP_2,
      );

      assert.equal(await index.contradictsPaneTitle(UUID_GLASS, '清理磁盘 | canvas-three-gpu'), true);
      assert.equal(await index.contradictsPaneTitle(UUID_CLEANUP, '清理磁盘 | canvas-three-gpu'), false);
      assert.equal(await index.contradictsPaneTitle('01a26900-0000-7000-8000-000000000000', '清理磁盘 | canvas-three-gpu'), false);
    } finally {
      await rm(home, { recursive: true, force: true });
    }
  });

  it('resolves OSC-truncated long Codex titles (...) against session_index (…)', async () => {
    const home = await mkdtemp(join(tmpdir(), 'tb-codex-trunc-'));
    const UUID_REDESIGN = '01a2a6db-19a5-7a20-9cec-0dfcb9729fe3';
    const UUID_AMBIG_A = '01a2a6dc-1111-7a20-9cec-0dfcb9729fe3';
    const UUID_AMBIG_B = '01a2a6dd-2222-7a20-9cec-0dfcb9729fe3';
    try {
      const indieRepo = join(home, 'code', 'indie-portfolio');
      await mkdir(indieRepo, { recursive: true });
      await writeRollout(home, '2026/12/23', UUID_REDESIGN, indieRepo);
      await writeRollout(home, '2026/12/23', UUID_AMBIG_A, indieRepo);
      await writeRollout(home, '2026/12/23', UUID_AMBIG_B, indieRepo);

      await writeFile(join(home, '.codex', 'session_index.jsonl'), [
        JSON.stringify({
          id: UUID_REDESIGN,
          thread_name: '请立刻阅读 /Users/yunfeng/code/indie-portfolio/REDESIGN-BRIEF.md…',
          updated_at: '2026-12-24T07:03:26Z',
        }),
        JSON.stringify({
          id: UUID_AMBIG_A,
          thread_name: '请审查当前目录的全部前端路由与性能指标报告第一版…',
          updated_at: '2026-12-24T08:00:00Z',
        }),
        JSON.stringify({
          id: UUID_AMBIG_B,
          thread_name: '请审查当前目录的全部前端路由与性能指标报告第二版…',
          updated_at: '2026-12-24T09:00:00Z',
        }),
      ].join('\n') + '\n');

      assert.equal(
        codexThreadNamesMatch(
          '请立刻阅读 /Users/yunfeng/code/indie-portfolio/RED...',
          '请立刻阅读 /Users/yunfeng/code/indie-portfolio/REDESIGN-BRIEF.md…',
        ),
        true,
      );
      assert.equal(codexThreadNamesMatch('请立刻...', '请立刻阅读 /Users/yunfeng/code/indie-portfolio/REDESIGN-BRIEF.md…'), false);

      const index = new CodexSessionIndex(home);
      assert.equal(
        await index.resolveUniqueByTitle({
          terminalTitle: '请立刻阅读 /Users/yunfeng/code/indie-portfolio/RED... | indie-portfolio',
          cwd: indieRepo,
        }),
        UUID_REDESIGN,
      );
      assert.equal(
        await index.contradictsPaneTitle(
          UUID_REDESIGN,
          '请立刻阅读 /Users/yunfeng/code/indie-portfolio/RED... | indie-portfolio',
        ),
        false,
      );
      // Ambiguous truncated prefix matching two rollouts in the same cwd must still return undefined.
      assert.equal(
        await index.resolveUniqueByTitle({
          terminalTitle: '请审查当前目录的全部前端路由与性能指标... | indie-portfolio',
          cwd: indieRepo,
        }),
        undefined,
      );
    } finally {
      await rm(home, { recursive: true, force: true });
    }
  });
});
