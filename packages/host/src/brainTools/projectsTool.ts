import { PROJECT_COLORS, PROJECT_ICONS } from '../projects.js';
import {
  MAX_VIEW_ITEMS,
  isViewItem,
  objectArray,
  objectValue,
  registerControlTool,
  stringArgument,
  viewText,
  type ControlToolRegistration,
  type VoiceToolView,
  type VoiceToolViewItem,
} from './types.js';

const PROJECT_ACTIONS = ['list', 'get', 'create', 'update', 'delete'] as const;

export const MANAGE_PROJECTS_TOOL: ControlToolRegistration = registerControlTool({
  name: 'manage_projects',
  readOnly: false,
  description:
    'List, inspect, create, update, pin/unpin, archive, or delete optional TermBridge Projects persisted on the Host (~/.termbridge/projects.json). ' +
    'Session membership is exclusive in strict priority order: explicit sessionIds > exact workspace > most-specific cwd prefix. ' +
    'IMPORTANT: Herdr\'s default "TermBridge" workspace holds remotely launched sessions from many unrelated projects — NEVER bind workspace="TermBridge" to a project; assign those individual panes accurately via sessionIds/addSessionIds based on their actual title/task! ' +
    'Deleting a project removes metadata only — it never deletes files on disk or closes running sessions. ' +
    'When starting work for a project, pass its bound cwd to dispatch_agent or manage_session.',
  parameters: {
    type: 'object',
    properties: {
      action: {
        type: 'string',
        enum: [...PROJECT_ACTIONS],
        description: 'Project operation: list all projects, get one with its matched live sessions, create a new project, update/pin/bind an existing project, or delete project metadata.',
      },
      projectId: {
        type: 'string',
        description: 'Project ID or exact name for action=get, update, or delete.',
      },
      name: {
        type: 'string',
        description: 'Project name (required for action=create; can also identify the target project for get/update/delete).',
      },
      newName: {
        type: 'string',
        description: 'Optional new display name when renaming a project during action=update.',
      },
      icon: {
        type: 'string',
        enum: [...PROJECT_ICONS],
        description: 'Optional outline icon key (default: folder).',
      },
      color: {
        type: 'string',
        enum: [...PROJECT_COLORS],
        description: 'Optional accent color key (default: blue).',
      },
      pinned: {
        type: 'boolean',
        description: 'Optional pin state (pinned projects appear in the top section).',
      },
      cwd: {
        type: 'string',
        description: 'Optional Mac working directory path (e.g. "~/code/termbridge-oss"). Pass empty string "" on update to unbind.',
      },
      workspace: {
        type: 'string',
        description: 'Optional dedicated Herdr/Rex workspace name (never use the catch-all "TermBridge" workspace). Pass "" on update to unbind.',
      },
      sessionIds: {
        type: 'array',
        maxItems: 200,
        items: { type: 'string' },
        description: 'Optional exact list of session IDs explicitly assigned to this project (highest priority; automatically moves sessions out of other projects). Pass [] on update to clear explicit assignments.',
      },
      addSessionIds: {
        type: 'array',
        maxItems: 200,
        items: { type: 'string' },
        description: 'Optional session IDs to add/move into this project without replacing existing assignments.',
      },
      removeSessionIds: {
        type: 'array',
        maxItems: 200,
        items: { type: 'string' },
        description: 'Optional session IDs to detach from this project.',
      },
      notes: {
        type: 'string',
        description: 'Optional concise project context, goals, or instructions (never store secrets/tokens). Pass "" on update to clear.',
      },
      archived: {
        type: 'boolean',
        description: 'Optional archive flag for action=update.',
      },
      createDirectory: {
        type: 'boolean',
        description: 'When true with cwd inside the configured projects root, create the directory if it does not exist yet.',
      },
      query: {
        type: 'string',
        description: 'Optional search substring for action=list.',
      },
      pinnedOnly: {
        type: 'boolean',
        description: 'When true, action=list returns pinned projects only.',
      },
      includeArchived: {
        type: 'boolean',
        description: 'When true, action=list includes archived projects.',
      },
      includeSuggestions: {
        type: 'boolean',
        description: 'When true, action=list also returns discovered Mac directories under the projects root and active workspace names.',
      },
    },
    required: ['action'],
    additionalProperties: false,
  },
}, { label: 'Projects', category: 'context', execution: 'direct', approval: 'none' }, {
  async execute(environment, call) {
    if (!environment.manageProjects) {
      return { ok: false, error: 'Project management is unavailable on this Host', retryable: false };
    }
    const action = stringArgument(call, 'action');
    if (!PROJECT_ACTIONS.includes(action as (typeof PROJECT_ACTIONS)[number])) {
      throw new Error('action must be list, get, create, update, or delete');
    }
    return environment.manageProjects(call.arguments);
  },
  progress: {
    started: (call) => {
      const action = stringArgument(call, 'action', false);
      if (action === 'create') return '正在创建项目…';
      if (action === 'update') return '正在更新项目…';
      if (action === 'delete') return '正在删除项目…';
      if (action === 'get') return '正在查看项目…';
      return '正在读取项目列表…';
    },
    completed: (call, result) => {
      const action = stringArgument(call, 'action', false);
      const project = objectValue(result.project);
      const projectName = viewText(project?.name || result.name || call.arguments.newName || call.arguments.name, 48);
      if (action === 'create') return projectName ? `已创建项目「${projectName}」` : '已创建项目';
      if (action === 'update') return projectName ? `已更新项目「${projectName}」` : '已更新项目';
      if (action === 'delete') return projectName ? `已删除项目「${projectName}」` : '已删除项目';
      if (action === 'get') return projectName ? `已读取项目「${projectName}」` : '已读取项目详情';
      const count = typeof result.count === 'number' ? result.count : objectArray(result.projects).length;
      return count > 0 ? `已找到 ${count} 个项目` : '当前暂无项目';
    },
    failed: '项目管理操作失败',
  },
  ui: (call, result): VoiceToolView | undefined => {
    const action = stringArgument(call, 'action', false);
    if (action === 'list') {
      const items = objectArray(result.projects)
        .slice(0, MAX_VIEW_ITEMS)
        .map(projectViewItem)
        .filter(isViewItem);
      if (items.length === 0) return undefined;
      return { kind: 'receipt', title: '项目列表', items };
    }
    if (action === 'delete') {
      const deletedId = viewText(result.deletedId || call.arguments.projectId, 64) || 'deleted-project';
      const name = viewText(result.name || call.arguments.name || deletedId, 80);
      return {
        kind: 'receipt',
        title: '已删除项目',
        items: [{
          id: deletedId,
          title: name,
          subtitle: '仅移除项目元数据，本地文件与会话未受影响',
          status: 'deleted',
        }],
      };
    }
    const project = objectValue(result.project);
    const item = project ? projectViewItem(project) : undefined;
    if (!item) return undefined;
    const title = action === 'create'
      ? '已创建项目'
      : action === 'update'
        ? '已更新项目'
        : '项目详情';
    return { kind: 'receipt', title, items: [item] };
  },
});

function projectViewItem(project: Record<string, unknown>): VoiceToolViewItem | undefined {
  const id = viewText(project.id, 64);
  const title = viewText(project.name, 120);
  if (!id || !title) return undefined;
  const cwd = viewText(project.cwd, 140);
  const workspace = viewText(project.workspace, 80);
  const pinned = project.pinned === true;
  const activeCount = typeof project.activeSessionCount === 'number' ? project.activeSessionCount : 0;
  const attentionCount = typeof project.attentionSessionCount === 'number' ? project.attentionSessionCount : 0;

  const meta: string[] = [];
  if (pinned) meta.push('已置顶');
  if (attentionCount > 0) meta.push(`${attentionCount} 待处理`);
  else if (activeCount > 0) meta.push(`${activeCount} 进行中`);
  if (cwd) meta.push(cwd);
  else if (workspace) meta.push(`工作区 ${workspace}`);

  const notes = viewText(project.notes, 200);
  const status = attentionCount > 0
    ? 'attention'
    : activeCount > 0
      ? 'working'
      : pinned
        ? 'pinned'
        : 'ready';
  const timestamp = typeof project.lastActivityAt === 'number'
    ? project.lastActivityAt
    : typeof project.updatedAt === 'number'
      ? project.updatedAt
      : undefined;

  return {
    id,
    title,
    ...(meta.length > 0 ? { subtitle: meta.join(' · ') } : {}),
    ...(notes ? { detail: notes } : {}),
    status,
    ...(timestamp ? { timestamp } : {}),
  };
}
