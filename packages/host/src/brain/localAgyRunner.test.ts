import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { mkdtempSync, mkdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import {
  buildLocalAgyPrompt,
  detectLocalAgyBinary,
  normalizeLocalModelSlug,
  readMacGlobalAgentModel,
  runLocalAgyTurn,
} from './localAgyRunner.js';

function createFakeChild() {
  const child = new EventEmitter() as EventEmitter & {
    stdout: PassThrough;
    stderr: PassThrough;
    killed: boolean;
    kill(signal?: string): boolean;
  };
  child.stdout = new PassThrough();
  child.stderr = new PassThrough();
  child.killed = false;
  child.kill = () => {
    child.killed = true;
    return true;
  };
  return child;
}

test('normalizeLocalModelSlug filters auto and unsafe characters', () => {
  assert.equal(normalizeLocalModelSlug('auto'), undefined);
  assert.equal(normalizeLocalModelSlug(''), undefined);
  assert.equal(normalizeLocalModelSlug('gemini-4-neon-xhigh'), 'gemini-4-neon-xhigh');
  assert.equal(normalizeLocalModelSlug('bad model; rm -rf'), undefined);
});

test('readMacGlobalAgentModel reads saved macOS Global modelSlug', () => {
  const home = mkdtempSync(join(tmpdir(), 'tb-local-agy-home-'));
  mkdirSync(join(home, '.termbridge'), { recursive: true });
  writeFileSync(
    join(home, '.termbridge', 'global-agent-history.json'),
    JSON.stringify({ modelSlug: 'claude-sonnet-5-5-medium', messages: [] }),
  );
  assert.equal(readMacGlobalAgentModel(home), 'claude-sonnet-5-5-medium');
});

test('detectLocalAgyBinary honors explicit TB_LOCAL_AGY_BIN and returns undefined when missing', () => {
  const dir = mkdtempSync(join(tmpdir(), 'tb-local-agy-bin-'));
  const fakeBin = join(dir, 'agy');
  writeFileSync(fakeBin, '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  assert.equal(detectLocalAgyBinary({ TB_LOCAL_AGY_BIN: fakeBin }, dir), fakeBin);
  assert.equal(detectLocalAgyBinary({ TB_LOCAL_AGY_BIN: join(dir, 'missing') }, dir), undefined);
});

test('runLocalAgyTurn streams text deltas, captures conversation_id, and passes model', async () => {
  const home = mkdtempSync(join(tmpdir(), 'tb-local-agy-run-'));
  const child = createFakeChild();
  let spawnedArgs: string[] = [];
  const deltas: string[] = [];
  const steps: string[] = [];

  const promise = runLocalAgyTurn({
    prompt: buildLocalAgyPrompt({
      text: '检查会话状态',
      runtimeContext: 'herdr:w1:p1 working',
      memoryPath: join(home, '.termbridge', 'memory.md'),
      isFirstTurn: true,
    }),
    localModel: 'gemini-4-neon-high',
    binaryPath: '/fake/agy',
    home,
    onTextDelta: (delta) => deltas.push(delta),
    onToolStep: (step) => steps.push(`${step.stepType}:${step.state}`),
    spawnImpl: ((_cmd: string, args: string[]) => {
      spawnedArgs = args;
      queueMicrotask(() => {
        child.stdout.write(`${JSON.stringify({ event: 'init', conversation_id: 'conv-123', init: { model: 'gemini-4-neon-high' } })}\n`);
        child.stdout.write(`${JSON.stringify({ event: 'step_update', step_update: { step_index: 1, step_type: 'run_command', state: 'ACTIVE' } })}\n`);
        child.stdout.write(`${JSON.stringify({ event: 'step_update', step_update: { step_index: 2, step_type: 'agent_response', state: 'ACTIVE', text_delta: '一切' } })}\n`);
        child.stdout.write(`${JSON.stringify({ event: 'step_update', step_update: { step_index: 2, step_type: 'agent_response', state: 'DONE', text_delta: '正常' } })}\n`);
        child.stdout.write(`${JSON.stringify({ event: 'result', result: { conversation_id: 'conv-123', status: 'SUCCESS', response: '一切正常\n' } })}\n`);
        child.stdout.end();
        child.emit('close', 0, null);
      });
      return child;
    }) as never,
  });

  const result = await promise;
  assert.equal(result.text, '一切正常');
  assert.equal(result.conversationId, 'conv-123');
  assert.equal(result.model, 'gemini-4-neon-high');
  assert.deepEqual(deltas, ['一切', '正常']);
  assert.deepEqual(steps, ['run_command:ACTIVE']);
  assert.ok(spawnedArgs.includes('--model'));
  assert.ok(spawnedArgs.includes('gemini-4-neon-high'));
  assert.ok(spawnedArgs.some((arg) => arg.startsWith('--print=')));
});

test('runLocalAgyTurn fails loudly when local agy disconnects or exits non-zero', async () => {
  const home = mkdtempSync(join(tmpdir(), 'tb-local-agy-fail-'));
  const child = createFakeChild();

  await assert.rejects(
    runLocalAgyTurn({
      prompt: 'hi',
      binaryPath: '/fake/agy',
      home,
      spawnImpl: (() => {
        queueMicrotask(() => {
          child.stderr.write('not logged in\n');
          child.stderr.end();
          child.stdout.end();
          child.emit('close', 1, null);
        });
        return child;
      }) as never,
    }),
    /本机 Agy 已断开（not logged in）/,
  );
});
