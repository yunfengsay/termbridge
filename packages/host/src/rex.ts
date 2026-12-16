import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import { basename, join } from 'node:path';
import { existsSync } from 'node:fs';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import WebSocket from 'ws';
import { HerdrScrollback } from './herdrScrollback.js';
import {
  detectPaneWorkingStatus,
  extractAgentSessionFromProcesses,
  extractPanePreview,
  renderMobilePaneText,
  type HerdrAgentSessionInfo,
  type HerdrInitialView,
  type HerdrPresentation,
  type HerdrScreens,
  type HerdrViewer,
} from './herdr.js';
import {
  parseMobileTranscript,
  type MobileTranscriptSnapshot,
} from './mobileTranscript.js';
import { resolveLocalAgentTranscriptLinks, type TranscriptLink } from './agentTranscriptLinks.js';
import { CodexSessionIndex } from './codexSessionIndex.js';
import type { Osc7501BlockedKind } from './terminalProtocols.js';

const execFileAsync = promisify(execFile);

const REX_CONTROL_PROTOCOL = 'rex.control.v1';
const REX_API_REVISION = 31;
const RPC_TIMEOUT_MS = 3_500;
const CONNECT_TIMEOUT_MS = 2_500;
const WATCH_POLL_INTERVAL_MS = 280;
const PROCESS_PROBE_TTL_MS = 10_000;
const MAX_FORMAT_BYTES = 262_144;
const MAX_PREVIEW_BYTES = 65_536;
const REDRAW = '\x1b[2J\x1b[H';
const PROCESS_INFO_SOURCE = 'rex:process_info';
const CODEX_INDEX_SOURCE = 'rex:codex_index';
const OSC7577_RESUME_SOURCE = 'rex:osc7577';

const GENERIC_BLOCK_LABELS = new Set([
  'shell', 'zsh', 'bash', 'sh', 'fish', 'login', 'terminal', 'default', '',
]);

const KNOWN_AGENT_ALIASES: Record<string, string> = {
  codex: 'codex',
  'codex-cli': 'codex',
  claude: 'claude',
  'claude-code': 'claude',
  agy: 'agy',
  antigravity: 'agy',
  'antigravity-cli': 'agy',
  opencode: 'opencode',
  aider: 'aider',
  gemini: 'gemini',
};

interface RexSessionSummary {
  session_id: string;
  label?: string;
}

interface RexBlockSummary {
  block_id: string;
  label?: string;
  creator_name?: string;
  flavor?: string;
  host_id?: string;
  owner?: string;
}

interface RexLayerView {
  layer_id: string;
  blocks?: RexBlockSummary[];
}

interface RexWindowView {
  window_id: string;
  label?: string;
  focused_block_id?: string;
  layers?: RexLayerView[];
}

interface RexSessionView {
  revision?: number;
  session_id: string;
  label?: string;
  active_window_id?: string;
  windows?: RexWindowView[];
}

interface RexProcessEntry {
  pid?: number;
  user_id?: number;
  user?: string;
  name?: string;
  path?: string;
  invoked_path?: string;
  argv0?: string;
  script?: string;
  cwd?: string;
}

interface RexProcessResult {
  last_exit?: { exit_code?: number; error?: string } | null;
  child?: RexProcessEntry | null;
  foreground?: RexProcessEntry | null;
  ancestors?: RexProcessEntry[] | null;
  home?: string;
}

interface RexProgramStatusRecord {
  id?: string;
  state?: string;
  kind?: string;
  progress?: number | null;
  app?: string;
  effective_app?: string;
  title?: string;
  msg?: string;
  owner?: { pid: number; name: string } | null;
  updated_at?: string;
}

interface RexProgramStatusResult {
  records?: RexProgramStatusRecord[];
}

export interface RexProgramResumeRecord {
  owner?: { pid: number; name?: string } | null;
  program?: string;
  cwd?: string;
  reported_at?: string;
  chosen?: boolean;
  trusted?: boolean;
  rule?: string;
  untrusted_reason?: string;
  /** Sensitive: may contain flag tokens; never log or persist to client/history. */
  command?: string[];
}

interface RexProgramResumeResult {
  records?: RexProgramResumeRecord[];
}

interface RexSizeResult {
  columns?: number;
  rows?: number;
}

interface RexFormatResult {
  content?: string;
  id?: number;
  eof?: boolean;
  total?: number;
}

export interface RexSession {
  id: string;
  /** Rex terminal block ID (e.g. `block:01a2...`). */
  paneId: string;
  /** Parent Rex session ID (e.g. `session:01a2...`). */
  rexSessionId: string;
  /** Parent Rex window ID (e.g. `window:01a2...`). */
  windowId: string;
  workspaceId: string;
  workspace: string;
  name: string;
  terminalTitle?: string;
  command: string;
  cwd?: string;
  agent?: string;
  /** Program reported by Rex's verified OSC 7577 Program Resume record (safe metadata). */
  resumeProgram?: string;
  foregroundPid?: number;
  foregroundName?: string;
  agentSessionId?: string;
  agentSessionRef?: HerdrAgentSessionInfo;
  status: string;
  statusKind?: Osc7501BlockedKind;
  progress?: number;
  statusTitle?: string;
  statusMessage?: string;
  statusApp?: string;
  completedAt?: number;
  cols: number;
  rows: number;
  createdAt: number;
  revision: number;
  liveWorking?: boolean;
  lastScreenCheckAt?: number;
  lastInputAt?: number;
  viewers: HerdrViewer[];
  watching: boolean;
  lastScreen?: string;
  preview?: string;
  previewRevision?: number;
  previewFingerprint?: string;
  context?: string;
  contextRevision?: number;
  contextFingerprint?: string;
}

export interface RexBridgeOptions {
  socketPath?: string;
  /** Overridable home directory for tests. */
  home?: string;
  onScrollError?: (session: RexSession, viewer: HerdrViewer) => void;
  onTerminalOutput?: (session: RexSession, viewer: HerdrViewer, data: Buffer) => void;
  onOutput: (session: RexSession, screens: HerdrScreens) => void;
  onExit: (session: RexSession) => void;
  /** Called (debounced) when Rex pushes a session/block lifecycle or status event. */
  onActivity?: () => void;
  log?: (message: string) => void;
  resolveTranscriptLinks?: (session: RexSession) => Promise<TranscriptLink[]>;
  watchPollIntervalMs?: number;
}

interface PendingRpc {
  resolve: (payload: Record<string, unknown>) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

export function defaultRexSocketPath(
  platform: NodeJS.Platform = process.platform,
  home: string = os.homedir(),
  env: NodeJS.ProcessEnv = process.env,
): string {
  if (env.TB_REX_SOCKET?.trim()) return env.TB_REX_SOCKET.trim();
  if (platform === 'darwin') {
    return join(home, 'Library', 'Application Support', 'rex', 'server.sock');
  }
  const runtimeCandidate = env.XDG_RUNTIME_DIR ? join(env.XDG_RUNTIME_DIR, 'rex', 'server.sock') : undefined;
  const dataCandidate = join(env.XDG_DATA_HOME || join(home, '.local', 'share'), 'rex', 'server.sock');
  if (runtimeCandidate && existsSync(runtimeCandidate)) return runtimeCandidate;
  if (existsSync(dataCandidate)) return dataCandidate;
  return runtimeCandidate || dataCandidate;
}

export function rexSessionId(blockId: string): string {
  return `rex:${blockId}`;
}

export function effectiveRexStatus(session: Pick<RexSession, 'status' | 'liveWorking'>): string {
  if (session.status === 'waiting_approval' || session.status === 'blocked' || session.status === 'error') {
    return session.status;
  }
  if (session.liveWorking && (session.status === 'done' || session.status === 'idle' || session.status === 'unknown')) {
    return 'working';
  }
  return session.status;
}

function nonEmpty(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function normalizeAgentToken(raw: string | undefined): string | undefined {
  if (!raw) return undefined;
  const cleaned = basename(raw.replace(/^-+/, '').trim()).toLowerCase();
  if (!cleaned) return undefined;
  if (KNOWN_AGENT_ALIASES[cleaned]) return KNOWN_AGENT_ALIASES[cleaned];
  for (const [alias, canonical] of Object.entries(KNOWN_AGENT_ALIASES)) {
    if (cleaned === alias || cleaned.startsWith(`${alias}-`) || cleaned.startsWith(`${alias}.`)) {
      return canonical;
    }
  }
  return undefined;
}

export interface ResolvedRexResumeIdentity {
  program?: string;
  agent?: string;
  cwd?: string;
  sessionRef?: HerdrAgentSessionInfo;
}

/**
 * Consume Rex's OSC 7577 (`program_resume_records`) as Tier-1 protocol authority
 * for Agent identity and session ID. Never logs `record.command` (may carry secrets).
 */
export function extractRexResumeIdentity(
  records: readonly RexProgramResumeRecord[] | undefined,
): ResolvedRexResumeIdentity | undefined {
  if (!records || records.length === 0) return undefined;
  const chosen = records.find((rec) => rec.chosen === true) ?? records[0];
  if (!chosen) return undefined;
  const rawProgram = nonEmpty(chosen.program)
    || nonEmpty(chosen.owner?.name)
    || (Array.isArray(chosen.command) && chosen.command.length > 0 ? nonEmpty(chosen.command[0]) : undefined);
  const program = rawProgram ? basename(rawProgram.replace(/\\/g, '/')) : undefined;
  const agent = normalizeAgentToken(program)
    || normalizeAgentToken(chosen.rule)
    || normalizeAgentToken(chosen.owner?.name);
  const cwd = nonEmpty(chosen.cwd);

  let sessionRef: HerdrAgentSessionInfo | undefined;
  if (agent && Array.isArray(chosen.command) && chosen.command.length > 0) {
    const argv = chosen.command.filter((part): part is string => typeof part === 'string' && part.length > 0);
    if (argv.length > 0) {
      const derived = extractAgentSessionFromProcesses(agent, [
        {
          pid: chosen.owner?.pid,
          name: chosen.owner?.name || program || agent,
          argv0: argv[0],
          argv,
          cwd,
        },
      ]);
      if (derived) {
        sessionRef = { ...derived, source: OSC7577_RESUME_SOURCE };
      }
    }
  }
  return {
    ...(program ? { program } : {}),
    ...(agent ? { agent } : {}),
    ...(cwd ? { cwd } : {}),
    ...(sessionRef ? { sessionRef } : {}),
  };
}

export function detectRexAgent(input: {
  statusApp?: string;
  resumeProgram?: string;
  process?: RexProcessResult;
  blockLabel?: string;
  terminalTitle?: string;
}): string | undefined {
  const fromStatus = normalizeAgentToken(input.statusApp);
  if (fromStatus) return fromStatus;

  const fromResume = normalizeAgentToken(input.resumeProgram);
  if (fromResume) return fromResume;

  const fg = input.process?.foreground;
  for (const candidate of [fg?.script, fg?.invoked_path, fg?.argv0, fg?.name, fg?.path]) {
    const matched = normalizeAgentToken(candidate);
    if (matched) return matched;
  }

  for (const ancestor of input.process?.ancestors ?? []) {
    for (const candidate of [ancestor.script, ancestor.invoked_path, ancestor.argv0, ancestor.name, ancestor.path]) {
      const matched = normalizeAgentToken(candidate);
      if (matched) return matched;
    }
  }

  const fromLabel = normalizeAgentToken(input.blockLabel);
  if (fromLabel) return fromLabel;

  const titleLower = (input.terminalTitle || '').toLowerCase();
  if (titleLower.includes('claude code') || /\bclaude\b/.test(titleLower)) return 'claude';
  if (/\bcodex\b/.test(titleLower)) return 'codex';
  if (/\bagy\b|antigravity/.test(titleLower)) return 'agy';
  return undefined;
}

export interface NormalizedRexProgramStatus {
  status: string;
  statusKind?: Osc7501BlockedKind;
  progress?: number;
  statusTitle?: string;
  statusMessage?: string;
  statusApp?: string;
  preview?: string;
  completedAt?: number;
  hasRecords: boolean;
}

const STATUS_RANK: Record<string, number> = {
  waiting_approval: 6,
  blocked: 5,
  error: 4,
  working: 3,
  done: 2,
  idle: 1,
};

export function normalizeRexProgramStatus(
  records: RexProgramStatusRecord[] | undefined,
  previous?: Pick<RexSession, 'status' | 'completedAt'>,
): NormalizedRexProgramStatus {
  if (!records || records.length === 0) {
    return { status: 'idle', hasRecords: false };
  }

  let best: {
    status: string;
    rank: number;
    updatedAt: number;
    kind?: Osc7501BlockedKind;
    progress?: number;
    title?: string;
    msg?: string;
    app?: string;
  } | undefined;

  for (const rec of records) {
    const rawState = rec.state || 'idle';
    const rawKind = rec.kind === 'permission' || rec.kind === 'question' || rec.kind === 'auth'
      ? rec.kind
      : undefined;
    let normalized = 'idle';
    if (rawState === 'blocked') {
      normalized = rawKind === 'permission' ? 'waiting_approval' : 'blocked';
    } else if (rawState === 'error' || rawState === 'working' || rawState === 'done' || rawState === 'idle') {
      normalized = rawState;
    }
    const rank = STATUS_RANK[normalized] ?? 1;
    const parsedTime = rec.updated_at ? Date.parse(rec.updated_at) : NaN;
    const updatedAt = Number.isFinite(parsedTime) ? parsedTime : Date.now();
    const progress = typeof rec.progress === 'number' && rec.progress >= 0 && rec.progress <= 100
      ? Math.round(rec.progress)
      : undefined;
    const app = nonEmpty(rec.effective_app) || nonEmpty(rec.app);
    const title = nonEmpty(rec.title)?.slice(0, 192);
    const msg = nonEmpty(rec.msg)?.slice(0, 240);

    if (!best || rank > best.rank || (rank === best.rank && updatedAt >= best.updatedAt)) {
      best = { status: normalized, rank, updatedAt, kind: rawKind, progress, title, msg, app };
    }
  }

  if (!best) return { status: 'idle', hasRecords: false };

  const completedAt = best.status === 'done'
    ? (previous?.status === 'done' && previous.completedAt ? previous.completedAt : best.updatedAt)
    : undefined;
  const preview = best.msg || best.title;

  return {
    status: best.status,
    ...(best.kind ? { statusKind: best.kind } : {}),
    ...(best.progress !== undefined ? { progress: best.progress } : {}),
    ...(best.title ? { statusTitle: best.title } : {}),
    ...(best.msg ? { statusMessage: best.msg } : {}),
    ...(best.app ? { statusApp: best.app.slice(0, 32) } : {}),
    ...(preview ? { preview } : {}),
    ...(completedAt !== undefined ? { completedAt } : {}),
    hasRecords: true,
  };
}

function splitPosixArgs(commandLine: string): string[] {
  const out: string[] = [];
  let current = '';
  let quote: '"' | "'" | null = null;
  let escape = false;
  for (let i = 0; i < commandLine.length; i += 1) {
    const ch = commandLine[i]!;
    if (escape) { current += ch; escape = false; continue; }
    if (ch === '\\' && quote !== "'") { escape = true; continue; }
    if (quote) {
      if (ch === quote) quote = null;
      else current += ch;
      continue;
    }
    if (ch === '"' || ch === "'") { quote = ch; continue; }
    if (/\s/.test(ch)) {
      if (current) { out.push(current); current = ''; }
      continue;
    }
    current += ch;
  }
  if (current) out.push(current);
  return out;
}

export class RexCreateUnavailableError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'RexCreateUnavailableError';
  }
}

export interface CreateRexSessionOptions {
  label: string;
  cwd?: string;
  shellCommand?: string;
  deferLaunch?: boolean;
}

export class RexBridge {
  readonly sessions = new Map<string, RexSession>();
  private readonly socketPath: string;
  private readonly enabled: boolean;
  private readonly codexIndex: CodexSessionIndex;
  private readonly watchPollIntervalMs: number;
  private readonly inputTails = new Map<string, Promise<void>>();
  private readonly watcherWakeups = new Map<string, () => void>();
  private readonly processSessionCache = new Map<
    string,
    { agent: string; pid?: number; terminalTitle?: string; session?: HerdrAgentSessionInfo; at: number }
  >();
  private ws?: WebSocket;
  private connecting?: Promise<WebSocket>;
  private reqCounter = 0;
  private readonly pending = new Map<string, PendingRpc>();
  private announced = false;
  private closed = false;
  private activityDebounce?: ReturnType<typeof setTimeout>;
  private serverVersion?: string;

  constructor(private readonly opts: RexBridgeOptions) {
    this.socketPath = opts.socketPath || defaultRexSocketPath(process.platform, opts.home);
    this.enabled = !/^(0|off|false)$/i.test(process.env.TB_REX || 'auto');
    this.codexIndex = new CodexSessionIndex(opts.home);
    this.watchPollIntervalMs = Math.max(80, opts.watchPollIntervalMs ?? WATCH_POLL_INTERVAL_MS);
  }

  get available(): boolean {
    return this.enabled && !this.closed && existsSync(this.socketPath);
  }

  /**
   * Rex terminal block creation extension point for `SessionHostRouter`.
   * Flip to `this.available` once Rex's control-socket creation RPC is implemented
   * in `createSession()`, which automatically unlocks Rex across `session_create`,
   * `manage_session(action="create")`, and Global `dispatch_agent`.
   */
  get canCreate(): boolean {
    return false;
  }

  async createSession(_options: CreateRexSessionOptions): Promise<RexSession> {
    throw new RexCreateUnavailableError('Rex session creation is not yet implemented');
  }

  launchSession(_session: RexSession, _shellCommand: string): void {
    // Reserved for deferred launch once Rex session creation is implemented.
  }

  async init(): Promise<void> {
    if (!this.enabled) {
      this.opts.log?.('[host] Rex discovery disabled (TB_REX=off)');
      return;
    }
    if (!existsSync(this.socketPath)) return;
    try {
      await this.refresh();
    } catch (error) {
      this.opts.log?.(`[host] Rex not detected at ${this.socketPath}: ${(error as Error).message}`);
    }
  }

  closeConnection(): void {
    this.closed = true;
    if (this.activityDebounce) {
      clearTimeout(this.activityDebounce);
      this.activityDebounce = undefined;
    }
    for (const session of this.sessions.values()) {
      for (const viewer of session.viewers) viewer.history?.close();
    }
    for (const wake of this.watcherWakeups.values()) wake();
    this.watcherWakeups.clear();
    this.dropSocket(new Error('Rex bridge closed'));
  }

  private dropSocket(reason: Error): void {
    const socket = this.ws;
    this.ws = undefined;
    this.connecting = undefined;
    for (const [id, item] of this.pending) {
      clearTimeout(item.timer);
      item.reject(reason);
      this.pending.delete(id);
    }
    if (socket) {
      try { socket.terminate(); } catch { /* noop */ }
    }
  }

  private ensureSocket(): Promise<WebSocket> {
    if (!this.enabled || this.closed) {
      return Promise.reject(new Error('Rex discovery disabled'));
    }
    if (!existsSync(this.socketPath)) {
      return Promise.reject(new Error(`Rex socket not found at ${this.socketPath}`));
    }
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      return Promise.resolve(this.ws);
    }
    if (this.connecting) return this.connecting;

    this.connecting = new Promise<WebSocket>((resolve, reject) => {
      const agent = new http.Agent({ keepAlive: false });
      agent.createConnection = () => net.createConnection(this.socketPath);
      const ws = new WebSocket('ws://rex/api/control', [REX_CONTROL_PROTOCOL], {
        agent,
        handshakeTimeout: CONNECT_TIMEOUT_MS,
      });
      let settled = false;
      const failConnect = (err: Error) => {
        if (settled) return;
        settled = true;
        clearTimeout(connectTimer);
        this.connecting = undefined;
        if (this.ws === ws) this.ws = undefined;
        try { ws.terminate(); } catch { /* noop */ }
        try { agent.destroy(); } catch { /* noop */ }
        reject(err);
      };
      const connectTimer = setTimeout(() => {
        failConnect(new Error('Rex control handshake timed out'));
      }, CONNECT_TIMEOUT_MS);
      connectTimer.unref?.();

      ws.on('open', () => {
        try {
          ws.send(JSON.stringify({
            type: 'hello',
            protocol: REX_CONTROL_PROTOCOL,
            api_revision: REX_API_REVISION,
          }));
        } catch (error) {
          failConnect(error as Error);
        }
      });

      ws.on('message', (raw) => {
        let msg: Record<string, unknown>;
        try {
          msg = JSON.parse(raw.toString('utf8')) as Record<string, unknown>;
        } catch {
          return;
        }
        const type = msg.type;
        if (type === 'welcome') {
          if (!settled) {
            settled = true;
            clearTimeout(connectTimer);
            this.ws = ws;
            this.connecting = undefined;
            // Subscribe to server-wide events on the same persistent control connection.
            void this.requestOn(ws, 'session.attach_all', { event_scope: 'all' }, 2_000).catch(() => undefined);
            resolve(ws);
          }
          return;
        }
        if (type === 'response') {
          const id = typeof msg.id === 'string' ? msg.id : '';
          const entry = this.pending.get(id);
          if (entry) {
            this.pending.delete(id);
            clearTimeout(entry.timer);
            entry.resolve((msg.payload as Record<string, unknown>) || {});
          }
          return;
        }
        if (type === 'error') {
          const id = typeof msg.id === 'string' ? msg.id : '';
          const entry = this.pending.get(id);
          const errPayload = (msg.payload as Record<string, unknown> | undefined) ?? msg;
          const code = typeof errPayload.code === 'string' ? errPayload.code : 'rex_error';
          const message = typeof errPayload.message === 'string' ? errPayload.message : code;
          if (entry) {
            this.pending.delete(id);
            clearTimeout(entry.timer);
            entry.reject(new Error(`${code}: ${message}`));
          }
          return;
        }
        if (type === 'event') {
          this.handlePushEvent(msg.payload as Record<string, unknown> | undefined);
        }
      });

      ws.on('error', (error) => {
        if (!settled) failConnect(error as Error);
        else this.dropSocket(error as Error);
      });

      ws.on('close', () => {
        try { agent.destroy(); } catch { /* noop */ }
        if (!settled) failConnect(new Error('Rex control socket closed before welcome'));
        else if (this.ws === ws) this.dropSocket(new Error('Rex control socket closed'));
      });
    });

    return this.connecting;
  }

  private handlePushEvent(payload: Record<string, unknown> | undefined): void {
    if (!payload || typeof payload !== 'object') return;
    const outerType = payload.type;
    if (outerType === 'session_created' || outerType === 'session_destroyed') {
      this.scheduleActivityNotify();
      return;
    }
    if (outerType === 'session_event') {
      const inner = payload.payload as {
        session_id?: string;
        event?: { type?: string; payload?: Record<string, unknown> };
      } | undefined;
      const evtType = inner?.event?.type;
      const evtPayload = inner?.event?.payload;
      if (evtType === 'block_event') {
        const blockId = typeof evtPayload?.block_id === 'string' ? evtPayload.block_id : undefined;
        const name = typeof evtPayload?.name === 'string' ? evtPayload.name : undefined;
        if (blockId) {
          const id = rexSessionId(blockId);
          const session = this.sessions.get(id);
          if (session) {
            session.revision += 1;
            this.nudgeWatcher(id);
          }
        }
        if (
          name === 'program_status_changed'
          || name === 'program_resume_changed'
          || name === 'process_changed'
          || name === 'title_changed'
          || name === 'pwd_changed'
        ) {
          if (blockId && (name === 'program_resume_changed' || name === 'process_changed')) {
            this.processSessionCache.delete(blockId);
          }
          this.scheduleActivityNotify();
        }
      } else if (evtType === 'block_closed' || evtType === 'session_view_changed') {
        this.scheduleActivityNotify();
      }
    }
  }

  private scheduleActivityNotify(): void {
    if (!this.opts.onActivity || this.closed) return;
    if (this.activityDebounce) return;
    this.activityDebounce = setTimeout(() => {
      this.activityDebounce = undefined;
      this.opts.onActivity?.();
    }, 250);
    this.activityDebounce.unref?.();
  }

  private nudgeWatcher(sessionId: string): void {
    const wake = this.watcherWakeups.get(sessionId);
    if (wake) {
      this.watcherWakeups.delete(sessionId);
      wake();
    }
  }

  private requestOn(
    ws: WebSocket,
    method: string,
    payload: Record<string, unknown>,
    timeoutMs: number,
  ): Promise<Record<string, unknown>> {
    return new Promise((resolve, reject) => {
      if (ws.readyState !== WebSocket.OPEN) {
        reject(new Error('Rex control socket not open'));
        return;
      }
      const id = `tb-${++this.reqCounter}`;
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`Rex RPC ${method} timed out`));
        }
      }, timeoutMs);
      timer.unref?.();
      this.pending.set(id, { resolve, reject, timer });
      try {
        ws.send(JSON.stringify({ type: 'request', id, method, payload }));
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error as Error);
      }
    });
  }

  async request(
    method: string,
    payload: Record<string, unknown> = {},
    timeoutMs = RPC_TIMEOUT_MS,
  ): Promise<Record<string, unknown>> {
    const ws = await this.ensureSocket();
    return this.requestOn(ws, method, payload, timeoutMs);
  }

  private callBlock(
    sessionId: string,
    blockId: string,
    method: string,
    args: Record<string, unknown> = {},
    timeoutMs = RPC_TIMEOUT_MS,
  ): Promise<Record<string, unknown>> {
    return this.request(method, { session_id: sessionId, block_id: blockId, args }, timeoutMs);
  }

  /** Refresh all live Rex terminal blocks from the local Rex Server. */
  async refresh(): Promise<RexSession[]> {
    if (!this.enabled || this.closed || !existsSync(this.socketPath)) {
      this.clearAllSessions();
      return [];
    }

    if (!this.serverVersion) {
      const ver = await this.request('server.version', {}, 1_500).catch(() => undefined);
      if (ver && typeof ver.rex_version === 'string') {
        this.serverVersion = ver.rex_version;
      }
    }

    const listResp = await this.request('session.list', {}, 2_000);
    const rexSessions = Array.isArray(listResp.sessions) ? (listResp.sessions as RexSessionSummary[]) : [];

    const views = await Promise.all(
      rexSessions.map(async (rs) => {
        try {
          return await this.request('session.view', { session_id: rs.session_id }, 2_000) as unknown as RexSessionView;
        } catch {
          return undefined;
        }
      }),
    );

    interface DiscoveredBlock {
      rexSessionId: string;
      rexSessionLabel: string;
      windowId: string;
      windowLabel?: string;
      revision: number;
      block: RexBlockSummary;
    }

    const discovered: DiscoveredBlock[] = [];
    for (const view of views) {
      if (!view || !view.session_id) continue;
      const rexLabel = nonEmpty(view.label) || view.session_id;
      const viewRev = typeof view.revision === 'number' ? view.revision : 1;
      for (const win of view.windows ?? []) {
        for (const layer of win.layers ?? []) {
          for (const block of layer.blocks ?? []) {
            if (block.creator_name !== 'com.superlogical.terminal' || !block.block_id) continue;
            discovered.push({
              rexSessionId: view.session_id,
              rexSessionLabel: rexLabel,
              windowId: win.window_id,
              windowLabel: nonEmpty(win.label),
              revision: viewRev,
              block,
            });
          }
        }
      }
    }

    const metaList = await Promise.all(
      discovered.map(async (item) => {
        const sid = item.rexSessionId;
        const bid = item.block.block_id;
        const [procRes, pwdRes, titleRes, statusRes, sizeRes, resumeRes] = await Promise.allSettled([
          this.callBlock(sid, bid, 'com.superlogical.terminal.process', {}, 1_500),
          this.callBlock(sid, bid, 'com.superlogical.terminal.pwd', {}, 1_500),
          this.callBlock(sid, bid, 'com.superlogical.terminal.title', {}, 1_500),
          this.callBlock(sid, bid, 'com.superlogical.terminal.program_status', {}, 1_500),
          this.callBlock(sid, bid, 'com.superlogical.terminal.size', {}, 1_500),
          this.callBlock(sid, bid, 'com.superlogical.terminal.program_resume_records', {}, 1_500),
        ]);
        return {
          proc: procRes.status === 'fulfilled' ? (procRes.value as unknown as RexProcessResult) : undefined,
          pwd: pwdRes.status === 'fulfilled' ? (pwdRes.value as { path?: string; uri?: string }) : undefined,
          title: titleRes.status === 'fulfilled' ? (titleRes.value as { title?: string }) : undefined,
          programStatus: statusRes.status === 'fulfilled' ? (statusRes.value as unknown as RexProgramStatusResult) : undefined,
          size: sizeRes.status === 'fulfilled' ? (sizeRes.value as unknown as RexSizeResult) : undefined,
          programResume: resumeRes.status === 'fulfilled' ? (resumeRes.value as unknown as RexProgramResumeResult) : undefined,
        };
      }),
    );

    const seen = new Set<string>();
    const toProbe: RexSession[] = [];
    const now = Date.now();

    for (let i = 0; i < discovered.length; i += 1) {
      const item = discovered[i]!;
      const meta = metaList[i]!;
      const id = rexSessionId(item.block.block_id);
      seen.add(id);
      const previous = this.sessions.get(id);

      const resumeIdentity = extractRexResumeIdentity(meta.programResume?.records);
      const cwd = nonEmpty(meta.proc?.foreground?.cwd)
        || nonEmpty(meta.pwd?.path)
        || resumeIdentity?.cwd
        || previous?.cwd;
      const terminalTitle = nonEmpty(meta.title?.title);
      const blockLabel = nonEmpty(item.block.label);
      const workspace = item.rexSessionLabel || (cwd ? basename(cwd) : item.rexSessionId);

      const normStatus = normalizeRexProgramStatus(meta.programStatus?.records, previous);
      const agent = detectRexAgent({
        statusApp: normStatus.statusApp,
        resumeProgram: resumeIdentity?.agent ?? resumeIdentity?.program,
        process: meta.proc,
        blockLabel,
        terminalTitle,
      });

      const fgName = nonEmpty(meta.proc?.foreground?.name);
      const fgPid = typeof meta.proc?.foreground?.pid === 'number' ? meta.proc.foreground.pid : undefined;
      const meaningfulLabel = blockLabel && !GENERIC_BLOCK_LABELS.has(blockLabel.toLowerCase())
        ? blockLabel
        : undefined;
      const meaningfulTitle = terminalTitle && !/^[^@\s]+@[^:\s]+:/.test(terminalTitle)
        ? terminalTitle
        : undefined;
      const name = meaningfulLabel || meaningfulTitle || (agent ? `${workspace} · ${agent}` : workspace);
      const command = `${workspace} · ${meaningfulLabel || agent || fgName || blockLabel || 'shell'}`;

      const cols = typeof meta.size?.columns === 'number' && meta.size.columns > 0 ? meta.size.columns : (previous?.cols ?? 80);
      const rows = typeof meta.size?.rows === 'number' && meta.size.rows > 0 ? meta.size.rows : (previous?.rows ?? 24);

      let status = normStatus.status;
      if (!normStatus.hasRecords) {
        if (meta.proc?.last_exit && meta.proc.last_exit.exit_code && meta.proc.last_exit.exit_code !== 0) {
          status = 'error';
        } else if (previous?.liveWorking) {
          status = 'working';
        } else {
          status = 'idle';
        }
      }

      const session: RexSession = previous || {
        id,
        paneId: item.block.block_id,
        rexSessionId: item.rexSessionId,
        windowId: item.windowId,
        workspaceId: item.rexSessionId,
        workspace,
        name,
        command,
        cwd,
        agent,
        foregroundPid: fgPid,
        foregroundName: fgName,
        status,
        cols,
        rows,
        createdAt: now,
        revision: item.revision,
        viewers: [],
        watching: false,
      };

      session.paneId = item.block.block_id;
      session.rexSessionId = item.rexSessionId;
      session.windowId = item.windowId;
      session.workspaceId = item.rexSessionId;
      session.workspace = workspace;
      session.name = name;
      session.terminalTitle = terminalTitle;
      session.command = command;
      session.cwd = cwd;
      session.agent = agent;
      session.resumeProgram = resumeIdentity?.program;
      session.foregroundPid = fgPid;
      session.foregroundName = fgName;
      session.status = status;
      session.statusKind = normStatus.statusKind;
      session.progress = normStatus.progress;
      session.statusTitle = normStatus.statusTitle;
      session.statusMessage = normStatus.statusMessage;
      session.statusApp = normStatus.statusApp;
      session.completedAt = normStatus.completedAt;
      if (normStatus.preview) {
        session.preview = normStatus.preview;
      }
      session.cols = cols;
      session.rows = rows;
      session.revision = Math.max(session.revision, item.revision);

      // Protocol-first identity: prefer verified OSC 7577 `program_resume_records`
      // before falling back to process argv or Codex session_index probing.
      const normalizedAgent = agent?.trim().toLowerCase();
      if (resumeIdentity?.sessionRef) {
        session.agentSessionRef = resumeIdentity.sessionRef;
        session.agentSessionId = resumeIdentity.sessionRef.value;
        this.processSessionCache.delete(session.paneId);
      } else if (normalizedAgent === 'codex' || normalizedAgent === 'claude' || normalizedAgent === 'agy') {
        const cached = this.processSessionCache.get(session.paneId);
        const matches = cached
          && cached.agent === normalizedAgent
          && cached.pid === fgPid
          && cached.terminalTitle === terminalTitle;
        if (matches && now - cached.at < PROCESS_PROBE_TTL_MS) {
          session.agentSessionRef = cached.session;
          session.agentSessionId = cached.session?.value;
        } else {
          toProbe.push(session);
        }
      } else {
        this.processSessionCache.delete(session.paneId);
        session.agentSessionRef = undefined;
        session.agentSessionId = undefined;
      }

      this.sessions.set(id, session);
    }

    for (const [id, session] of this.sessions) {
      if (seen.has(id)) continue;
      this.sessions.delete(id);
      this.processSessionCache.delete(session.paneId);
      this.nudgeWatcher(id);
      for (const viewer of session.viewers) viewer.history?.close();
      if (session.viewers.length) this.opts.onExit(session);
    }

    if (toProbe.length > 0) {
      await Promise.allSettled(toProbe.map((s) => this.probeAgentSessionFromProcess(s)));
      const unresolvedCodex = toProbe.filter(
        (s) => s.agent?.trim().toLowerCase() === 'codex' && !s.agentSessionId,
      );
      if (unresolvedCodex.length > 0) {
        await Promise.allSettled(unresolvedCodex.map((s) => this.probeCodexSessionFromIndex(s)));
      }
    }

    if (!this.announced) {
      this.announced = true;
      this.opts.log?.(
        `[host] Rex ${this.serverVersion ?? 'server'} detected: ${rexSessions.length} sessions, ${discovered.length} terminal blocks via ${this.socketPath}`,
      );
    }

    return [...this.sessions.values()];
  }

  private clearAllSessions(): void {
    if (this.sessions.size === 0) return;
    for (const [id, session] of this.sessions) {
      this.sessions.delete(id);
      this.processSessionCache.delete(session.paneId);
      this.nudgeWatcher(id);
      for (const viewer of session.viewers) viewer.history?.close();
      if (session.viewers.length) this.opts.onExit(session);
    }
  }

  async probeAgentSession(session: RexSession): Promise<HerdrAgentSessionInfo | undefined> {
    if (!this.available) return undefined;
    const normalizedAgent = session.agent?.trim().toLowerCase();
    if (normalizedAgent !== 'codex' && normalizedAgent !== 'claude' && normalizedAgent !== 'agy') {
      return undefined;
    }
    // Tier 1: OSC 7577 `program_resume_records` from Rex Server.
    try {
      const resumeRes = await this.callBlock(
        session.rexSessionId,
        session.paneId,
        'com.superlogical.terminal.program_resume_records',
        {},
        1_500,
      ) as unknown as RexProgramResumeResult;
      const resumeIdentity = extractRexResumeIdentity(resumeRes.records);
      if (resumeIdentity?.sessionRef) {
        session.agentSessionRef = resumeIdentity.sessionRef;
        session.agentSessionId = resumeIdentity.sessionRef.value;
        return resumeIdentity.sessionRef;
      }
    } catch {
      /* Older Rex server without program_resume_records; fall back to process probe */
    }
    const fromProcess = await this.probeAgentSessionFromProcess(session);
    if (fromProcess) return fromProcess;
    if (normalizedAgent === 'codex') {
      return this.probeCodexSessionFromIndex(session);
    }
    return undefined;
  }

  private async probeAgentSessionFromProcess(session: RexSession): Promise<HerdrAgentSessionInfo | undefined> {
    const normalizedAgent = session.agent?.trim().toLowerCase();
    if (normalizedAgent !== 'codex' && normalizedAgent !== 'claude' && normalizedAgent !== 'agy') {
      return undefined;
    }
    const pid = session.foregroundPid;
    if (!pid || !Number.isSafeInteger(pid) || pid <= 0) return undefined;
    try {
      const { stdout } = await execFileAsync('ps', ['-p', String(pid), '-o', 'args='], { timeout: 1_000 });
      const cmdline = stdout.trim();
      if (!cmdline) return undefined;
      const argv = splitPosixArgs(cmdline);
      let derived = extractAgentSessionFromProcesses(normalizedAgent, [
        { pid, name: session.foregroundName || normalizedAgent, argv0: argv[0], argv, cmdline, cwd: session.cwd },
      ]);
      if (derived) {
        derived = { ...derived, source: PROCESS_INFO_SOURCE };
      }
      if (normalizedAgent === 'codex' && derived?.value) {
        if (await this.codexIndex.contradictsPaneTitle(derived.value, session.terminalTitle)) {
          derived = undefined;
        }
      }
      this.processSessionCache.set(session.paneId, {
        agent: normalizedAgent,
        pid,
        terminalTitle: session.terminalTitle,
        session: derived,
        at: Date.now(),
      });
      if (this.sessions.get(session.id) === session) {
        session.agentSessionRef = derived;
        session.agentSessionId = derived?.value;
      }
      return derived;
    } catch {
      return undefined;
    }
  }

  private async probeCodexSessionFromIndex(session: RexSession): Promise<HerdrAgentSessionInfo | undefined> {
    if (session.agent?.trim().toLowerCase() !== 'codex') return undefined;
    const excludeIds = new Set<string>();
    for (const other of this.sessions.values()) {
      if (other.id === session.id || !other.agentSessionId) continue;
      if (other.agent?.trim().toLowerCase() === 'codex') excludeIds.add(other.agentSessionId);
    }
    const resolvedId = await this.codexIndex.resolveUniqueByTitle({
      terminalTitle: session.terminalTitle,
      cwd: session.cwd,
      excludeIds,
    });
    const derived: HerdrAgentSessionInfo | undefined = resolvedId
      ? { agent: 'codex', kind: 'id', source: CODEX_INDEX_SOURCE, value: resolvedId }
      : undefined;
    this.processSessionCache.set(session.paneId, {
      agent: 'codex',
      pid: session.foregroundPid,
      terminalTitle: session.terminalTitle,
      session: derived,
      at: Date.now(),
    });
    if (this.sessions.get(session.id) === session) {
      session.agentSessionRef = derived;
      session.agentSessionId = derived?.value;
    }
    return derived;
  }

  async addViewer(
    session: RexSession,
    clientId: number,
    sid: number,
    presentation: HerdrPresentation = 'terminal',
    mobilePatches = false,
    rows = session.rows,
  ): Promise<HerdrInitialView> {
    const mobile = presentation === 'mobile' ? await this.readMobilePresentation(session) : undefined;
    const screen = mobile?.screen ?? await this.readScreen(session);
    const viewer: HerdrViewer = { clientId, sid, presentation };
    if (presentation === 'terminal') {
      viewer.rows = rows;
      const current = () => this.sessions.get(session.id) === session && session.viewers.includes(viewer);
      viewer.history = new HerdrScrollback({
        rows: () => viewer.rows ?? session.rows,
        readHistory: async () => this.readText(session, MAX_FORMAT_BYTES),
        readLive: () => this.readScreen(session, false),
        output: (data) => { if (current()) this.opts.onTerminalOutput?.(session, viewer, data); },
        error: () => { if (current()) this.opts.onScrollError?.(session, viewer); },
      });
    }
    if (presentation === 'mobile' && mobilePatches && mobile) {
      viewer.mobilePatches = true;
      viewer.mobileSnapshot = mobile.transcript;
    }
    session.viewers.push(viewer);
    this.startWatching(session);
    return {
      screen,
      mobileTranscript: viewer.mobilePatches ? mobile?.transcript : undefined,
    };
  }

  async resyncMobileViewer(
    session: RexSession,
    clientId: number,
    sid: number,
  ): Promise<MobileTranscriptSnapshot | undefined> {
    const viewer = session.viewers.find((candidate) =>
      candidate.clientId === clientId && candidate.sid === sid && candidate.mobilePatches,
    );
    if (!viewer) return undefined;
    const mobile = await this.readMobilePresentation(session);
    viewer.mobileSnapshot = mobile.transcript;
    return mobile.transcript;
  }

  removeViewer(session: RexSession, clientId: number, sid: number): void {
    for (const viewer of session.viewers) {
      if (viewer.clientId === clientId && viewer.sid === sid) {
        viewer.history?.close();
      }
    }
    session.viewers = session.viewers.filter((v) => !(v.clientId === clientId && v.sid === sid));
    if (session.viewers.length === 0) this.nudgeWatcher(session.id);
  }

  removeViewersForClient(clientId: number): void {
    for (const session of this.sessions.values()) {
      for (const viewer of session.viewers) {
        if (viewer.clientId === clientId) viewer.history?.close();
      }
      session.viewers = session.viewers.filter((v) => v.clientId !== clientId);
      if (session.viewers.length === 0) this.nudgeWatcher(session.id);
    }
  }

  writeViewer(session: RexSession, clientId: number, sid: number, data: Buffer): Promise<void> {
    const viewer = session.viewers.find((v) => v.clientId === clientId && v.sid === sid);
    if (!viewer) return Promise.reject(new Error('Terminal session is not attached'));
    viewer.history?.resume();
    return this.write(session, data);
  }

  scrollViewer(session: RexSession, clientId: number, sid: number, direction: 'up' | 'down', lines: number): boolean {
    const viewer = session.viewers.find((v) => v.clientId === clientId && v.sid === sid);
    if (!viewer?.history) return false;
    viewer.history.scroll(direction, lines);
    return true;
  }

  resizeViewer(session: RexSession, clientId: number, sid: number, cols: number, rows: number): void {
    const viewer = session.viewers.find((v) => v.clientId === clientId && v.sid === sid);
    if (!viewer) return;
    viewer.rows = rows;
    if (cols > 0 && rows > 0) {
      void this.callBlock(
        session.rexSessionId,
        session.paneId,
        'com.superlogical.terminal.resize',
        { columns: cols, rows },
        1_500,
      ).catch(() => undefined);
    }
  }

  write(session: RexSession, data: Buffer): Promise<void> {
    const previous = this.inputTails.get(session.id) || Promise.resolve();
    const current = previous
      .catch(() => undefined)
      .then(async () => {
        const text = data.toString('utf8');
        if (!text) return;
        const body = text.endsWith('\r') && text.length > 1 ? text.slice(0, -1) : undefined;
        // Split bracketed-paste submits (`\x1b[200~...\x1b[201~\r`) so TUI paste
        // state machines settle before receiving the trailing Enter keypress.
        if (body && body.endsWith('\x1b[201~')) {
          await this.callBlock(
            session.rexSessionId,
            session.paneId,
            'com.superlogical.terminal.write',
            { data: body },
            RPC_TIMEOUT_MS,
          );
          await new Promise((resolve) => setTimeout(resolve, 45));
          await this.callBlock(
            session.rexSessionId,
            session.paneId,
            'com.superlogical.terminal.write',
            { data: '\r' },
            RPC_TIMEOUT_MS,
          );
        } else {
          await this.callBlock(
            session.rexSessionId,
            session.paneId,
            'com.superlogical.terminal.write',
            { data: text },
            RPC_TIMEOUT_MS,
          );
        }
        session.lastInputAt = Date.now();
        session.previewFingerprint = undefined;
        session.contextFingerprint = undefined;
        this.nudgeWatcher(session.id);
      });
    this.inputTails.set(session.id, current);
    return current.finally(() => {
      if (this.inputTails.get(session.id) === current) this.inputTails.delete(session.id);
    });
  }

  async rename(session: RexSession, rawLabel: string): Promise<string> {
    const label = rawLabel.replace(/[\u0000-\u001f\u007f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 80);
    if (!label) throw new Error('Session name must not be empty');
    await this.request('session.set_block_label', {
      session_id: session.rexSessionId,
      block_id: session.paneId,
      label,
    });
    session.name = label;
    await this.refresh().catch(() => undefined);
    return label;
  }

  async close(session: RexSession): Promise<void> {
    await this.request('block.close', {
      session_id: session.rexSessionId,
      block_id: session.paneId,
    });
    this.inputTails.delete(session.id);
    this.processSessionCache.delete(session.paneId);
    this.nudgeWatcher(session.id);
    for (const viewer of session.viewers) viewer.history?.close();
    if (this.sessions.delete(session.id)) this.opts.onExit(session);
  }

  private activityFingerprint(session: RexSession): string {
    return `${session.revision}:${session.status}:${session.statusTitle ?? ''}:${session.progress ?? ''}:${session.foregroundPid ?? ''}`;
  }

  private shouldReuseCachedScreen(session: RexSession, cachedFingerprint: string | undefined, fingerprint: string): boolean {
    if (cachedFingerprint !== fingerprint) return false;
    if (session.status === 'working' || session.liveWorking) return false;
    if (session.viewers.length > 0) return false;
    const now = Date.now();
    if (session.lastInputAt && now - session.lastInputAt < 15_000) return false;
    if (now - (session.lastScreenCheckAt ?? 0) >= 4_000) return false;
    return true;
  }

  async getPreview(session: RexSession): Promise<string | undefined> {
    if (session.statusMessage || session.statusTitle) {
      return session.statusMessage || session.statusTitle;
    }
    const fingerprint = this.activityFingerprint(session);
    if (this.shouldReuseCachedScreen(session, session.previewFingerprint, fingerprint)) return session.preview;
    try {
      const text = await this.readText(session, MAX_PREVIEW_BYTES);
      session.liveWorking = detectPaneWorkingStatus(text);
      session.lastScreenCheckAt = Date.now();
      session.preview = extractPanePreview(text);
      session.previewRevision = session.revision;
      session.previewFingerprint = fingerprint;
      return session.preview;
    } catch {
      return session.preview;
    }
  }

  async getContext(session: RexSession): Promise<string | undefined> {
    const fingerprint = this.activityFingerprint(session);
    if (this.shouldReuseCachedScreen(session, session.contextFingerprint, fingerprint)) return session.context;
    try {
      const rawText = await this.readText(session, MAX_PREVIEW_BYTES);
      const text = rawText.trim();
      session.liveWorking = detectPaneWorkingStatus(rawText);
      session.lastScreenCheckAt = Date.now();
      session.context = text.length <= 16_000 ? text : text.slice(text.length - 16_000);
      session.contextRevision = session.revision;
      session.contextFingerprint = fingerprint;
      if (text && !session.statusMessage && !session.statusTitle) {
        session.preview = extractPanePreview(rawText) || session.preview;
        session.previewRevision = session.contextRevision;
        session.previewFingerprint = fingerprint;
      }
      return session.context;
    } catch {
      return session.context;
    }
  }

  private async readText(session: RexSession, maxBytes = MAX_FORMAT_BYTES): Promise<string> {
    const res = await this.callBlock(
      session.rexSessionId,
      session.paneId,
      'com.superlogical.terminal.format',
      { format: 'text', trim: true, max_bytes: maxBytes },
      2_500,
    ) as unknown as RexFormatResult;
    return typeof res.content === 'string' ? res.content : '';
  }

  private async readScreen(session: RexSession, cache = true): Promise<Buffer> {
    const res = await this.callBlock(
      session.rexSessionId,
      session.paneId,
      'com.superlogical.terminal.format',
      {
        format: 'vt',
        trim: true,
        extra_cursor: true,
        extra_style: true,
        extra_modes: true,
        max_bytes: MAX_FORMAT_BYTES,
      },
      2_500,
    ) as unknown as RexFormatResult;
    const text = typeof res.content === 'string' ? res.content : '';
    if (cache) session.lastScreen = text;
    return Buffer.from(REDRAW + text, 'utf8');
  }

  private async readMobilePresentation(session: RexSession): Promise<{
    screen: Buffer;
    transcript: MobileTranscriptSnapshot;
  }> {
    const res = await this.callBlock(
      session.rexSessionId,
      session.paneId,
      'com.superlogical.terminal.format',
      { format: 'vt', trim: true, max_bytes: MAX_FORMAT_BYTES },
      2_500,
    ) as unknown as RexFormatResult;
    const text = typeof res.content === 'string' ? res.content : '';
    const links = await this.resolveTranscriptLinks(session);
    return {
      screen: renderMobilePaneText(text),
      transcript: { revision: session.revision, lines: parseMobileTranscript(text, links) },
    };
  }

  private async resolveTranscriptLinks(session: RexSession): Promise<TranscriptLink[]> {
    if (this.opts.resolveTranscriptLinks) {
      return this.opts.resolveTranscriptLinks(session).catch(() => []);
    }
    return resolveLocalAgentTranscriptLinks({
      agent: session.agent,
      agentSessionId: session.agentSessionId,
      agentSessionRef: session.agentSessionRef,
      cwd: session.cwd,
    }).catch(() => []);
  }

  private startWatching(session: RexSession): void {
    if (session.watching) return;
    session.watching = true;
    void this.watchLoop(session);
  }

  private waitForNextTick(sessionId: string): Promise<void> {
    return new Promise((resolve) => {
      const done = () => {
        clearTimeout(timer);
        if (this.watcherWakeups.get(sessionId) === done) this.watcherWakeups.delete(sessionId);
        resolve();
      };
      const timer = setTimeout(done, this.watchPollIntervalMs);
      timer.unref?.();
      this.watcherWakeups.set(sessionId, done);
    });
  }

  private async watchLoop(session: RexSession): Promise<void> {
    try {
      while (!this.closed && session.viewers.length > 0 && this.sessions.get(session.id) === session) {
        await this.waitForNextTick(session.id);
        if (this.closed || session.viewers.length === 0 || this.sessions.get(session.id) !== session) break;
        const previousScreen = session.lastScreen;
        try {
          const terminalBuf = await this.readScreen(session, true);
          const changed = session.lastScreen !== previousScreen;
          if (!changed) continue;
          session.revision += 1;
          const wantsMobile = session.viewers.some((v) => v.presentation === 'mobile');
          const mobile = wantsMobile ? await this.readMobilePresentation(session) : undefined;
          this.opts.onOutput(session, {
            terminal: terminalBuf,
            mobile: mobile?.screen,
            mobileTranscript: mobile?.transcript,
          });
        } catch (error) {
          const msg = (error as Error).message || '';
          if (/not_found|session_not_found/i.test(msg)) {
            this.sessions.delete(session.id);
            this.opts.onExit(session);
            break;
          }
          // Transient error — back off briefly before retrying.
          await new Promise((r) => setTimeout(r, 750));
        }
      }
    } finally {
      session.watching = false;
      this.watcherWakeups.delete(session.id);
    }
  }
}
