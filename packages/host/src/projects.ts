import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import type { ProjectRecord } from '@termbridge/protocol';

export const MAX_PROJECTS = 200;
export const MAX_PROJECT_CONTEXT_CHARS = 1_600;
const MAX_SUGGESTED_DIRS = 80;
const MAX_NAME_CHARS = 120;
const MAX_WORKSPACE_CHARS = 160;
const MAX_NOTES_CHARS = 4_000;

export const PROJECT_ICONS = [
  'house', 'heart', 'phone', 'globe', 'moon', 'monitor', 'bolt', 'users',
  'mail', 'sparkles', 'terminal', 'code', 'cube', 'doc', 'camera', 'waveform',
  'paperplane', 'flame', 'star', 'folder', 'signpost', 'window', 'compass', 'ghost',
] as const;

export const PROJECT_COLORS = [
  'rose', 'purple', 'indigo', 'blue', 'teal', 'green', 'amber', 'slate',
] as const;

const ICON_SET = new Set<string>(PROJECT_ICONS);
const COLOR_SET = new Set<string>(PROJECT_COLORS);

const ICON_ALIASES: Record<string, string> = {
  home: 'house',
  planet: 'globe',
  desktop: 'monitor',
  zap: 'bolt',
  team: 'users',
  mailbox: 'mail',
  box: 'cube',
  document: 'doc',
  book: 'doc',
  voice: 'waveform',
  ship: 'paperplane',
  rocket: 'paperplane',
  cpu: 'monitor',
  wrench: 'code',
  layers: 'window',
  briefcase: 'folder',
};

const COLOR_ALIASES: Record<string, string> = {
  pink: 'rose',
  red: 'rose',
  violet: 'purple',
  orange: 'amber',
  yellow: 'amber',
  cyan: 'teal',
  mint: 'teal',
  gray: 'slate',
  grey: 'slate',
};

const SECRET_PATTERNS = [
  /\bsk-[a-zA-Z0-9_-]{16,}\b/,
  /\btb1_[a-zA-Z0-9_-]{12,}\b/,
  /-----BEGIN [A-Z ]+PRIVATE KEY-----/,
  /\b(?:api[_-]?key|secret|token|password|passwd|credential)\s*[:=]\s*\S{8,}/i,
  /\b(?:DASHSCOPE_API_KEY|TYPESAFE_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY)\b/,
];

const SENSITIVE_PATH_SEGMENTS = [
  /^\.ssh$/i,
  /^\.aws$/i,
  /^\.gnupg$/i,
  /^\.env(?:\.|$)/i,
  /^\.npmrc$/i,
  /^\.pypirc$/i,
  /^\.netrc$/i,
  /^keychains?$/i,
];

const WORKING_STATUSES = new Set(['working', 'running', 'active']);
const ATTENTION_STATUSES = new Set(['waiting', 'waiting_approval', 'approval', 'blocked', 'failed', 'error', 'permission']);

export interface StoredProjectRecord {
  id: string;
  name: string;
  icon: string;
  color: string;
  pinned: boolean;
  cwd?: string;
  workspace?: string;
  sessionIds?: string[];
  notes?: string;
  archived?: boolean;
  createdAt: number;
  updatedAt: number;
}

export interface ProjectSessionSummaryInput {
  sessionId: string;
  name?: string;
  cwd?: string;
  workspace?: string;
  status?: string;
  createdAt?: number;
  updatedAt?: number;
  lastSeenAt?: number;
  completedAt?: number;
}

export interface UpsertProjectInput {
  id?: string;
  name?: string;
  newName?: string;
  icon?: string;
  color?: string;
  pinned?: boolean;
  cwd?: string | null;
  workspace?: string | null;
  sessionIds?: string[] | null;
  addSessionIds?: string[];
  removeSessionIds?: string[];
  notes?: string | null;
  archived?: boolean;
  createDirectory?: boolean;
}

export interface ProjectStoreOptions {
  path?: string;
  projectsRoot?: string;
  home?: string;
  now?: () => number;
}

/**
 * Optional Host-persisted Project catalog (`~/.termbridge/projects.json`).
 *
 * Projects stay strictly optional: nothing is created on disk until a user or
 * Global Brain explicitly saves one, and deleting a project removes metadata
 * only (never local directories or running terminal sessions).
 */
export class ProjectStore {
  readonly path: string;
  readonly projectsRoot: string;
  private readonly home: string;
  private readonly now: () => number;

  constructor(options: ProjectStoreOptions = {}) {
    this.home = options.home || homedir();
    this.path = options.path || process.env.TB_PROJECTS_FILE || join(this.home, '.termbridge', 'projects.json');
    this.projectsRoot = options.projectsRoot || process.env.TB_BRAIN_FILES_ROOT || join(this.home, 'code');
    this.now = options.now || Date.now;
  }

  /** Read raw stored project records from disk (empty when never configured). */
  readAll(): StoredProjectRecord[] {
    if (!existsSync(this.path)) return [];
    try {
      const raw = JSON.parse(readFileSync(this.path, 'utf8'));
      const list = Array.isArray(raw) ? raw : Array.isArray(raw?.projects) ? raw.projects : [];
      const records: StoredProjectRecord[] = [];
      for (const item of list) {
        const parsed = parseStoredProject(item);
        if (parsed) records.push(parsed);
      }
      return records.slice(0, MAX_PROJECTS);
    } catch {
      return [];
    }
  }

  /** List projects enriched with exclusive live session assignments and latest activity timestamps. */
  list(
    sessions: ProjectSessionSummaryInput[] = [],
    options: { includeArchived?: boolean; pinnedOnly?: boolean; query?: string } = {},
  ): ProjectRecord[] {
    const query = options.query?.trim().toLowerCase() || '';
    const allRecords = this.readAll();
    const { byProjectId } = this.assignSessions(allRecords, sessions);
    const enriched = allRecords
      .filter((record) => options.includeArchived || !record.archived)
      .filter((record) => !options.pinnedOnly || record.pinned)
      .filter((record) => {
        if (!query) return true;
        const haystack = [record.name, record.cwd || '', record.workspace || '', record.notes || '']
          .join(' ')
          .toLowerCase();
        return haystack.includes(query);
      })
      .map((record) => this.enrich(record, byProjectId.get(record.id) ?? []));

    return enriched.sort((lhs, rhs) => {
      if (lhs.pinned !== rhs.pinned) return lhs.pinned ? -1 : 1;
      const lhsActivity = lhs.lastActivityAt ?? lhs.updatedAt;
      const rhsActivity = rhs.lastActivityAt ?? rhs.updatedAt;
      if (lhsActivity !== rhsActivity) return rhsActivity - lhsActivity;
      return lhs.name.localeCompare(rhs.name);
    });
  }

  /** Return live sessions that are not currently assigned to any non-archived project. */
  unassignedSessions(sessions: ProjectSessionSummaryInput[]): ProjectSessionSummaryInput[] {
    return this.assignSessions(this.readAll(), sessions).unassigned;
  }

  /** Find a project by ID or exact/case-insensitive name (optionally enriched with live sessions). */
  get(
    idOrName: string,
    sessions: ProjectSessionSummaryInput[] = [],
  ): { project: ProjectRecord; matchedSessions: ProjectSessionSummaryInput[] } | undefined {
    const allRecords = this.readAll();
    const record = this.findStored(allRecords, idOrName);
    if (!record) return undefined;
    const { byProjectId } = this.assignSessions(allRecords, sessions);
    const matchedSessions = byProjectId.get(record.id) ?? [];
    return {
      project: this.enrich(record, matchedSessions),
      matchedSessions,
    };
  }

  /** Resolve a project's bound `cwd` to an existing absolute directory on disk (for Git review / file preview). */
  resolveExistingCwd(idOrName: string): string | undefined {
    const record = this.findStored(this.readAll(), idOrName);
    if (!record?.cwd) return undefined;
    try {
      const expanded = this.expandCwd(record.cwd);
      if (existsSync(expanded) && statSync(expanded).isDirectory()) {
        return expanded;
      }
    } catch {
      // Ignore invalid or missing paths.
    }
    return undefined;
  }

  /** Create or update a project record atomically on disk. */
  upsert(
    input: UpsertProjectInput,
    sessions: ProjectSessionSummaryInput[] = [],
  ): { action: 'create' | 'update'; project: ProjectRecord; directoryCreated: boolean } {
    const records = this.readAll();
    const now = this.now();
    const existing = input.id ? records.find((item) => item.id === input.id) : undefined;
    const isUpdate = Boolean(existing);

    const requestedName = isUpdate
      ? (input.newName !== undefined ? input.newName : input.name)
      : (input.name ?? input.newName);
    const cleanedName = requestedName !== undefined
      ? sanitizeInline(requestedName, MAX_NAME_CHARS)
      : existing?.name || '';
    if (!cleanedName) {
      throw new Error('Project name cannot be empty');
    }
    assertNoSecrets(cleanedName);

    const duplicate = records.find(
      (item) => item.id !== existing?.id && item.name.toLowerCase() === cleanedName.toLowerCase(),
    );
    if (duplicate) {
      throw new Error(`A project named "${duplicate.name}" already exists`);
    }

    const icon = input.icon !== undefined
      ? normalizeIcon(input.icon)
      : existing?.icon || 'folder';
    const color = input.color !== undefined
      ? normalizeColor(input.color)
      : existing?.color || 'blue';
    const pinned = input.pinned !== undefined ? Boolean(input.pinned) : existing?.pinned ?? false;
    const archived = input.archived !== undefined ? Boolean(input.archived) : existing?.archived ?? false;

    let workspace = existing?.workspace;
    if (input.workspace !== undefined) {
      if (input.workspace === null || input.workspace.trim() === '') {
        workspace = undefined;
      } else {
        const cleanedWs = sanitizeInline(input.workspace, MAX_WORKSPACE_CHARS);
        assertNoSecrets(cleanedWs);
        workspace = cleanedWs || undefined;
      }
    }

    let notes = existing?.notes;
    if (input.notes !== undefined) {
      if (input.notes === null || input.notes.trim() === '') {
        notes = undefined;
      } else {
        const cleanedNotes = sanitizeMultiline(input.notes, MAX_NOTES_CHARS);
        assertNoSecrets(cleanedNotes);
        notes = cleanedNotes || undefined;
      }
    }

    let cwd = existing?.cwd;
    let directoryCreated = false;
    if (input.cwd !== undefined) {
      if (input.cwd === null || input.cwd.trim() === '') {
        cwd = undefined;
      } else {
        const normalized = this.prepareCwd(input.cwd, Boolean(input.createDirectory));
        cwd = normalized.displayCwd;
        directoryCreated = normalized.created;
      }
    }

    let nextSessionIds: string[] = existing?.sessionIds ? [...existing.sessionIds] : [];
    if (input.sessionIds !== undefined) {
      nextSessionIds = input.sessionIds === null ? [] : sanitizeSessionIds(input.sessionIds);
    }
    if (input.addSessionIds && input.addSessionIds.length > 0) {
      const merged = new Set(nextSessionIds);
      for (const sid of sanitizeSessionIds(input.addSessionIds)) merged.add(sid);
      nextSessionIds = [...merged].slice(0, MAX_PROJECTS);
    }
    if (input.removeSessionIds && input.removeSessionIds.length > 0) {
      const removed = new Set(sanitizeSessionIds(input.removeSessionIds));
      nextSessionIds = nextSessionIds.filter((sid) => !removed.has(sid));
    }

    if (!isUpdate && records.length >= MAX_PROJECTS) {
      throw new Error(`Project limit (${MAX_PROJECTS}) reached; delete unused projects first`);
    }

    const nextRecord: StoredProjectRecord = {
      id: existing?.id || `proj_${randomUUID().replace(/-/g, '').slice(0, 12)}`,
      name: cleanedName,
      icon,
      color,
      pinned,
      ...(cwd ? { cwd } : {}),
      ...(workspace ? { workspace } : {}),
      ...(nextSessionIds.length > 0 ? { sessionIds: nextSessionIds } : {}),
      ...(notes ? { notes } : {}),
      ...(archived ? { archived: true } : {}),
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    };

    const claimed = new Set(nextSessionIds);
    const scrubClaimed = (item: StoredProjectRecord): StoredProjectRecord => {
      if (claimed.size === 0 || !item.sessionIds?.length) return item;
      const kept = item.sessionIds.filter((sid) => !claimed.has(sid));
      if (kept.length === item.sessionIds.length) return item;
      const copy = { ...item };
      if (kept.length > 0) copy.sessionIds = kept;
      else delete copy.sessionIds;
      return copy;
    };

    const nextList = isUpdate
      ? records.map((item) => (item.id === nextRecord.id ? nextRecord : scrubClaimed(item)))
      : [nextRecord, ...records.map(scrubClaimed)];
    this.atomicWrite(nextList);

    const { byProjectId } = this.assignSessions(nextList, sessions);
    return {
      action: isUpdate ? 'update' : 'create',
      project: this.enrich(nextRecord, byProjectId.get(nextRecord.id) ?? []),
      directoryCreated,
    };
  }

  /** Delete project metadata by ID or name. Never removes local files or running sessions. */
  delete(idOrName: string): { deleted: StoredProjectRecord } {
    const records = this.readAll();
    const target = this.findStored(records, idOrName);
    if (!target) {
      throw new Error(`Project "${idOrName}" was not found`);
    }
    const nextList = records.filter((item) => item.id !== target.id);
    this.atomicWrite(nextList);
    return { deleted: target };
  }

  /** Discover non-hidden directories directly under `projectsRoot` (e.g. `~/code/*`) for the picker. */
  discoverDirectories(): string[] {
    if (!existsSync(this.projectsRoot)) return [];
    try {
      const entries = readdirSync(this.projectsRoot, { withFileTypes: true });
      const candidates: Array<{ display: string; mtimeMs: number }> = [];
      for (const entry of entries) {
        if (!entry.isDirectory()) continue;
        if (entry.name.startsWith('.') || entry.name === 'node_modules') continue;
        if (isSensitiveSegment(entry.name)) continue;
        const fullPath = join(this.projectsRoot, entry.name);
        let mtimeMs = 0;
        try {
          mtimeMs = statSync(fullPath).mtimeMs;
        } catch {
          mtimeMs = 0;
        }
        candidates.push({
          display: this.formatDisplayCwd(fullPath),
          mtimeMs,
        });
      }
      candidates.sort((lhs, rhs) => rhs.mtimeMs - lhs.mtimeMs || lhs.display.localeCompare(rhs.display));
      return candidates.slice(0, MAX_SUGGESTED_DIRS).map((item) => item.display);
    } catch {
      return [];
    }
  }

  /** Collect distinct active workspace names from live sessions. */
  discoverWorkspaces(sessions: ProjectSessionSummaryInput[]): string[] {
    const seen = new Set<string>();
    const names: string[] = [];
    for (const session of sessions) {
      const ws = session.workspace?.trim();
      if (!ws) continue;
      const key = ws.toLowerCase();
      if (seen.has(key)) continue;
      seen.add(key);
      names.push(ws);
    }
    return names.sort((lhs, rhs) => lhs.localeCompare(rhs)).slice(0, MAX_SUGGESTED_DIRS);
  }

  /** Bounded `[Projects]` snapshot for Global Brain's `runtimeContext` (empty when 0 projects). */
  contextSummary(sessions: ProjectSessionSummaryInput[] = []): string {
    const projects = this.list(sessions);
    if (projects.length === 0) return '';
    const lines: string[] = ['[Projects]'];
    let chars = lines[0].length;
    for (const project of projects) {
      const parts: string[] = [
        `${project.pinned ? '* ' : '- '}${project.name} [${project.id}]`,
      ];
      if (project.cwd) parts.push(`cwd=${project.cwd}`);
      if (project.workspace) parts.push(`ws=${project.workspace}`);
      if (project.sessionIds && project.sessionIds.length > 0) parts.push(`pinnedSessions=${project.sessionIds.length}`);
      if ((project.attentionSessionCount ?? 0) > 0) parts.push(`attention=${project.attentionSessionCount}`);
      if ((project.activeSessionCount ?? 0) > 0) parts.push(`working=${project.activeSessionCount}`);
      if (project.notes) parts.push(`notes=${sanitizeInline(project.notes, 90)}`);
      const line = parts.join(' | ');
      if (chars + line.length + 1 > MAX_PROJECT_CONTEXT_CHARS - 32) {
        lines.push(`... (+${projects.length - (lines.length - 1)} more; call manage_projects list)`);
        break;
      }
      lines.push(line);
      chars += line.length + 1;
    }
    lines.push('[/Projects]');
    return lines.join('\n');
  }

  /** Format an absolute directory path into compact `~/...` when inside home. */
  formatDisplayCwd(expandedPath: string): string {
    const normalizedHome = resolve(this.home);
    const normalized = resolve(expandedPath);
    if (normalized === normalizedHome) return '~';
    const rel = relative(normalizedHome, normalized);
    if (rel && rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel)) {
      return `~/${rel.split(sep).join('/')}`;
    }
    return normalized;
  }

  /** Expand and validate a project working directory path (must remain inside home or projectsRoot). */
  expandCwd(rawCwd: string): string {
    const trimmed = rawCwd.trim();
    if (!trimmed) throw new Error('Working directory cannot be empty');
    if (trimmed.includes('\u0000') || trimmed.includes('\\')) {
      throw new Error('Working directory contains unsupported characters');
    }
    const expanded = trimmed === '~'
      ? resolve(this.home)
      : trimmed.startsWith('~/')
        ? resolve(this.home, trimmed.slice(2))
        : isAbsolute(trimmed)
          ? resolve(trimmed)
          : resolve(this.projectsRoot, trimmed);

    if (!isWithinRoot(this.home, expanded) && !isWithinRoot(this.projectsRoot, expanded)) {
      throw new Error('Project working directory must stay inside the user home or projects root');
    }
    const relToHome = relative(resolve(this.home), expanded);
    if (relToHome && !relToHome.startsWith('..')) {
      for (const segment of relToHome.split(sep)) {
        if (segment && isSensitiveSegment(segment)) {
          throw new Error(`Sensitive path segment "${segment}" cannot be bound to a project`);
        }
      }
    }
    return expanded;
  }

  /**
   * Exclusively assign each live session to at most one non-archived project using
   * strict 3-tier priority so noisy shared directories or catch-all workspaces never
   * cross-contaminate unrelated projects:
   *   1. Explicit `sessionIds` membership (highest priority)
   *   2. Exact `workspace` name match (case-insensitive)
   *   3. Longest / most-specific `cwd` directory prefix match
   */
  assignSessions(
    records: StoredProjectRecord[],
    sessions: ProjectSessionSummaryInput[],
  ): { byProjectId: Map<string, ProjectSessionSummaryInput[]>; unassigned: ProjectSessionSummaryInput[] } {
    const activeProjects = records.filter((r) => !r.archived);
    const byProjectId = new Map<string, ProjectSessionSummaryInput[]>();
    for (const r of records) byProjectId.set(r.id, []);

    const explicitOwner = new Map<string, string>();
    const workspaceOwner = new Map<string, string>();
    const cwdOwners: Array<{ id: string; normCwd: string }> = [];

    for (const project of activeProjects) {
      if (project.sessionIds) {
        for (const sid of project.sessionIds) {
          if (!explicitOwner.has(sid)) explicitOwner.set(sid, project.id);
        }
      }
      const ws = project.workspace?.trim().toLowerCase();
      if (ws && !workspaceOwner.has(ws)) {
        workspaceOwner.set(ws, project.id);
      }
      if (project.cwd) {
        const normCwd = this.normalizeForCompare(project.cwd);
        if (normCwd) cwdOwners.push({ id: project.id, normCwd });
      }
    }
    cwdOwners.sort((lhs, rhs) => rhs.normCwd.length - lhs.normCwd.length);

    const unassigned: ProjectSessionSummaryInput[] = [];
    for (const session of sessions) {
      let ownerId = explicitOwner.get(session.sessionId);
      if (!ownerId && session.workspace) {
        ownerId = workspaceOwner.get(session.workspace.trim().toLowerCase());
      }
      if (!ownerId && session.cwd) {
        const candidate = this.normalizeForCompare(session.cwd);
        if (candidate) {
          const match = cwdOwners.find(
            ({ normCwd }) => candidate === normCwd || candidate.startsWith(`${normCwd}/`),
          );
          ownerId = match?.id;
        }
      }
      if (ownerId) {
        byProjectId.get(ownerId)?.push(session);
      } else {
        unassigned.push(session);
      }
    }
    return { byProjectId, unassigned };
  }

  matchSessions(
    record: Pick<StoredProjectRecord, 'cwd' | 'workspace' | 'sessionIds'>,
    sessions: ProjectSessionSummaryInput[],
  ): ProjectSessionSummaryInput[] {
    const explicit = new Set(record.sessionIds ?? []);
    const targetCwd = record.cwd ? this.normalizeForCompare(record.cwd) : undefined;
    const targetWorkspace = record.workspace?.trim().toLowerCase() || undefined;
    if (explicit.size === 0 && !targetCwd && !targetWorkspace) return [];
    return sessions.filter((session) => {
      if (explicit.has(session.sessionId)) return true;
      if (targetWorkspace && session.workspace) {
        if (session.workspace.trim().toLowerCase() === targetWorkspace) return true;
      }
      if (targetCwd && session.cwd) {
        const candidate = this.normalizeForCompare(session.cwd);
        if (candidate && (candidate === targetCwd || candidate.startsWith(`${targetCwd}/`))) {
          return true;
        }
      }
      return false;
    });
  }

  private enrich(
    record: StoredProjectRecord,
    matched: ProjectSessionSummaryInput[],
  ): ProjectRecord {
    let activeSessionCount = 0;
    let attentionSessionCount = 0;
    let lastActivityAt = record.updatedAt;
    const now = this.now();

    for (const session of matched) {
      const status = (session.status || '').trim().toLowerCase();
      if (WORKING_STATUSES.has(status)) {
        activeSessionCount += 1;
        lastActivityAt = Math.max(lastActivityAt, now);
      }
      if (ATTENTION_STATUSES.has(status)) {
        attentionSessionCount += 1;
        lastActivityAt = Math.max(lastActivityAt, now);
      }
      for (const ts of [session.updatedAt, session.lastSeenAt, session.completedAt, session.createdAt]) {
        if (typeof ts === 'number' && Number.isFinite(ts) && ts > lastActivityAt) {
          lastActivityAt = Math.floor(ts);
        }
      }
    }

    return {
      ...record,
      lastActivityAt,
      activeSessionCount,
      attentionSessionCount,
    };
  }

  private prepareCwd(rawCwd: string, createDirectory: boolean): { displayCwd: string; created: boolean } {
    const expanded = this.expandCwd(rawCwd);
    let created = false;
    if (existsSync(expanded)) {
      if (!statSync(expanded).isDirectory()) {
        throw new Error(`Project path is not a directory: ${rawCwd}`);
      }
    } else if (createDirectory) {
      // Directory creation is strictly confined inside projectsRoot (never arbitrary home paths)
      // and rejects hidden dotfile segments so Global/UI cannot create sensitive config dirs.
      if (!isWithinRoot(this.projectsRoot, expanded) || resolve(this.projectsRoot) === expanded) {
        throw new Error('Creating a new project directory is only allowed inside the configured projects root');
      }
      const rel = relative(resolve(this.projectsRoot), expanded);
      const segments = rel.split(sep).filter(Boolean);
      if (segments.length === 0 || segments.some((seg) => seg.startsWith('.') || seg === '..' || isSensitiveSegment(seg))) {
        throw new Error('New project directory name cannot contain hidden or invalid segments');
      }
      mkdirSync(expanded, { recursive: true });
      created = true;
    }
    return { displayCwd: this.formatDisplayCwd(expanded), created };
  }

  private normalizeForCompare(rawPath: string): string | undefined {
    const trimmed = rawPath.trim();
    if (!trimmed) return undefined;
    try {
      const expanded = trimmed === '~'
        ? resolve(this.home)
        : trimmed.startsWith('~/')
          ? resolve(this.home, trimmed.slice(2))
          : isAbsolute(trimmed)
            ? resolve(trimmed)
            : resolve(this.projectsRoot, trimmed);
      return expanded.replace(/[\\/]+$/, '').toLowerCase();
    } catch {
      return trimmed.replace(/[\\/]+$/, '').toLowerCase();
    }
  }

  private findStored(records: StoredProjectRecord[], idOrName: string): StoredProjectRecord | undefined {
    const needle = idOrName.trim();
    if (!needle) return undefined;
    const byId = records.find((item) => item.id === needle);
    if (byId) return byId;
    const lower = needle.toLowerCase();
    const byExactName = records.find((item) => item.name.toLowerCase() === lower);
    if (byExactName) return byExactName;
    const byDirBasename = records.find((item) => item.cwd && basename(item.cwd).toLowerCase() === lower);
    if (byDirBasename) return byDirBasename;
    return undefined;
  }

  private atomicWrite(records: StoredProjectRecord[]): void {
    mkdirSync(dirname(this.path), { recursive: true });
    const temp = `${this.path}.${process.pid}.${Date.now()}.tmp`;
    const payload = JSON.stringify({ version: 1, projects: records }, null, 2) + '\n';
    writeFileSync(temp, payload, { mode: 0o600 });
    renameSync(temp, this.path);
  }
}

export function normalizeIcon(raw?: string): string {
  const cleaned = (raw || '').trim().toLowerCase();
  if (!cleaned) return 'folder';
  if (ICON_SET.has(cleaned)) return cleaned;
  return ICON_ALIASES[cleaned] || 'folder';
}

export function normalizeColor(raw?: string): string {
  const cleaned = (raw || '').trim().toLowerCase();
  if (!cleaned) return 'blue';
  if (COLOR_SET.has(cleaned)) return cleaned;
  return COLOR_ALIASES[cleaned] || 'blue';
}

function parseStoredProject(value: unknown): StoredProjectRecord | undefined {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return undefined;
  const obj = value as Record<string, unknown>;
  const id = typeof obj.id === 'string' ? obj.id.trim().slice(0, 64) : '';
  const name = typeof obj.name === 'string' ? sanitizeInline(obj.name, MAX_NAME_CHARS) : '';
  if (!id || !name) return undefined;
  const createdAt = typeof obj.createdAt === 'number' && Number.isFinite(obj.createdAt) && obj.createdAt >= 0
    ? Math.floor(obj.createdAt)
    : 0;
  const updatedAt = typeof obj.updatedAt === 'number' && Number.isFinite(obj.updatedAt) && obj.updatedAt >= 0
    ? Math.floor(obj.updatedAt)
    : createdAt;
  const cwd = typeof obj.cwd === 'string' && obj.cwd.trim() ? obj.cwd.trim().slice(0, 1_024) : undefined;
  const workspace = typeof obj.workspace === 'string' && obj.workspace.trim()
    ? sanitizeInline(obj.workspace, MAX_WORKSPACE_CHARS)
    : undefined;
  const notes = typeof obj.notes === 'string' && obj.notes.trim()
    ? sanitizeMultiline(obj.notes, MAX_NOTES_CHARS)
    : undefined;
  const sessionIds = Array.isArray(obj.sessionIds) ? sanitizeSessionIds(obj.sessionIds) : [];
  return {
    id,
    name,
    icon: normalizeIcon(typeof obj.icon === 'string' ? obj.icon : undefined),
    color: normalizeColor(typeof obj.color === 'string' ? obj.color : undefined),
    pinned: Boolean(obj.pinned),
    ...(cwd ? { cwd } : {}),
    ...(workspace ? { workspace } : {}),
    ...(sessionIds.length > 0 ? { sessionIds } : {}),
    ...(notes ? { notes } : {}),
    ...(obj.archived === true ? { archived: true } : {}),
    createdAt,
    updatedAt,
  };
}

function sanitizeSessionIds(raw: unknown[]): string[] {
  const seen = new Set<string>();
  const result: string[] = [];
  for (const item of raw) {
    if (typeof item !== 'string') continue;
    const cleaned = item.replace(/[\u0000-\u001f\u007f]+/g, '').trim().slice(0, 256);
    if (!cleaned || seen.has(cleaned)) continue;
    seen.add(cleaned);
    result.push(cleaned);
    if (result.length >= MAX_PROJECTS) break;
  }
  return result;
}

function isWithinRoot(root: string, candidate: string): boolean {
  const rel = relative(resolve(root), resolve(candidate));
  return rel === '' || (rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
}

function isSensitiveSegment(segment: string): boolean {
  return SENSITIVE_PATH_SEGMENTS.some((pattern) => pattern.test(segment));
}

function sanitizeInline(value: string, maxChars: number): string {
  return value.replace(/[\u0000-\u001f\u007f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, maxChars);
}

function sanitizeMultiline(value: string, maxChars: number): string {
  return value
    .replace(/\u0000/g, '')
    .replace(/\r\n/g, '\n')
    .replace(/[\u0001-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '')
    .trim()
    .slice(0, maxChars);
}

function assertNoSecrets(text: string): void {
  if (SECRET_PATTERNS.some((pattern) => pattern.test(text))) {
    throw new Error('Refusing to store secrets, API keys, tokens, or private keys in project metadata');
  }
}
