import assert from 'node:assert/strict';
import test from 'node:test';
import {
  createAgentRegistry,
  resolveAgent,
  resolveAgentShellCommand,
  resolveBrainAgent,
  resolveInteractiveAgentPromptCommand,
  type Config,
} from './config.js';
import { createAgyStreamState, finalizeAgyStreamResult, formatAgyStreamLine } from './brain/agyStream.js';

test('coding agents unset the Brain API key after interactive shell startup', () => {
  const zsh: Config = {
    shell: '/bin/zsh',
    agents: {
      codex: 'proxy && codex',
      agy: 'proxy && agy --dangerously-skip-permissions',
    },
  };
  assert.equal(resolveAgent(zsh, 'codex')?.args[0], '-lic', 'Load the same login and interactive startup files as a local terminal');
  assert.equal(resolveAgent(zsh, 'codex')?.args[1], 'unset DASHSCOPE_API_KEY; proxy && codex');
  assert.equal(resolveAgent(zsh, 'agy')?.args[1], 'unset DASHSCOPE_API_KEY; proxy && agy --dangerously-skip-permissions');

  const fish: Config = { shell: '/opt/homebrew/bin/fish', agents: { claude: 'claude' } };
  assert.equal(resolveAgent(fish, 'claude')?.args[1], 'set -e DASHSCOPE_API_KEY; claude');
});

test('plain shell sessions remain user-owned and are not command-wrapped', () => {
  const config: Config = { shell: '/bin/zsh', agents: {} };
  assert.deepEqual(resolveAgent(config, 'shell'), { command: '/bin/zsh', args: ['-l', '-i'] });
  assert.deepEqual(resolveAgentShellCommand(config, 'shell'), { label: 'shell' });
});

test('resolveAgentShellCommand prepares scrubbed interactive Herdr launch commands', () => {
  const zsh: Config = { shell: '/bin/zsh', agents: { agy: 'proxy && agy --dangerously-skip-permissions' } };
  assert.deepEqual(resolveAgentShellCommand(zsh, 'agy'), {
    label: 'agy',
    shellCommand: 'unset DASHSCOPE_API_KEY; proxy && agy --dangerously-skip-permissions',
  });
  assert.equal(resolveAgentShellCommand(zsh, 'missing'), null);

  const fish: Config = { shell: '/opt/homebrew/bin/fish', agents: { claude: 'claude' } };
  assert.deepEqual(resolveAgentShellCommand(fish, 'claude'), {
    label: 'claude',
    shellCommand: 'set -e DASHSCOPE_API_KEY; claude',
  });
});

test('Brain launches coding agents in one-shot mode and records their final reply', () => {
  const config: Config = {
    shell: '/bin/zsh',
    agents: { codex: 'proxy && codex', claude: 'proxy && claude --dangerously-skip-permissions' },
  };
  const codex = resolveBrainAgent(config, 'codex', 'Fix it', '/tmp/result.md');
  assert.match(codex?.args[1] ?? '', /codex exec --skip-git-repo-check .*--output-last-message/);
  assert.deepEqual(codex?.env, { TB_BRAIN_PROMPT: 'Fix it', TB_BRAIN_RESULT: '/tmp/result.md' });
  assert.match(resolveBrainAgent(config, 'claude', 'Review it', '/tmp/claude.md')?.args[1] ?? '', /claude .* -p .*tee/);
  assert.equal(resolveBrainAgent(config, 'other', 'Do it', '/tmp/other.md'), null);
});

test('formatAgyStreamLine streams tool steps and text deltas and preserves final response', () => {
  const state = createAgyStreamState();
  const initOut = formatAgyStreamLine(
    JSON.stringify({ event: 'init', init: { model: 'Gemini 4', cwd: '/tmp/repo' } }),
    state,
  );
  assert.match(initOut, /Gemini 4/);
  const toolActive = formatAgyStreamLine(
    JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'ACTIVE', step_type: 'search_web' } }),
    state,
  );
  assert.match(toolActive, /▶ search_web/);
  const delta = formatAgyStreamLine(
    JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'ACTIVE', step_type: 'agent_response', text_delta: '选题一' } }),
    state,
  );
  assert.equal(delta, '选题一');
  const resOut = formatAgyStreamLine(
    JSON.stringify({ event: 'result', result: { status: 'SUCCESS', response: '选题一：完整方案', duration_seconds: 3.4 } }),
    state,
  );
  assert.match(resOut, /已完成 \(3\.4s\)/);
  assert.equal(finalizeAgyStreamResult(state), '选题一：完整方案');

  // Missing model must not print misleading "模型: agy", and generic `tool` steps suppress noisy ACTIVE ticks.
  const cleanState = createAgyStreamState();
  const bareInit = formatAgyStreamLine(
    JSON.stringify({ event: 'init', init: { model: 'agy', cwd: '/Users/u' } }),
    cleanState,
  );
  assert.doesNotMatch(bareInit, /模型:/);
  assert.match(bareInit, /\/Users\/u/);
  assert.equal(
    formatAgyStreamLine(JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'ACTIVE', step_type: 'tool' } }), cleanState),
    '',
  );
  const genericDone = formatAgyStreamLine(
    JSON.stringify({ event: 'step_update', step_update: { step_index: 1, state: 'DONE', step_type: 'tool', duration_seconds: 2.5 } }),
    cleanState,
  );
  assert.match(genericDone, /已完成第 1 步工具调用 \(2\.5s\)/);
  const namedActive = formatAgyStreamLine(
    JSON.stringify({ event: 'step_update', step_update: { step_index: 2, state: 'ACTIVE', step_type: 'tool', tool_name: 'read_file', path: 'src/app.ts' } }),
    cleanState,
  );
  assert.match(namedActive, /read_file · src\/app\.ts/);
});

test('resolveInteractiveAgentPromptCommand builds native interactive prompt launch lines for agy, codex, and claude', () => {
  const zsh: Config = {
    shell: '/bin/zsh',
    agents: {
      agy: 'proxy && agy --dangerously-skip-permissions',
      codex: 'proxy && codex --dangerously-bypass-approvals-and-sandbox',
      claude: 'proxy && claude --dangerously-skip-permissions',
      custom: 'my-agent',
    },
  };
  const agy = resolveInteractiveAgentPromptCommand(zsh, 'agy', "/tmp/p'1.txt");
  assert.equal(agy?.usesInitialPromptFlag, true);
  assert.match(agy?.shellCommand ?? '', /^unset DASHSCOPE_API_KEY; __tb_p="\$\(cat '\/tmp\/p'\\''1\.txt'\)"; rm -f '\/tmp\/p'\\''1\.txt'; proxy && agy --dangerously-skip-permissions --prompt-interactive="\$__tb_p"$/);

  const codex = resolveInteractiveAgentPromptCommand(zsh, 'codex', '/tmp/p.txt');
  assert.equal(codex?.usesInitialPromptFlag, true);
  assert.match(codex?.shellCommand ?? '', /codex --dangerously-bypass-approvals-and-sandbox -- "\$__tb_p"$/);

  const claude = resolveInteractiveAgentPromptCommand(zsh, 'claude', '/tmp/p.txt');
  assert.equal(claude?.usesInitialPromptFlag, true);
  assert.match(claude?.shellCommand ?? '', /claude --dangerously-skip-permissions -- "\$__tb_p"$/);

  const custom = resolveInteractiveAgentPromptCommand(zsh, 'custom', '/tmp/p.txt');
  assert.equal(custom?.usesInitialPromptFlag, false);
  assert.equal(custom?.shellCommand, 'unset DASHSCOPE_API_KEY; my-agent');

  const fish: Config = { shell: '/opt/homebrew/bin/fish', agents: { agy: 'agy' } };
  const fishAgy = resolveInteractiveAgentPromptCommand(fish, 'agy', '/tmp/p.txt');
  assert.match(fishAgy?.shellCommand ?? '', /^set -e DASHSCOPE_API_KEY; set __tb_p \(cat '\/tmp\/p\.txt' \| string collect\); rm -f '\/tmp\/p\.txt'; agy --prompt-interactive="\$__tb_p"$/);
});

test('Agent Registry exposes routing metadata without leaking commands', () => {
  const registry = createAgentRegistry({
    shell: '/bin/zsh',
    agents: { codex: 'proxy && codex', research: 'research-agent --serve' },
    agentProfiles: {
      research: {
        name: 'Research',
        purpose: 'Investigate technical and market questions.',
        capabilities: ['research', 'browser'],
      },
    },
  });
  assert.deepEqual(registry.ids(), ['codex', 'research']);
  assert.equal(registry.get('research')?.purpose, 'Investigate technical and market questions.');
  assert.doesNotMatch(JSON.stringify(registry.list()), /research-agent|proxy/);
});
