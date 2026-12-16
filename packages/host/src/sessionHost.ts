import { existsSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, isAbsolute, join, relative, resolve, sep } from 'node:path';
import {
  HerdrCreateUnavailableError,
  type HerdrBridge,
  type HerdrSession,
} from './herdr.js';
import {
  RexCreateUnavailableError,
  type RexBridge,
  type RexSession,
} from './rex.js';

export type ExternalSessionSource = 'herdr' | 'rex';
export type SessionHostPreference = 'auto' | 'herdr' | 'rex' | 'pty';

export interface CreateExternalSessionOptions {
  label: string;
  cwd: string;
  shellCommand?: string;
  deferLaunch?: boolean;
}

export interface CreatedExternalSession {
  id: string;
  source: ExternalSessionSource;
  name: string;
  status: string;
  revision: number;
  cwd?: string;
  /** Provider-specific live session handle when the caller immediately attaches a viewer. */
  raw?: HerdrSession | RexSession;
}

/**
 * Capability contract for any external terminal multiplexer / app host
 * (Herdr today, Rex.app in the future) that can own durable interactive
 * sessions on behalf of TermBridge.
 */
export interface InteractiveSessionHostProvider {
  readonly source: ExternalSessionSource;
  readonly available: boolean;
  readonly canCreate: boolean;
  createSession(options: CreateExternalSessionOptions): Promise<CreatedExternalSession>;
  launchSession?(sessionId: string, shellCommand: string): void;
  write?(sessionId: string, data: Buffer): Promise<void>;
  isUnavailableError?(error: unknown): boolean;
}

export interface SessionHostRouter {
  /** Current effective preference (`TB_SESSION_HOST` env overrides config). */
  getPreference(): SessionHostPreference;
  /** External providers ordered according to current preference. */
  orderedProviders(): InteractiveSessionHostProvider[];
  /** True when at least one preferred external provider can create interactive sessions right now. */
  canCreateExternal(): boolean;
  /**
   * Create an interactive session on the highest-priority live external host.
   * Returns `null` when no external host is enabled/available so callers can
   * cleanly fall back to built-in PTY (`SessionManager`).
   */
  createExternalSession(options: CreateExternalSessionOptions): Promise<CreatedExternalSession | null>;
  /** Launch an interactive command inside a deferred external session. */
  launchSession(source: ExternalSessionSource, sessionId: string, shellCommand: string): void;
  /** Write raw terminal input into a session owned by an external host. */
  write(source: ExternalSessionSource, sessionId: string, data: Buffer): Promise<void>;
}

export function normalizeSessionHostPreference(value?: string): SessionHostPreference {
  const normalized = (value || '').trim().toLowerCase();
  if (normalized === 'herdr' || normalized === 'rex' || normalized === 'pty' || normalized === 'auto') {
    return normalized;
  }
  return 'auto';
}

export function resolveSessionHostPreference(
  configPreference?: SessionHostPreference,
  envValue = process.env.TB_SESSION_HOST,
): SessionHostPreference {
  if (typeof envValue === 'string' && envValue.trim().length > 0) {
    return normalizeSessionHostPreference(envValue);
  }
  return normalizeSessionHostPreference(configPreference);
}

/**
 * Resolve and validate a target working directory for Global session creation
 * (`manage_session` and `dispatch_agent`), keeping paths within the user's home
 * directory or configured projects root.
 */
export function resolveManagedCreateCwd(
  rawCwd?: string,
  options?: { home?: string; projectsRoot?: string },
): string {
  const home = options?.home || homedir();
  const projectsRoot = options?.projectsRoot || process.env.TB_BRAIN_FILES_ROOT || join(home, 'code');
  const defaultDir = existsSync(projectsRoot) ? projectsRoot : home;
  if (!rawCwd?.trim()) return defaultDir;
  const trimmed = rawCwd.trim();
  const expanded = trimmed === '~'
    ? home
    : trimmed.startsWith('~/')
      ? resolve(home, trimmed.slice(2))
      : isAbsolute(trimmed)
        ? resolve(trimmed)
        : resolve(defaultDir, trimmed);
  const within = (root: string, candidate: string): boolean => {
    const rel = relative(resolve(root), candidate);
    return rel === '' || (rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
  };
  if (!within(home, expanded) && !within(projectsRoot, expanded)) {
    throw new Error('Working directory must stay inside the user home or projects root');
  }
  if (!existsSync(expanded) || !statSync(expanded).isDirectory()) {
    throw new Error(`Working directory does not exist: ${rawCwd}`);
  }
  return expanded;
}

/**
 * Build a concise, human-readable tab/session title for Global-dispatched tasks
 * instead of leaving bare agent names like `agy` in the sidebar.
 */
export function deriveTaskSessionLabel(input: {
  title?: string;
  task: string;
  agent: string;
  cwd?: string;
}): string {
  const cleanTitle = sanitizeLabel(input.title, 60);
  if (cleanTitle) return cleanTitle;

  const firstMeaningfulLine = input.task
    .split(/\r?\n/)
    .map((line) => line.replace(/^[\s>#*\-•\d.)]+/, '').trim())
    .find((line) => line.length > 0);
  const compactTask = sanitizeLabel(firstMeaningfulLine, 36);
  if (compactTask) return compactTask;

  const dirName = input.cwd ? basename(input.cwd.replace(/[\\/]+$/, '')) : '';
  return dirName ? `${input.agent} · ${dirName}` : input.agent;
}

function sanitizeLabel(raw: string | undefined, maxChars: number): string {
  if (!raw) return '';
  const cleaned = raw
    .replace(/[\u0000-\u001f\u007f]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!cleaned) return '';
  if (cleaned.length <= maxChars) return cleaned;
  return `${cleaned.slice(0, Math.max(1, maxChars - 1)).trimEnd()}…`;
}

export function createHerdrSessionHostProvider(herdr: HerdrBridge): InteractiveSessionHostProvider {
  return {
    source: 'herdr',
    get available() {
      return herdr.available;
    },
    get canCreate() {
      return herdr.canCreate;
    },
    async createSession(options) {
      const created = await herdr.createSession(options);
      return {
        id: created.id,
        source: 'herdr',
        name: created.name,
        status: created.status,
        revision: created.revision,
        ...(created.cwd ? { cwd: created.cwd } : {}),
        raw: created,
      };
    },
    launchSession(sessionId, shellCommand) {
      const session = herdr.sessions.get(sessionId);
      if (session) herdr.launchSession(session, shellCommand);
    },
    async write(sessionId, data) {
      const session = herdr.sessions.get(sessionId);
      if (!session) throw new Error(`Herdr session ${sessionId} is not available`);
      await herdr.write(session, data);
    },
    isUnavailableError(error) {
      return error instanceof HerdrCreateUnavailableError;
    },
  };
}

export function createRexSessionHostProvider(rex: RexBridge): InteractiveSessionHostProvider {
  return {
    source: 'rex',
    get available() {
      return rex.available;
    },
    get canCreate() {
      return rex.canCreate;
    },
    async createSession(options) {
      const created = await rex.createSession(options);
      return {
        id: created.id,
        source: 'rex',
        name: created.name,
        status: created.status,
        revision: created.revision,
        ...(created.cwd ? { cwd: created.cwd } : {}),
        raw: created,
      };
    },
    launchSession(sessionId, shellCommand) {
      const session = rex.sessions.get(sessionId);
      if (session) rex.launchSession?.(session, shellCommand);
    },
    async write(sessionId, data) {
      const session = rex.sessions.get(sessionId);
      if (!session) throw new Error(`Rex session ${sessionId} is not available`);
      await rex.write(session, data);
    },
    isUnavailableError(error) {
      return error instanceof RexCreateUnavailableError;
    },
  };
}

export function createSessionHostRouter(options: {
  providers: readonly InteractiveSessionHostProvider[];
  getPreference(): SessionHostPreference;
}): SessionHostRouter {
  const bySource = new Map<ExternalSessionSource, InteractiveSessionHostProvider>(
    options.providers.map((provider) => [provider.source, provider]),
  );

  function orderedProviders(): InteractiveSessionHostProvider[] {
    const preference = normalizeSessionHostPreference(options.getPreference());
    if (preference === 'pty') return [];
    const order: ExternalSessionSource[] = preference === 'rex'
      ? ['rex', 'herdr']
      : ['herdr', 'rex'];
    return order
      .map((source) => bySource.get(source))
      .filter((provider): provider is InteractiveSessionHostProvider => Boolean(provider));
  }

  return {
    getPreference: () => normalizeSessionHostPreference(options.getPreference()),
    orderedProviders,
    canCreateExternal() {
      return orderedProviders().some((provider) => provider.canCreate);
    },
    async createExternalSession(createOptions) {
      for (const provider of orderedProviders()) {
        if (!provider.canCreate) continue;
        try {
          return await provider.createSession(createOptions);
        } catch (error) {
          if (provider.isUnavailableError?.(error)) continue;
          throw error;
        }
      }
      return null;
    },
    launchSession(source, sessionId, shellCommand) {
      bySource.get(source)?.launchSession?.(sessionId, shellCommand);
    },
    async write(source, sessionId, data) {
      const provider = bySource.get(source);
      if (!provider?.write) {
        throw new Error(`Session host ${source} does not support writing input`);
      }
      await provider.write(sessionId, data);
    },
  };
}
