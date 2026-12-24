import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { ProjectStore, type ProjectSessionSummaryInput } from './projects.js';
import {
  createGlobalBrainToolHandler,
  createGlobalBrainToolView,
  finishVoiceToolProgress,
  startVoiceToolProgress,
  type ControlToolEnvironment,
} from './voiceTools.js';
import { summarizeForkToolCalls } from './brain/toolHistorySummary.js';

function createFixture() {
  const root = mkdtempSync(join(tmpdir(), 'termbridge-projects-'));
  const home = join(root, 'home');
  const projectsRoot = join(home, 'code');
  const storePath = join(home, '.termbridge', 'projects.json');
  mkdirSync(join(projectsRoot, 'canvas-three-gpu'), { recursive: true });
  mkdirSync(join(projectsRoot, 'termbridge-oss'), { recursive: true });
  mkdirSync(join(projectsRoot, '.hidden-dir'), { recursive: true });
  let clock = 1_700_000_000_000;
  const store = new ProjectStore({
    path: storePath,
    projectsRoot,
    home,
    now: () => clock,
  });
  return {
    root,
    home,
    projectsRoot,
    storePath,
    store,
    advance(ms: number) {
      clock += ms;
      return clock;
    },
    cleanup() {
      rmSync(root, { recursive: true, force: true });
    },
  };
}

test('ProjectStore stays absent on disk until first write and persists CRUD atomically', () => {
  const fx = createFixture();
  try {
    assert.equal(existsSync(fx.storePath), false);
    assert.deepEqual(fx.store.list(), []);
    assert.equal(fx.store.contextSummary(), '');

    const created = fx.store.upsert({
      name: '画布重构',
      icon: 'sparkles',
      color: 'indigo',
      pinned: true,
      cwd: '~/code/canvas-three-gpu',
      notes: '核心渲染与交互',
    });
    assert.equal(created.action, 'create');
    assert.equal(created.project.pinned, true);
    assert.equal(created.project.cwd, '~/code/canvas-three-gpu');
    assert.equal(existsSync(fx.storePath), true);
    assert.equal(statSync(fx.storePath).mode & 0o777, 0o600);

    fx.advance(60_000);
    const standalone = fx.store.upsert({
      name: '个人想法',
      icon: 'unknown-icon',
      color: 'orange',
    });
    assert.equal(standalone.project.icon, 'folder');
    assert.equal(standalone.project.color, 'amber');
    assert.equal(standalone.project.cwd, undefined);

    const listed = fx.store.list();
    assert.deepEqual(listed.map((p) => p.name), ['画布重构', '个人想法']);

    // Duplicate names are rejected case-insensitively.
    assert.throws(() => fx.store.upsert({ name: '画布重构' }), /already exists/i);

    // Update name, notes, and unbind cwd.
    fx.advance(30_000);
    const updated = fx.store.upsert({
      id: created.project.id,
      name: '元画布',
      cwd: '',
      notes: '',
    });
    assert.equal(updated.action, 'update');
    assert.equal(updated.project.name, '元画布');
    assert.equal(updated.project.cwd, undefined);
    assert.equal(updated.project.notes, undefined);

    // Delete removes metadata only.
    const { deleted } = fx.store.delete(created.project.id);
    assert.equal(deleted.name, '元画布');
    assert.equal(existsSync(join(fx.projectsRoot, 'canvas-three-gpu')), true);
    assert.deepEqual(fx.store.list().map((p) => p.name), ['个人想法']);
  } finally {
    fx.cleanup();
  }
});

test('ProjectStore rejects secrets and confines directory creation to projectsRoot', () => {
  const fx = createFixture();
  try {
    assert.throws(
      () => fx.store.upsert({ name: 'SecretProj', notes: 'api_key=sk-1234567890abcdef12345' }),
      /secrets/i,
    );
    assert.throws(
      () => fx.store.upsert({ name: 'SSH', cwd: '~/.ssh' }),
      /sensitive/i,
    );
    assert.throws(
      () => fx.store.upsert({ name: 'Escape', cwd: '/etc/passwd' }),
      /inside the user home or projects root/i,
    );
    assert.throws(
      () => fx.store.upsert({ name: 'OutsideRoot', cwd: '~/new-dir', createDirectory: true }),
      /configured projects root/i,
    );
    assert.throws(
      () => fx.store.upsert({ name: 'HiddenDir', cwd: '~/code/.secret-proj', createDirectory: true }),
      /hidden/i,
    );

    const created = fx.store.upsert({
      name: '新实验项目',
      cwd: '~/code/lab-demo',
      createDirectory: true,
    });
    assert.equal(created.directoryCreated, true);
    assert.equal(existsSync(join(fx.projectsRoot, 'lab-demo')), true);
    assert.equal(fx.store.resolveExistingCwd(created.project.id), join(fx.projectsRoot, 'lab-demo'));
  } finally {
    fx.cleanup();
  }
});

test('ProjectStore matches live sessions by cwd prefix or workspace and builds bounded context summary', () => {
  const fx = createFixture();
  try {
    const canvas = fx.store.upsert({
      name: 'Canvas',
      cwd: '~/code/canvas-three-gpu',
      pinned: false,
    }).project;
    fx.advance(5_000);
    const tb = fx.store.upsert({
      name: 'TermBridge',
      workspace: 'tb-oss',
      pinned: true,
      notes: '跨端终端桥',
    }).project;

    const sessions: ProjectSessionSummaryInput[] = [
      {
        sessionId: 'herdr:w1:p1',
        name: 'Codex',
        cwd: join(fx.projectsRoot, 'canvas-three-gpu', 'apps', 'macos-host'),
        status: 'working',
        createdAt: 1_700_000_010_000,
      },
      {
        sessionId: 'herdr:w2:p2',
        name: 'Claude',
        workspace: 'TB-OSS',
        status: 'waiting_approval',
        createdAt: 1_700_000_012_000,
      },
    ];

    const list = fx.store.list(sessions);
    assert.equal(list[0].id, tb.id);
    assert.equal(list[0].attentionSessionCount, 1);
    assert.equal(list[1].id, canvas.id);
    assert.equal(list[1].activeSessionCount, 1);

    const dirs = fx.store.discoverDirectories();
    assert.ok(dirs.includes('~/code/canvas-three-gpu'));
    assert.ok(dirs.includes('~/code/termbridge-oss'));
    assert.ok(!dirs.some((d) => d.includes('.hidden-dir')));
    assert.deepEqual(fx.store.discoverWorkspaces(sessions), ['TB-OSS']);

    const summary = fx.store.contextSummary(sessions);
    assert.match(summary, /^\[Projects\]/);
    assert.match(summary, /TermBridge/);
    assert.match(summary, /attention=1/);
    assert.match(summary, /working=1/);
    assert.match(summary, /\[\/Projects\]$/);
  } finally {
    fx.cleanup();
  }
});

test('ProjectStore enforces exclusive 3-tier session assignment (sessionIds > workspace > longest cwd)', () => {
  const fx = createFixture();
  try {
    const canvas3d = fx.store.upsert({
      name: 'Canvas 3D',
      cwd: '~/code/canvas-three-gpu',
      workspace: 'Canvas 3D',
    }).project;
    const motif = fx.store.upsert({
      name: 'Motif Design',
      workspace: 'Motif Design',
    }).project;
    const cine = fx.store.upsert({
      name: 'CineForge',
      cwd: '~/code/CineForge',
      sessionIds: ['herdr:w36:p5'],
    }).project;
    const betterMe = fx.store.upsert({
      name: 'Better Me',
      sessionIds: ['herdr:w36:p7'],
    }).project;

    const sessions: ProjectSessionSummaryInput[] = [
      // Shares ~/code/canvas-three-gpu cwd, but dedicated workspace wins exclusively for Motif Design.
      {
        sessionId: 'herdr:w38:p1',
        name: 'Doc Editor',
        workspace: 'Motif Design',
        cwd: join(fx.projectsRoot, 'canvas-three-gpu'),
        status: 'working',
      },
      // Launched inside CineForge cwd, but explicitly assigned to Better Me -> Tier 1 wins!
      {
        sessionId: 'herdr:w36:p7',
        name: 'Better Me',
        workspace: 'TermBridge',
        cwd: join(fx.projectsRoot, 'CineForge'),
        status: 'idle',
      },
      // Launched in home dir, explicitly assigned to CineForge -> Tier 1 wins!
      {
        sessionId: 'herdr:w36:p5',
        name: 'CineForge',
        workspace: 'TermBridge',
        cwd: fx.home,
        status: 'idle',
      },
      // Unassigned session
      {
        sessionId: 'herdr:w36:pX',
        name: 'Scratch',
        workspace: 'TermBridge',
        cwd: fx.home,
        status: 'idle',
      },
    ];

    assert.deepEqual(fx.store.get(motif.id, sessions)?.matchedSessions.map((s) => s.sessionId), ['herdr:w38:p1']);
    assert.deepEqual(fx.store.get(canvas3d.id, sessions)?.matchedSessions.map((s) => s.sessionId), []);
    assert.deepEqual(fx.store.get(betterMe.id, sessions)?.matchedSessions.map((s) => s.sessionId), ['herdr:w36:p7']);
    assert.deepEqual(fx.store.get(cine.id, sessions)?.matchedSessions.map((s) => s.sessionId), ['herdr:w36:p5']);
    assert.deepEqual(fx.store.unassignedSessions(sessions).map((s) => s.sessionId), ['herdr:w36:pX']);

    // Reassigning herdr:w36:p5 to Better Me atomically removes it from CineForge.
    fx.store.upsert({ id: betterMe.id, addSessionIds: ['herdr:w36:p5'] }, sessions);
    assert.deepEqual(fx.store.get(betterMe.id, sessions)?.matchedSessions.map((s) => s.sessionId).sort(), ['herdr:w36:p5', 'herdr:w36:p7']);
    assert.deepEqual(fx.store.get(cine.id, sessions)?.matchedSessions.map((s) => s.sessionId), []);
  } finally {
    fx.cleanup();
  }
});

test('manage_projects Global Brain tool executes CRUD, progress labels, receipt UI, and history summary', async () => {
  const fx = createFixture();
  try {
    const env: ControlToolEnvironment = {
      now: () => 1_700_000_000_000,
      refreshAgents: async () => {},
      listAgents: () => [],
      listAgentProfiles: () => [],
      recentCompletions: () => [],
      listTasks: () => [],
      searchWeb: async () => ({ ok: true }),
      inspectImages: async () => ({ ok: true }),
      workspaceFiles: async () => ({ ok: true }),
      phoneAction: async () => ({ ok: true }),
      homeAssistant: async () => ({ ok: true }),
      dispatchAgent: async () => ({ ok: true }),
      continueAgent: async () => ({ ok: true }),
      cancelExecution: async () => ({ ok: true }),
      manageProjects: async (args) => {
        const action = String(args.action || '');
        if (action === 'create') {
          const saved = fx.store.upsert({
            name: String(args.name || ''),
            cwd: typeof args.cwd === 'string' ? args.cwd : undefined,
            pinned: args.pinned === true,
            notes: typeof args.notes === 'string' ? args.notes : undefined,
          });
          return { ok: true, action: 'create', project: saved.project };
        }
        if (action === 'list') {
          const projects = fx.store.list();
          return { ok: true, action: 'list', count: projects.length, projects };
        }
        if (action === 'delete') {
          const { deleted } = fx.store.delete(String(args.projectId || args.name || ''));
          return { ok: true, action: 'delete', deletedId: deleted.id, name: deleted.name };
        }
        return { ok: false, error: 'unsupported' };
      },
    };

    const handle = createGlobalBrainToolHandler(env);
    const createCall = {
      callId: 'proj-1',
      name: 'manage_projects',
      arguments: {
        action: 'create',
        name: 'TermBridge',
        cwd: '~/code/termbridge-oss',
        pinned: true,
        notes: '移动端与主机协同',
      },
    };
    assert.equal(startVoiceToolProgress(createCall).summary, '正在创建项目…');
    const createOut = await handle(createCall);
    const createParsed = JSON.parse(createOut);
    assert.equal(createParsed.ok, true);
    assert.equal(createParsed.project.name, 'TermBridge');
    assert.equal(finishVoiceToolProgress(createCall, createOut).summary, '已创建项目「TermBridge」');

    const view = createGlobalBrainToolView(createCall, createOut);
    assert.equal(view?.kind, 'receipt');
    assert.equal(view?.title, '已创建项目');
    assert.equal(view?.items[0]?.title, 'TermBridge');
    assert.match(view?.items[0]?.subtitle || '', /已置顶/);
    assert.match(view?.items[0]?.subtitle || '', /~\/code\/termbridge-oss/);

    const historyLine = summarizeForkToolCalls([{ call: createCall, output: createOut }]) || '';
    assert.match(historyLine, /manage_projects \(ok\): create TermBridge/);

    const listCall = { callId: 'proj-2', name: 'manage_projects', arguments: { action: 'list' } };
    const listOut = await handle(listCall);
    assert.equal(finishVoiceToolProgress(listCall, listOut).summary, '已找到 1 个项目');
    assert.equal(createGlobalBrainToolView(listCall, listOut)?.title, '项目列表');

    const delCall = { callId: 'proj-3', name: 'manage_projects', arguments: { action: 'delete', name: 'TermBridge' } };
    const delOut = await handle(delCall);
    assert.equal(JSON.parse(delOut).ok, true);
    assert.equal(createGlobalBrainToolView(delCall, delOut)?.title, '已删除项目');
  } finally {
    fx.cleanup();
  }
});
