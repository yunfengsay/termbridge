import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, it } from 'node:test';
import {
  AgyHookStateStore,
  buildAgyLifecycleHookScript,
  installAgyLifecycleHook,
} from './agyHookState.js';

describe('AgyHookStateStore and lifecycle hook integration', () => {
  it('installs the termbridge hook idempotently while preserving existing herdr hooks', () => {
    const root = mkdtempSync(join(tmpdir(), 'tb-agy-hook-install-'));
    try {
      const geminiDir = join(root, '.gemini', 'config');
      const hooksJson = join(geminiDir, 'hooks.json');
      const scriptPath = join(root, '.termbridge', 'hooks', 'agy-lifecycle.py');
      const stateDir = join(root, '.termbridge', 'agent-hooks');
      mkdirSync(geminiDir, { recursive: true });
      const herdrEntry = {
        PreInvocation: [{ type: 'command', command: "bash '/tmp/herdr.sh' session", timeout: 10 }],
      };
      writeFileSync(hooksJson, JSON.stringify({ herdr: herdrEntry }, null, 2));

      const first = installAgyLifecycleHook({
        homeDir: root,
        geminiConfigDir: geminiDir,
        hooksJsonPath: hooksJson,
        hookScriptPath: scriptPath,
        stateDir,
      });
      assert.equal(first.installed, true);
      assert.equal(first.changed, true);
      assert.equal(existsSync(scriptPath), true);

      const parsed = JSON.parse(readFileSync(hooksJson, 'utf8')) as Record<string, unknown>;
      assert.deepEqual(parsed.herdr, herdrEntry, 'existing herdr hook must remain untouched');
      assert.ok(parsed.termbridge && typeof parsed.termbridge === 'object');
      const tb = parsed.termbridge as Record<string, unknown>;
      assert.ok(Array.isArray(tb.SessionStart));
      assert.ok(Array.isArray(tb.PreInvocation));
      assert.ok(Array.isArray(tb.PreToolUse));
      assert.ok(Array.isArray(tb.PostToolUse));
      assert.ok(Array.isArray(tb.Stop));

      const second = installAgyLifecycleHook({
        homeDir: root,
        geminiConfigDir: geminiDir,
        hooksJsonPath: hooksJson,
        hookScriptPath: scriptPath,
        stateDir,
      });
      assert.equal(second.installed, true);
      assert.equal(second.changed, false, 'second install must be a clean no-op');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it('refuses to overwrite corrupt hooks.json and skips when ~/.gemini/config is absent', () => {
    const root = mkdtempSync(join(tmpdir(), 'tb-agy-hook-guard-'));
    try {
      const missingDir = join(root, '.gemini', 'config');
      const skipped = installAgyLifecycleHook({ homeDir: root, geminiConfigDir: missingDir });
      assert.equal(skipped.installed, false);
      assert.equal(skipped.reason, 'gemini_config_missing');
      assert.equal(existsSync(missingDir), false);

      mkdirSync(missingDir, { recursive: true });
      const hooksJson = join(missingDir, 'hooks.json');
      writeFileSync(hooksJson, '{broken-json');
      const invalid = installAgyLifecycleHook({
        homeDir: root,
        geminiConfigDir: missingDir,
        hooksJsonPath: hooksJson,
      });
      assert.equal(invalid.installed, false);
      assert.equal(invalid.reason, 'invalid_hooks_json');
      assert.equal(readFileSync(hooksJson, 'utf8'), '{broken-json');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it('executes the real Python hook script across PreInvocation, ask_question, background Stop, and final Stop', () => {
    const root = mkdtempSync(join(tmpdir(), 'tb-agy-hook-exec-'));
    try {
      const scriptPath = join(root, 'agy-lifecycle.py');
      const stateDir = join(root, 'agent-hooks');
      writeFileSync(scriptPath, buildAgyLifecycleHookScript(stateDir), { mode: 0o755 });

      const runHook = (payload: Record<string, unknown>, paneId = 'w36:p3') => {
        const stdout = execFileSync('python3', [scriptPath], {
          input: JSON.stringify(payload),
          env: { ...process.env, HERDR_PANE_ID: paneId, TB_AGY_HOOK_STATE_DIR: stateDir },
          encoding: 'utf8',
        });
        assert.deepEqual(JSON.parse(stdout), {});
      };

      const store = new AgyHookStateStore({ stateDir });
      const convId = '07c5ca74-f4f8-457d-a21c-eb80741f4503';

      // 1. Turn begins -> working
      runHook({
        hookEventName: 'PreInvocation',
        conversationId: convId,
        cwd: '/tmp/project',
        lastUserInput: 'SECRET PROMPT MUST NOT BE PERSISTED',
      });
      const working = store.resolve({ conversationId: convId, paneId: 'w36:p3' });
      assert.equal(working?.state, 'working');
      assert.equal(working?.paneId, 'w36:p3');
      assert.equal(working?.agentPid, process.pid);
      // Verify prompt secret was never persisted to disk
      const rawDisk = readFileSync(join(stateDir, `conv-${convId}.json`), 'utf8');
      assert.equal(rawDisk.includes('SECRET PROMPT'), false);

      // 2. ask_question -> blocked(question)
      runHook({
        hookEventName: 'PreToolUse',
        conversationId: convId,
        toolCall: { id: 't1', name: 'ask_question', args: { questions: [{ question: 'Pick one' }] } },
      });
      const blocked = store.resolve({ conversationId: convId });
      assert.equal(blocked?.state, 'blocked');
      assert.equal(blocked?.statusKind, 'question');

      // 3. PostToolUse(ask_question) -> working
      runHook({
        hookEventName: 'PostToolUse',
        conversationId: convId,
        toolCall: { id: 't1', name: 'ask_question', args: {} },
      });
      assert.equal(store.resolve({ conversationId: convId })?.state, 'working');

      // 4. Stop with fullyIdle=false (background command / subagent still running) -> remains working!
      runHook({
        hookEventName: 'Stop',
        conversationId: convId,
        terminationReason: 'NO_TOOL_CALL',
        fullyIdle: false,
      });
      const bgWorking = store.resolve({ conversationId: convId });
      assert.equal(bgWorking?.state, 'working');
      assert.equal(bgWorking?.fullyIdle, false);

      // 5. Subagent in the SAME Herdr pane stops with fullyIdle=true -> must NOT clobber parent conversation!
      runHook({
        hookEventName: 'Stop',
        conversationId: 'subagent-9999-aaaa',
        terminationReason: 'NO_TOOL_CALL',
        fullyIdle: true,
      });
      assert.equal(store.resolve({ conversationId: convId, paneId: 'w36:p3' })?.state, 'working');

      // 6. Parent finishes with fullyIdle=true -> done
      runHook({
        hookEventName: 'Stop',
        conversationId: convId,
        terminationReason: 'NO_TOOL_CALL',
        fullyIdle: true,
      });
      assert.equal(store.resolve({ conversationId: convId })?.state, 'done');

      // 7. User cancel -> idle
      runHook({
        hookEventName: 'Stop',
        conversationId: convId,
        terminationReason: 'USER_CANCELED',
        fullyIdle: false,
      });
      assert.equal(store.resolve({ conversationId: convId })?.state, 'idle');

      // 8. Error -> error
      runHook({
        hookEventName: 'Stop',
        conversationId: convId,
        terminationReason: 'ERROR',
        fullyIdle: true,
      });
      assert.equal(store.resolve({ conversationId: convId })?.state, 'error');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it('prunes records whose agentPid is no longer alive', () => {
    const root = mkdtempSync(join(tmpdir(), 'tb-agy-hook-dead-'));
    try {
      const stateDir = join(root, 'agent-hooks');
      mkdirSync(stateDir, { recursive: true });
      const file = join(stateDir, 'conv-dead-1.json');
      writeFileSync(file, JSON.stringify({
        version: 1,
        agent: 'agy',
        conversationId: 'dead-1',
        paneId: 'w9:p1',
        agentPid: 999_999,
        event: 'PreInvocation',
        state: 'working',
        updatedAt: Date.now(),
      }));

      const store = new AgyHookStateStore({
        stateDir,
        isPidAlive: (pid) => pid === 42,
      });
      assert.equal(store.resolve({ conversationId: 'dead-1', paneId: 'w9:p1' }), undefined);
      assert.equal(existsSync(file), false, 'dead PID state file should be pruned');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it('tracks live subagent work on the same pane and lets parent fullyIdle Stop supersede older subagents', () => {
    const store = new AgyHookStateStore({ isPidAlive: () => true });
    const records = [
      {
        version: 1 as const, agent: 'agy' as const, conversationId: 'sub-1', paneId: 'w36:pC',
        agentPid: 30884, event: 'PreInvocation', state: 'working' as const, updatedAt: 100_000,
      },
    ];
    // Parent started before hook install (no parent record yet), but child subagent is actively working in w36:pC
    assert.equal(store.resolve({ conversationId: 'parent-1', paneId: 'w36:pC' }, records)?.state, 'working');

    // Once parent finishes with fullyIdle=true at a newer timestamp, older subagent working records are superseded
    const afterParentDone = [
      ...records,
      {
        version: 1 as const, agent: 'agy' as const, conversationId: 'parent-1', paneId: 'w36:pC',
        agentPid: 30884, event: 'Stop', state: 'done' as const, fullyIdle: true, updatedAt: 105_000,
      },
    ];
    assert.equal(store.resolve({ conversationId: 'parent-1', paneId: 'w36:pC' }, afterParentDone)?.state, 'done');
  });
});
