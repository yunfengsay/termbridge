import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { BrainCoordinator, MemoryBrainStore } from '@termbridge/brain';
import { ExistingAgentDispatchTracker } from './brainDispatch.js';
import { createBrainWorkerController } from './brain/workerDispatch.js';
import { createAgentRegistry, type Config } from './config.js';
import { AgentContextIndex } from './contextIndex.js';
import { HerdrCreateUnavailableError } from './herdr.js';
import {
  createSessionHostRouter,
  deriveTaskSessionLabel,
  resolveSessionHostPreference,
  type CreatedExternalSession,
  type CreateExternalSessionOptions,
  type InteractiveSessionHostProvider,
  type SessionHostPreference,
} from './sessionHost.js';

function makeProvider(
  source: 'herdr' | 'rex',
  opts: {
    canCreate: boolean;
    failUnavailable?: boolean;
    onCreate?: (options: CreateExternalSessionOptions) => CreatedExternalSession;
  },
): InteractiveSessionHostProvider {
  return {
    source,
    available: opts.canCreate,
    canCreate: opts.canCreate,
    async createSession(options) {
      if (opts.failUnavailable) throw new HerdrCreateUnavailableError(`${source} unavailable`);
      if (opts.onCreate) return opts.onCreate(options);
      return {
        id: `${source}:new-1`,
        source,
        name: options.label,
        status: 'idle',
        revision: 1,
        cwd: options.cwd,
      };
    },
    isUnavailableError(error) {
      return error instanceof HerdrCreateUnavailableError;
    },
  };
}

test('SessionHostRouter honors preference order and falls back cleanly between Herdr, Rex, and PTY', async () => {
  assert.equal(resolveSessionHostPreference(undefined, ''), 'auto');
  assert.equal(resolveSessionHostPreference('rex', ''), 'rex');
  assert.equal(resolveSessionHostPreference('herdr', 'rex'), 'rex');
  assert.equal(resolveSessionHostPreference('herdr', 'pty'), 'pty');

  // Auto prefers Herdr when both are creatable.
  let pref: SessionHostPreference = 'auto';
  const bothRouter = createSessionHostRouter({
    providers: [
      makeProvider('herdr', { canCreate: true }),
      makeProvider('rex', { canCreate: true }),
    ],
    getPreference: () => pref,
  });
  const first = await bothRouter.createExternalSession({ label: 'Test', cwd: '/tmp' });
  assert.equal(first?.source, 'herdr');

  // Switching preference to Rex routes straight to Rex without code changes.
  pref = 'rex';
  const second = await bothRouter.createExternalSession({ label: 'Test', cwd: '/tmp' });
  assert.equal(second?.source, 'rex');

  // Preference `pty` skips all external hosts so caller falls back to built-in PTY.
  pref = 'pty';
  assert.equal(bothRouter.canCreateExternal(), false);
  assert.equal(await bothRouter.createExternalSession({ label: 'Test', cwd: '/tmp' }), null);

  // Auto automatically picks Rex when Herdr is absent/unavailable (future Rex-only workstation).
  const rexOnlyRouter = createSessionHostRouter({
    providers: [
      makeProvider('herdr', { canCreate: true, failUnavailable: true }),
      makeProvider('rex', { canCreate: true }),
    ],
    getPreference: () => 'auto',
  });
  const third = await rexOnlyRouter.createExternalSession({ label: 'Rex Task', cwd: '/tmp' });
  assert.equal(third?.source, 'rex');
});

test('deriveTaskSessionLabel builds concise titles from explicit title or task text', () => {
  assert.equal(
    deriveTaskSessionLabel({ title: '  修复代理浏览器  ', task: 'long task', agent: 'agy', cwd: '/Users/u/code/app' }),
    '修复代理浏览器',
  );
  assert.equal(
    deriveTaskSessionLabel({ task: '- 检查 iOS 首次发送被吞问题\n附加说明', agent: 'agy', cwd: '/Users/u/code/app' }),
    '检查 iOS 首次发送被吞问题',
  );
  assert.equal(
    deriveTaskSessionLabel({ task: '   ', agent: 'agy', cwd: '/Users/u/code/termbridge-oss' }),
    'agy · termbridge-oss',
  );
});

test('dispatchWorkerAgent launches interactive Herdr session instead of headless stream-json PTY', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'tb-dispatch-herdr-'));
  try {
    const config: Config = {
      shell: '/bin/zsh',
      agents: {
        agy: 'proxy && agy --dangerously-skip-permissions',
        codex: 'proxy && codex',
      },
    };
    const brain = new BrainCoordinator(new MemoryBrainStore());
    const tracker = new ExistingAgentDispatchTracker();
    const createdCalls: CreateExternalSessionOptions[] = [];
    let ptyCreated = 0;

    const sessionHost = createSessionHostRouter({
      providers: [
        makeProvider('herdr', {
          canCreate: true,
          onCreate: (options) => {
            createdCalls.push(options);
            return {
              id: 'herdr:w9:p1',
              source: 'herdr',
              name: options.label,
              status: 'idle',
              revision: 3,
              cwd: options.cwd,
            };
          },
        }),
      ],
      getPreference: () => 'auto',
    });

    const controller = createBrainWorkerController({
      getConfig: () => config,
      getAgentRegistry: () => createAgentRegistry(config),
      brain,
      brainMemory: { agentInstructions: () => '[Memory instructions]' } as never,
      agentContexts: new AgentContextIndex(join(dir, 'context.json')),
      herdr: { sessions: new Map() } as never,
      sessionHost,
      mgr: {
        sessions: new Map(),
        create: () => {
          ptyCreated += 1;
          throw new Error('PTY fallback should not run when Herdr is live');
        },
      } as never,
      getBridge: () => ({ call: async () => ({ ok: true }) }) as never,
      toolScripts: { cancel: () => undefined } as never,
      silentExecutions: { cancel: () => false } as never,
      existingAgentDispatches: tracker,
      brainResultDirectory: join(dir, 'results'),
      brainPromptDirectory: join(dir, 'prompts'),
      brainResultPaths: new Map(),
      prefillDelayMs: 50,
      resolveCwd: () => dir,
      broadcastBrainSnapshot: () => {},
    });

    const result = await controller.dispatchWorkerAgent({
      requestId: 'req-herdr-1',
      text: '排查 TestFlight 邀请问题并修复',
      requestedAgent: 'agy',
      title: 'TestFlight 排查',
      cwd: dir,
    });

    assert.equal(ptyCreated, 0);
    assert.equal(result.ok, true);
    assert.equal(result.sessionId, 'herdr:w9:p1');
    assert.equal(result.source, 'herdr');
    assert.equal(result.name, 'TestFlight 排查');
    assert.equal(createdCalls.length, 1);
    assert.equal(createdCalls[0]?.label, 'TestFlight 排查');
    assert.equal(createdCalls[0]?.cwd, dir);
    assert.match(createdCalls[0]?.shellCommand ?? '', /--prompt-interactive="\$__tb_p"/);
    assert.doesNotMatch(createdCalls[0]?.shellCommand ?? '', /stream-json/);

    // Verify prompt file exists and contains task + memory context.
    const match = createdCalls[0]?.shellCommand?.match(/cat '([^']+)'/);
    assert.ok(match?.[1]);
    assert.equal(existsSync(match[1]), true);
    assert.match(readFileSync(match[1], 'utf8'), /排查 TestFlight 邀请问题并修复/);

    // Shell boot echo bumping revision while idle must NOT falsely complete the task.
    assert.deepEqual(
      tracker.evaluate([{ id: 'herdr:w9:p1', status: 'idle', revision: 4 }]),
      [],
    );
    // Real working -> idle completes the Brain task cleanly.
    assert.deepEqual(
      tracker.evaluate([{ id: 'herdr:w9:p1', status: 'working', revision: 5 }]),
      [],
    );
    const done = tracker.evaluate([{ id: 'herdr:w9:p1', status: 'idle', revision: 6 }]);
    assert.equal(done.length, 1);
    assert.equal(done[0]?.type, 'completed');
    assert.equal(done[0]?.sessionId, 'herdr:w9:p1');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('dispatchWorkerAgent routes automatically to Rex when Herdr is offline and Rex supports create', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'tb-dispatch-rex-'));
  try {
    const config: Config = { shell: '/bin/zsh', agents: { claude: 'claude --dangerously-skip-permissions' } };
    const brain = new BrainCoordinator(new MemoryBrainStore());
    const tracker = new ExistingAgentDispatchTracker();
    const sessionHost = createSessionHostRouter({
      providers: [
        makeProvider('herdr', { canCreate: false }),
        makeProvider('rex', { canCreate: true }),
      ],
      getPreference: () => 'auto',
    });

    const controller = createBrainWorkerController({
      getConfig: () => config,
      getAgentRegistry: () => createAgentRegistry(config),
      brain,
      brainMemory: { agentInstructions: () => '' } as never,
      agentContexts: new AgentContextIndex(join(dir, 'context.json')),
      herdr: { sessions: new Map() } as never,
      sessionHost,
      mgr: { sessions: new Map(), create: () => { throw new Error('unexpected PTY'); } } as never,
      getBridge: () => ({ call: async () => ({ ok: true }) }) as never,
      toolScripts: { cancel: () => undefined } as never,
      silentExecutions: { cancel: () => false } as never,
      existingAgentDispatches: tracker,
      brainResultDirectory: join(dir, 'results'),
      brainPromptDirectory: join(dir, 'prompts'),
      brainResultPaths: new Map(),
      prefillDelayMs: 50,
      resolveCwd: () => dir,
      broadcastBrainSnapshot: () => {},
    });

    const result = await controller.dispatchWorkerAgent({
      requestId: 'req-rex-1',
      text: '优化 Rex 终端渲染',
      requestedAgent: 'claude',
    });
    assert.equal(result.ok, true);
    assert.equal(result.source, 'rex');
    assert.equal(result.sessionId, 'rex:new-1');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
