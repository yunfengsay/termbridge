import {
  inlineArgument,
  isViewItem,
  MAX_TOOL_TEXT_CHARS,
  MAX_VIEW_ITEMS,
  objectArray,
  registerControlTool,
  sessionSource,
  stringArgument,
  viewText,
  type ControlToolRegistration,
  type ManageSessionAction,
  type VoiceToolView,
  type VoiceToolViewItem,
} from './types.js';

export const COMPLETION_REVIEWS_TOOL: ControlToolRegistration = registerControlTool({
  name: 'completion_reviews',
  readOnly: true,
  description: 'Read completion routing and independent evidence-review receipts, stable completion IDs, missing evidence and user decisions. Reported completion is not verified success. Cancel a pending review with cancel_execution. Only explicit client UI confirmation can dispatch a terminal reviewer; this tool cannot approve it.',
  parameters: { type: 'object', properties: {}, additionalProperties: false },
}, { label: 'Completion reviews', category: 'agent', execution: 'direct', approval: 'none' }, {
  async execute(environment) { return environment.completionReviews?.() ?? { ok: false, error: 'Completion reviews unavailable' }; },
  progress: { started: () => '正在查询校验结果…', completed: () => '校验结果已返回', failed: '校验结果不可用' },
});

export const TOOL_SCRIPT_TOOL: ControlToolRegistration = registerControlTool({
  name: 'tool_script',
  readOnly: false,
  description: 'List/show reusable tool workflows, save a draft, or run an exact locally reviewed digest. Scripts call existing tools with their normal permissions. Cannot approve scripts or run arbitrary code. Pending means dispatched/awaiting approval, not completed work.',
  parameters: { type: 'object', properties: {
    action: { type: 'string', enum: ['list', 'show', 'save', 'run'] },
    offset: { type: 'integer', minimum: 0, description: 'Optional catalog offset for list; follow nextOffset for more. show retrieves the full input schema.' },
    id: { type: 'string' }, digest: { type: 'string' },
    inputs: { type: 'object', description: 'Typed workflow input values' },
    script: { type: 'object', description: 'Draft JSON: formatVersion:1, id, version, description, inputs:{name:{type,description}}, steps:[{id,tool,arguments}]. References: {"$input":"name"} or {"$result":"earlier_step","path":["field"]}. No shell, loops or nested tool_script.' },
  }, required: ['action'], additionalProperties: false },
}, { label: 'Saved workflows', category: 'agent', execution: 'direct', approval: 'none' }, {
  async execute(environment, call) {
    if (!environment.toolScript) return { ok: false, error: 'Tool scripts unavailable on this Host', retryable: false };
    return environment.toolScript(call.arguments, call.callId);
  },
  progress: {
    started: () => '正在处理工具脚本…',
    completed: (_call, result) => `工具脚本：${viewText(result.status, 64) || '已读取'}`,
    failed: '工具脚本未完成',
  },
  ui: (call, result) => ({ kind: 'receipt', title: '工具脚本', items: [{
    id: viewText(result.runId, 128) || call.callId,
    title: viewText(result.scriptId, 64) || viewText(result.id, 64) || '工具脚本',
    status: viewText(result.status, 64) || 'completed',
    subtitle: viewText(result.runId, 128),
  }] }),
});

export const CANCEL_EXECUTION_TOOL: ControlToolRegistration = registerControlTool({
  name: 'cancel_execution',
  readOnly: false,
  description: 'Stop one running TermBridge execution by its exact taskId, actionId, runId, or sessionId. Use when the user says stop, cancel, abort, or no longer wants the currently running action. Prefer the most recent matching running id from context; never pretend a completed native mutation was undone.',
  parameters: {
    type: 'object',
    properties: {
      id: {
        type: 'string',
        description: 'Exact running taskId, phone actionId, runId, or sessionId shown by a previous tool result or workspace task.',
      },
    },
    required: ['id'],
    additionalProperties: false,
  },
}, { label: 'Cancel execution', category: 'agent', execution: 'direct', approval: 'none' }, {
  async execute(environment, call) {
    return environment.cancelExecution(stringArgument(call, 'id'));
  },
  progress: {
    started: () => '正在终止任务…',
    completed: (_call, result) => inlineArgument(result.summary) || '任务已终止',
    failed: '终止任务失败',
  },
  ui: (call, result) => {
    const id = viewText(result.id, 128) || viewText(call.arguments.id, 128);
    if (!id) return undefined;
    return {
      kind: 'receipt',
      title: 'Execution stopped',
      items: [{
        id,
        title: viewText(result.kind, 80) || 'Execution',
        status: viewText(result.status, 64) || 'cancelled',
        ...(viewText(result.sessionId, 128) ? { sessionId: viewText(result.sessionId, 128) } : {}),
      }],
    };
  },
});

export const MANAGE_SESSION_TOOL: ControlToolRegistration = registerControlTool({
  name: 'manage_session',
  readOnly: false,
  description: 'Directly manage TermBridge/Herdr/Rex Agent sessions: action=open navigates the user\'s app straight into an existing session; action=create creates a new interactive session (optionally named and opened immediately); action=rename renames an existing session; action=close closes one or more idle/done/unused sessions (pass sessionId or sessionIds up to 10; working sessions are protected unless force=true and the user explicitly requested force-closing a running session). Always use exact sessionIds returned by inspect_workspace.',
  parameters: {
    type: 'object',
    properties: {
      action: {
        type: 'string',
        enum: ['open', 'create', 'rename', 'close'],
        description: 'Session lifecycle action: open, create, rename, or close.',
      },
      sessionId: {
        type: 'string',
        description: 'Exact session id returned by inspect_workspace (required for open and rename; optional single target for close).',
      },
      sessionIds: {
        type: 'array',
        items: { type: 'string' },
        description: 'Exact session ids for batch close (1 to 10 targets).',
      },
      name: {
        type: 'string',
        description: 'New session display name (required for rename; optional label for create, max 80 chars).',
      },
      agent: {
        type: 'string',
        description: 'Optional configured Agent preset for create, such as agy, codex, claude, or shell.',
      },
      cwd: {
        type: 'string',
        description: 'Optional working directory path inside the user home/projects root for create.',
      },
      open: {
        type: 'boolean',
        description: 'Optional for create: when true, immediately navigate the client into the newly created session.',
      },
      force: {
        type: 'boolean',
        description: 'Optional for close (default false): set true only when the user explicitly asked to force-close a currently working session.',
      },
    },
    required: ['action'],
    additionalProperties: false,
  },
}, { label: 'Manage sessions', category: 'agent', execution: 'direct', approval: 'none' }, {
  async execute(environment, call) {
    if (!environment.manageSession) {
      return { ok: false, error: 'Session management is unavailable on this Host', retryable: false };
    }
    const rawAction = stringArgument(call, 'action');
    if (rawAction !== 'open' && rawAction !== 'create' && rawAction !== 'rename' && rawAction !== 'close') {
      throw new Error('action must be open, create, rename, or close');
    }
    const action: ManageSessionAction = rawAction;
    const sessionId = stringArgument(call, 'sessionId', false) || undefined;
    const rawIds = Array.isArray(call.arguments.sessionIds)
      ? call.arguments.sessionIds
          .filter((value): value is string => typeof value === 'string' && value.trim().length > 0)
          .map((value) => value.trim())
      : [];
    const sessionIds = [...new Set([...(sessionId ? [sessionId] : []), ...rawIds])];
    const name = stringArgument(call, 'name', false) || undefined;
    const agent = stringArgument(call, 'agent', false) || undefined;
    const cwd = stringArgument(call, 'cwd', false) || undefined;
    const open = call.arguments.open === true;
    const force = call.arguments.force === true;

    if (action === 'open' && !sessionId) throw new Error('sessionId is required for open');
    if (action === 'rename') {
      if (!sessionId) throw new Error('sessionId is required for rename');
      if (!name) throw new Error('name is required for rename');
    }
    if (action === 'close') {
      if (sessionIds.length === 0) throw new Error('sessionId or sessionIds is required for close');
      if (sessionIds.length > 10) throw new Error('At most 10 sessions can be closed per call');
    }
    return environment.manageSession({
      action,
      ...(sessionId ? { sessionId } : {}),
      ...(sessionIds.length > 0 ? { sessionIds } : {}),
      ...(name ? { name } : {}),
      ...(agent ? { agent } : {}),
      ...(cwd ? { cwd } : {}),
      ...(open ? { open: true } : {}),
      ...(force ? { force: true } : {}),
    });
  },
  progress: {
    started: (call) => {
      const action = inlineArgument(call.arguments.action);
      if (action === 'open') return '正在打开会话…';
      if (action === 'create') return '正在新建会话…';
      if (action === 'rename') return '正在重命名会话…';
      if (action === 'close') return '正在关闭会话…';
      return '正在管理会话…';
    },
    completed: (_call, result) => {
      const action = viewText(result.action, 32);
      const name = inlineArgument(result.name);
      if (action === 'open') return name ? `已打开 ${name}` : '已打开会话';
      if (action === 'create') return name ? `已新建 ${name}` : '已新建会话';
      if (action === 'rename') return name ? `已改名为 ${name}` : '已重命名会话';
      if (action === 'close') {
        const closed = typeof result.closedCount === 'number' ? result.closedCount : 1;
        return `已关闭 ${closed} 个会话`;
      }
      return '会话操作已完成';
    },
    failed: '会话操作失败',
  },
  ui: (call, result): VoiceToolView | undefined => {
    const action = viewText(result.action, 32) || viewText(call.arguments.action, 32);
    if (action === 'close') {
      const entries = objectArray(result.results).slice(0, MAX_VIEW_ITEMS);
      const items: VoiceToolViewItem[] = entries.map((entry, idx) => {
        const sid = viewText(entry.sessionId, 128);
        const title = viewText(entry.name, 160) || sid || `Session ${idx + 1}`;
        const closed = entry.ok === true;
        const status = viewText(entry.status, 64) || (closed ? 'closed' : 'skipped');
        const detail = viewText(entry.error, 240);
        const source = sid ? sessionSource(entry.source, sid) : undefined;
        return {
          id: `${sid || idx}:${status}`.slice(0, 128),
          title,
          status,
          ...(detail ? { detail } : {}),
          // Only attach openable sessionId for sessions that remain open (e.g. skipped working sessions).
          ...(!closed && sid ? { sessionId: sid, ...(source ? { source } : {}) } : {}),
        };
      }).filter(isViewItem);
      if (items.length === 0) return undefined;
      return { kind: 'receipt', title: '已管理会话', items };
    }
    const sessionId = viewText(result.sessionId, 128) || viewText(call.arguments.sessionId, 128);
    if (!sessionId) return undefined;
    const source = sessionSource(result.source, sessionId);
    const name = viewText(result.name, 160) || sessionId;
    if (action === 'open') {
      return {
        kind: 'receipt',
        title: '已打开会话',
        items: [{ id: `open:${sessionId}`.slice(0, 128), title: name, status: 'opened', sessionId, ...(source ? { source } : {}) }],
      };
    }
    if (action === 'create') {
      const agent = viewText(result.agent, 80);
      return {
        kind: 'receipt',
        title: '已新建会话',
        items: [{
          id: `create:${sessionId}`.slice(0, 128),
          title: name,
          ...(agent ? { subtitle: agent } : {}),
          status: result.opened === true ? 'opened' : 'created',
          sessionId,
          ...(source ? { source } : {}),
        }],
      };
    }
    if (action === 'rename') {
      const previous = viewText(result.previousName, 160);
      return {
        kind: 'receipt',
        title: '已重命名会话',
        items: [{
          id: `rename:${sessionId}`.slice(0, 128),
          title: name,
          ...(previous && previous !== name ? { subtitle: `原名：${previous}` } : {}),
          status: 'renamed',
          sessionId,
          ...(source ? { source } : {}),
        }],
      };
    }
    return undefined;
  },
});

export const CONTINUE_AGENT_TOOL: ControlToolRegistration = registerControlTool({
  name: 'continue_agent',
  readOnly: false,
  description: 'Send a follow-up instruction to an already running TermBridge, Herdr, or Rex Agent session.',
  parameters: {
    type: 'object',
    properties: {
      sessionId: { type: 'string', description: 'Exact session id returned by inspect_workspace.' },
      text: { type: 'string', description: 'Instruction to send to that Agent.' },
      reason: { type: 'string', description: 'Brief reason this existing Agent is the correct target.' },
      confidence: { type: 'number', description: 'Routing confidence from 0 to 1.' },
    },
    required: ['sessionId', 'text'],
    additionalProperties: false,
  },
}, { label: 'Continue Agent', category: 'agent', execution: 'worker', approval: 'none' }, {
  async execute(environment, call) {
    const sessionId = stringArgument(call, 'sessionId');
    const text = stringArgument(call, 'text');
    if (text.length > MAX_TOOL_TEXT_CHARS) throw new Error('The follow-up instruction is too large');
    await environment.refreshAgents();
    return environment.continueAgent(sessionId, text);
  },
  progress: {
    started: () => '正在发送继续指令…',
    completed: (_call, result) => {
      const name = inlineArgument(result.name);
      return name ? `继续指令已发送给 ${name}` : '继续指令已发送';
    },
    failed: '发送继续指令失败',
  },
  ui: (call, result) => {
    const sessionId = viewText(result.sessionId, 128) || viewText(call.arguments.sessionId, 128);
    if (!sessionId) return undefined;
    const source = sessionSource(result.source, sessionId);
    const name = viewText(result.name, 160) || 'Agent';
    return {
      kind: 'receipt',
      title: 'Command sent',
      items: [{
        id: sessionId,
        title: name,
        status: viewText(result.status, 64) || 'sent',
        sessionId,
        ...(source ? { source } : {}),
      }],
    };
  },
});

export const DISPATCH_AGENT_TOOL: ControlToolRegistration = registerControlTool({
  name: 'dispatch_agent',
  readOnly: false,
  description: 'Create a new interactive task session with a configured worker Agent (such as agy, codex, or claude) inside the active terminal host (Herdr / Rex, falling back to PTY). Always pass a concise title and target project cwd when known.',
  parameters: {
    type: 'object',
    properties: {
      task: { type: 'string', description: 'Complete standalone task for the local worker.' },
      agent: { type: 'string', description: 'Optional configured Agent preset such as agy, codex, or claude.' },
      title: { type: 'string', description: 'Optional concise display title for the new session tab/sidebar (max 60 chars).' },
      cwd: { type: 'string', description: 'Optional working directory inside the user home or projects root.' },
      reason: { type: 'string', description: 'Brief reason this Agent profile is the correct target.' },
      confidence: { type: 'number', description: 'Routing confidence from 0 to 1.' },
    },
    required: ['task'],
    additionalProperties: false,
  },
}, { label: 'Dispatch Agent', category: 'agent', execution: 'worker', approval: 'none' }, {
  async execute(environment, call) {
    const task = stringArgument(call, 'task');
    const agent = stringArgument(call, 'agent', false);
    const title = stringArgument(call, 'title', false) || undefined;
    const cwd = stringArgument(call, 'cwd', false) || undefined;
    if (task.length > MAX_TOOL_TEXT_CHARS) throw new Error('The Agent task is too large');
    return environment.dispatchAgent(
      task,
      agent,
      call.callId,
      title || cwd ? { ...(title ? { title } : {}), ...(cwd ? { cwd } : {}) } : undefined,
    );
  },
  progress: {
    started: () => '正在派发新的 Agent 任务…',
    completed: (_call, result) => {
      const target = inlineArgument(result.name) || inlineArgument(result.agent) || inlineArgument(result.sessionId);
      return target ? `任务已派发给 ${target}` : 'Agent 任务已派发';
    },
    failed: '派发 Agent 任务失败',
  },
  ui: (_call, result) => {
    const id = viewText(result.taskId, 128) || viewText(result.requestId, 128);
    if (!id) return undefined;
    const sessionId = viewText(result.sessionId, 128) || undefined;
    const source = sessionId ? sessionSource(result.source, sessionId) : undefined;
    const agent = viewText(result.agent, 80) || 'Agent';
    const name = viewText(result.name, 160);
    return {
      kind: 'receipt',
      title: 'Task dispatched',
      items: [{
        id,
        title: name || agent,
        subtitle: name && name !== agent ? agent : id,
        status: viewText(result.status, 64) || 'dispatched',
        ...(sessionId ? { sessionId } : {}),
        ...(source ? { source } : {}),
      }],
    };
  },
});
