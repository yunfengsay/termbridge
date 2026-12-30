import net from 'node:net';
import { HerdrTerminal } from './herdrTerminal.js';
import { HerdrScrollback } from './herdrScrollback.js';
import os from 'node:os';
import { dirname, join } from 'node:path';
import { existsSync } from 'node:fs';
import { StringDecoder } from 'node:string_decoder';
import type { Viewer } from './sessionManager.js';
import {
  compactMobilePaneLines,
  parseMobileTranscript,
  type MobileTranscriptSnapshot,
} from './mobileTranscript.js';
import { resolveLocalAgentTranscriptLinks, type TranscriptLink } from './agentTranscriptLinks.js';
import { CodexSessionIndex } from './codexSessionIndex.js';
import type { AgyHookLifecycleState, AgyHookStateStore, AgyHookStatusKind } from './agyHookState.js';

// Protocol 22 (Herdr 0.9.3) was checked against `herdr api schema`: snapshot,
// workspace.create, tab.create, tab.rename, pane.rename, pane.read,
// pane.process_info, pane.send_input, pane.close and events.wait keep every
// field used here. A newer protocol stays rejected until it is checked the
// same way.
const HERDR_PROTOCOLS = { min: 19, max: 22 };
export const TERMBRIDGE_HERDR_WORKSPACE = 'TermBridge';
const PROCESS_INFO_SOURCE = 'herdr:process_info';
const CODEX_INDEX_SOURCE = 'herdr:codex_index';
const PROCESS_INFO_TTL_MS = 10_000;
const PROCESS_INFO_TIMEOUT_MS = 1_500;
const SESSION_ID_PATTERN = /^[0-9a-fA-F][0-9a-fA-F-]{19,79}$/;
const DEFAULT_SHELL_READY_TIMEOUT_MS = 1_500;
const DEFAULT_SHELL_READY_POLL_MS = 60;
const DEFAULT_SHELL_READY_SETTLE_MS = 80;
const DEFAULT_ENTER_SETTLE_DELAY_MS = 45;
const SEARCH_CORPUS_CACHE_TTL_MS = 5_000;
const WAIT_TIMEOUT_MS = 1_500;
const LOCAL_TIMEOUT_GRACE_MS = 5_000;
const POLL_INTERVAL_MS = 1_000;
const ACTIVE_POLL_INTERVAL_MS = 250;
const INPUT_ECHO_DELAY_MS = 45;
const ACTIVE_INPUT_WINDOW_MS = 5_000;
const DEFAULT_MOBILE_SCROLLBACK_LINES = 350;
const MAX_MOBILE_SCROLLBACK_LINES = 2_000;
const REDRAW = '\x1b[2J\x1b[H';
const MOBILE_REDRAW = '\x1b[3J\x1b[2J\x1b[H';
const ANSI_ESCAPE = /\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))/g;

interface HerdrWorkspaceInfo {
  workspace_id: string;
  label: string;
}

interface HerdrPaneInfo {
  terminal_id?: string;
  pane_id: string;
  workspace_id: string;
  tab_id: string;
  terminal_title_stripped?: string | null;
  title?: string | null;
  label?: string | null;
  agent?: string | null;
  display_agent?: string | null;
  cwd?: string | null;
  foreground_cwd?: string | null;
  agent_status: string;
  revision: number;
  scroll?: { offset_from_bottom?: number; max_offset_from_bottom?: number; viewport_rows?: number } | null;
  agent_session?: HerdrAgentSessionInfo | null;
}

interface HerdrAgentInfo {
  pane_id: string;
  name?: string;
  agent?: string;
  agent_status?: string;
  state_change_seq?: number | null;
  completion_seq?: number | null;
  cwd?: string | null;
  foreground_cwd?: string | null;
  agent_session?: HerdrAgentSessionInfo | null;
}

export interface HerdrAgentSessionInfo {
  agent?: string;
  kind?: string;
  source?: string;
  value?: string;
}

export interface HerdrPaneProcess {
  pid?: number;
  name?: string;
  argv0?: string | null;
  argv?: string[] | null;
  cmdline?: string | null;
  cwd?: string | null;
}

interface HerdrPaneProcessInfo {
  pane_id: string;
  foreground_processes?: HerdrPaneProcess[];
}

interface HerdrLayoutInfo {
  panes: Array<{ pane_id: string; rect: { width: number; height: number } }>;
}

interface HerdrSnapshot {
  version: string;
  protocol: number;
  workspaces: HerdrWorkspaceInfo[];
  panes: HerdrPaneInfo[];
  agents: HerdrAgentInfo[];
  layouts: HerdrLayoutInfo[];
}

interface ApiResponse {
  id: string;
  result?: Record<string, unknown>;
  error?: { code: string; message: string };
}

export interface HerdrSession {
  terminalId?: string;
  id: string;
  paneId: string;
  workspaceId: string;
  workspace: string;
  /** Herdr's user-facing Agent name, falling back to its workspace label. */
  name: string;
  /** Raw stripped terminal title reported by Herdr (e.g. Codex `<thread_name> | <cwd>`). */
  terminalTitle?: string;
  command: string;
  cwd?: string;
  agent?: string;
  agentSessionId?: string;
  /**
   * Herdr's own session reference. `kind: 'path'` names the Agent's record file
   * directly, which is authoritative and saves deriving one from a store layout.
   */
  agentSessionRef?: HerdrAgentSessionInfo;
  status: string;
  completedAt?: number;
  cols: number;
  rows: number;
  createdAt: number;
  revision: number;
  stateChangeSeq?: number;
  completionSeq?: number;
  scrollMaxOffset?: number;
  liveWorking?: boolean;
  hookStatus?: AgyHookLifecycleState;
  hookStatusKind?: AgyHookStatusKind;
  hookStatusTitle?: string;
  hookStatusUpdatedAt?: number;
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

export type HerdrPresentation = 'terminal' | 'mobile';

export interface HerdrViewer extends Viewer {
  terminal?: HerdrTerminal;
  history?: HerdrScrollback;
  rows?: number;
  presentation: HerdrPresentation;
  mobilePatches?: boolean;
  mobileSnapshot?: MobileTranscriptSnapshot;
  mobileLines?: number;
}

export interface HerdrScreens {
  terminal: Buffer;
  mobile?: Buffer;
  mobileTranscript?: MobileTranscriptSnapshot;
}

export interface HerdrInitialView {
  activate?: () => void;
  screen: Buffer;
  mobileTranscript?: MobileTranscriptSnapshot;
}

export interface HerdrBridgeOptions {
  onScrollError?: (session: HerdrSession, viewer: HerdrViewer) => void;
  onTerminalOutput?: (session: HerdrSession, viewer: HerdrViewer, data: Buffer) => void;
  onTerminalClose?: (session: HerdrSession, viewer: HerdrViewer, reason: string) => void;
  socketPath?: string;
  /** Overridable home directory for tests (used by Codex session index lookup). */
  home?: string;
  onOutput: (session: HerdrSession, screens: HerdrScreens) => void;
  onExit: (session: HerdrSession) => void;
  log?: (message: string) => void;
  resolveTranscriptLinks?: (session: HerdrSession) => Promise<TranscriptLink[]>;
  shellReadyTimeoutMs?: number;
  shellReadyPollMs?: number;
  shellReadySettleMs?: number;
  /** Short settle gap between pasted/typed text and a trailing Enter key so TUI input loops never swallow submit. */
  enterSettleDelayMs?: number;
}

/**
 * Thrown only when Herdr cannot create a pane *before* any pane has been created
 * (e.g. Herdr is absent, disabled, or an older server lacks workspace/tab.create).
 * Safe for callers to fall back to a local PTY without double-spawning an agent.
 */
export class HerdrCreateUnavailableError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'HerdrCreateUnavailableError';
  }
}

export interface CreateHerdrSessionOptions {
  label: string;
  cwd?: string;
  shellCommand?: string;
  /**
   * When true, create the pane without running `shellCommand` yet so the caller
   * can attach a native `HerdrTerminal` (resizing the pane to the client's real
   * cols/rows) and then invoke `launchSession(session, shellCommand)`.
   */
  deferLaunch?: boolean;
}

/**
 * Desktop clients (macOS app, CLI, desktop webviews) run full terminal emulators
 * and expect live resize/SIGWINCH synchronization via `HerdrTerminal`. Narrow
 * mobile clients (`android` / `ios`) must not take a native controller lease and
 * shrink desktop Herdr panes to phone width.
 */
export function shouldUseNativeHerdrOnCreate(clientPlatform?: string): boolean {
  const normalized = (clientPlatform || '').trim().toLowerCase();
  return normalized !== 'android' && normalized !== 'ios';
}

function isHerdrUnavailableRpcError(error: unknown): boolean {
  const detail = error instanceof Error ? error.message : String(error);
  return /(?:method_not_found|unknown_method|unknown method|unsupported|ENOENT|ECONNREFUSED|EACCES|closed the socket|timed out|protocol \d+ is not supported)/i.test(detail);
}

function isUnsupportedMethodRpcError(error: unknown): boolean {
  const detail = error instanceof Error ? error.message : String(error);
  return /(?:method_not_found|unknown_method|unknown method|unsupported)/i.test(detail);
}

function isValidExplicitSessionId(value: string | undefined): value is string {
  return typeof value === 'string' && SESSION_ID_PATTERN.test(value) && !value.includes('..');
}

function isDerivedSessionSource(source: string | undefined): boolean {
  return source === PROCESS_INFO_SOURCE || source === CODEX_INDEX_SOURCE;
}

function commandBasename(token: string | undefined): string {
  if (!token) return '';
  const cleaned = token.replace(/^["']|["']$/g, '').trim();
  const slash = Math.max(cleaned.lastIndexOf('/'), cleaned.lastIndexOf('\\'));
  const base = (slash >= 0 ? cleaned.slice(slash + 1) : cleaned).toLowerCase();
  return base.replace(/\.(?:[cm]?js|ts|exe|cmd|sh)$/i, '');
}

function processArgv(proc: HerdrPaneProcess): string[] {
  if (Array.isArray(proc.argv) && proc.argv.length > 0) {
    return proc.argv.filter((part): part is string => typeof part === 'string' && part.length > 0);
  }
  if (typeof proc.cmdline === 'string' && proc.cmdline.trim()) {
    return proc.cmdline.trim().split(/\s+/);
  }
  return [];
}

function findProviderCommandIndex(argv: string[], proc: HerdrPaneProcess, provider: 'codex' | 'claude' | 'agy'): number {
  const procName = commandBasename(proc.name);
  const argv0 = commandBasename(proc.argv0 ?? undefined);
  const matchesToken = (token: string): boolean => {
    const base = commandBasename(token);
    if (provider === 'codex') return base === 'codex';
    if (provider === 'claude') return base === 'claude' || base === 'claude-code';
    return base === 'agy' || base === 'antigravity';
  };
  for (let i = 0; i < Math.min(argv.length, 4); i += 1) {
    if (matchesToken(argv[i]!)) return i;
  }
  if (matchesToken(procName) || matchesToken(argv0)) return 0;
  return -1;
}

function extractFlagSessionId(args: string[], flags: readonly string[]): string | undefined {
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (arg === '--') break;
    for (const flag of flags) {
      if (arg === flag) {
        const next = args[i + 1];
        if (isValidExplicitSessionId(next)) return next;
      } else if (flag.startsWith('--') && arg.startsWith(`${flag}=`)) {
        const value = arg.slice(flag.length + 1);
        if (isValidExplicitSessionId(value)) return value;
      }
    }
  }
  return undefined;
}

/**
 * Extract an explicit Agent session ID from a pane's live foreground process argv
 * (as reported by Herdr `pane.process_info`). Used strictly as a fallback when
 * Herdr's hook-populated `agent_session` has not fired yet (e.g. restored
 * `codex --yolo resume <uuid>` or `claude --resume <uuid>` panes after reboot).
 *
 * Returns `kind: 'id'` so downstream transcript locators still verify the
 * file's own internal session header; never guesses from cwd or mtime.
 */
export function extractAgentSessionFromProcesses(
  agent: string | undefined,
  processes: readonly HerdrPaneProcess[] | undefined,
): HerdrAgentSessionInfo | undefined {
  const provider = agent?.trim().toLowerCase();
  if (provider !== 'codex' && provider !== 'claude' && provider !== 'agy') return undefined;
  if (!processes?.length) return undefined;

  for (const proc of processes) {
    const argv = processArgv(proc);
    if (argv.length < 2) continue;
    const cmdIdx = findProviderCommandIndex(argv, proc, provider);
    if (cmdIdx < 0) continue;
    const tail = argv.slice(cmdIdx + 1);

    let sessionId: string | undefined;
    if (provider === 'codex') {
      sessionId = extractFlagSessionId(tail, ['--resume']);
      if (!sessionId) {
        const resumeIdx = tail.findIndex((token) => token === 'resume');
        if (resumeIdx >= 0) {
          // Walk past option flags after `resume` (e.g. `resume --all <uuid>`),
          // stopping before `--` or taking the first explicit session UUID.
          for (let i = resumeIdx + 1; i < tail.length; i += 1) {
            const token = tail[i]!;
            if (token === '--') {
              const afterDash = tail[i + 1];
              if (isValidExplicitSessionId(afterDash)) sessionId = afterDash;
              break;
            }
            if (token.startsWith('-')) {
              if (token === '-c' || token === '-C' || token === '-m' || token === '--model' || token === '--cd' || token === '--config' || token === '--profile' || token === '-p') {
                i += 1;
              }
              continue;
            }
            if (isValidExplicitSessionId(token)) {
              sessionId = token;
            }
            break;
          }
        }
      }
    } else if (provider === 'claude') {
      sessionId = extractFlagSessionId(tail, ['--resume', '-r', '--session-id']);
    } else if (provider === 'agy') {
      sessionId = extractFlagSessionId(tail, ['--conversation', '--resume']);
    }

    if (sessionId) {
      return {
        agent: provider,
        kind: 'id',
        source: PROCESS_INFO_SOURCE,
        value: sessionId,
      };
    }
  }
  return undefined;
}

function defaultSocketPath(): string {
  if (process.env.TB_HERDR_SOCKET) return process.env.TB_HERDR_SOCKET;
  if (process.env.HERDR_SOCKET_PATH) return process.env.HERDR_SOCKET_PATH;
  const config = process.env.HERDR_CONFIG_PATH || join(os.homedir(), '.config', 'herdr', 'config.toml');
  return join(dirname(config), 'herdr.sock');
}

/** Stable TB id for an existing Herdr pane. Herdr's pane id remains visible. */
export function herdrSessionId(paneId: string): string {
  return `herdr:${paneId}`;
}

const HERDR_BLOCKER_STATUSES = new Set(['blocked', 'waiting_approval', 'waiting', 'approval']);
const HOOK_DONE_WINDOW_MS = 120_000;

function isAgyAgentName(agent: string | undefined): boolean {
  const normalized = agent?.trim().toLowerCase();
  return normalized === 'agy' || normalized === 'antigravity' || normalized === 'antigravity-cli';
}

/**
 * Attach live, PID-verified Agy lifecycle hook states onto Herdr sessions.
 * Exact `conversationId` matching avoids subagent crosstalk on shared panes.
 */
export function applyAgyHookStates(
  sessions: Iterable<HerdrSession>,
  store: Pick<AgyHookStateStore, 'load' | 'resolve'>,
): void {
  const records = store.load();
  for (const session of sessions) {
    if (!isAgyAgentName(session.agent)) {
      session.hookStatus = undefined;
      session.hookStatusKind = undefined;
      session.hookStatusTitle = undefined;
      session.hookStatusUpdatedAt = undefined;
      continue;
    }
    const match = store.resolve(
      { conversationId: session.agentSessionId, paneId: session.paneId },
      records,
    );
    if (match) {
      session.hookStatus = match.state;
      session.hookStatusKind = match.statusKind;
      session.hookStatusTitle = match.statusTitle;
      session.hookStatusUpdatedAt = match.updatedAt;
    } else {
      session.hookStatus = undefined;
      session.hookStatusKind = undefined;
      session.hookStatusTitle = undefined;
      session.hookStatusUpdatedAt = undefined;
    }
  }
}

/**
 * Return protocol-first session status for a Herdr pane:
 *  1. Interactive blockers from Herdr (`blocked` / `waiting_approval`) always win.
 *  2. Verified Agy lifecycle hook state (`working` / `blocked` / `error` / `done` / `idle`)
 *     provides authoritative turn & background-task tracking when Herdr lacks OSC 7501.
 *  3. Screen-level `liveWorking` protects against Herdr quiet-pause flickers.
 */
export function effectiveHerdrStatus(
  session: Pick<HerdrSession, 'status' | 'liveWorking' | 'hookStatus' | 'hookStatusUpdatedAt'>,
  now = Date.now(),
): string {
  const raw = (session.status || 'unknown').toLowerCase();
  if (HERDR_BLOCKER_STATUSES.has(raw)) return session.status;

  if (session.hookStatus) {
    switch (session.hookStatus) {
      case 'blocked':
        return 'blocked';
      case 'working':
        return 'working';
      case 'error':
        return 'error';
      case 'done': {
        if (raw === 'working' || raw === 'done') return 'done';
        if (
          session.hookStatusUpdatedAt !== undefined
          && now - session.hookStatusUpdatedAt <= HOOK_DONE_WINDOW_MS
        ) {
          return 'done';
        }
        return session.status;
      }
      case 'idle':
        return raw === 'working' ? 'idle' : session.status;
    }
  }

  return raw !== 'working' && session.liveWorking ? 'working' : session.status;
}

const CLAUDE_TOOL_LINE = /^(?:Update|Read|Write|Edit|Bash|Glob|Grep|Search|Task|TodoWrite|WebFetch|WebSearch|EnterPlanMode|ExitPlanMode|Used|Ran|Agent|Searched|Explored|Edited|Called|Waiting|Running|Thought|Checked|Listed|Killed)\b/i;
const AGY_TOOL_OR_PROGRESS_LINE = /\(ctrl\+o to expand\)\s*$|^\[\d{2}:\d{2}:\d{2}\]\s+.*\brunning\s*$|\b(?:Working|Reading file|Running)\s*·\s*\d+[smh]/i;
const BRAILLE_SPINNER_LINE = /^[\u2801-\u28ff]\s+\S/;
const AGY_CHROME_LINE = /^(?:[─━═]{4,}|[>›❯](?:\s.*)?$|ctx\s+[█▓▒░·]|esc to (?:cancel|interrupt)\b|\?\s+for shortcuts\b|…\s+\d+\s+more actions\b|[▸○●]\s*(?:Thought for|Running\s*\(|Used\b|Ran\s*\(|Explored\b|Edited\b|Agent\(|Checked\b|Listed\b|Killed\b)|[⎿✓✔◻○●]\s+|\d+\/\d+\s+steps\b)/i;
const CODEX_EVENT_LINE = /^(?:Ran|Read|Searched|Explored|Edited|Updated Plan|Called|Used|Waiting|You have)\b/i;
const TERMINAL_CHROME = /^(?:[›❯]|[─━═]{8,}|\d+ tasks?\b|[◻✔✻✳⏵]|Jump to bottom\b|new task\?|gpt-[\w.-]+\b|ctx\s+[█▓▒░·]|esc to (?:cancel|interrupt)\b)/i;

function cleanPreviewLine(line: string): string {
  return line
    .replace(ANSI_ESCAPE, '')
    .replace(/^[\s│└├┌┐┘┬┴┼]+/, '')
    .replace(/\s+/g, ' ')
    .trim();
}

const CODEX_WORKING_LINE = /^[•●◦✻✽✶✢✳]\s+(?:Working|Thinking|Running|Searching|Reading|Editing|Waiting|Compacting|Planning)\b.*(?:\besc to (?:cancel|interrupt)\b|\(\d+[smh]\b)/i;
const ESC_CHROME_LINE = /^(?:esc to (?:cancel|interrupt)\b|.*[·•(]\s*esc to (?:cancel|interrupt)\b)/i;

/** Detect unmistakable live execution UI on a pane screen (protects against Herdr quiet-pause done/idle flickers). */
export function detectPaneWorkingStatus(text: string): boolean {
  const lines = text.split(/\r?\n/).map(cleanPreviewLine).filter(Boolean);
  if (lines.length === 0) return false;
  // Check the bottom 10 non-empty lines for unmistakable TUI cancel/working chrome
  // (Codex renders `• Working (6m 30s • esc to interrupt)` 5-6 lines above bottom,
  // and Agy 1.6+ adds a statusLine + task bar below the composer).
  const tail10 = lines.slice(-10);
  if (tail10.some((line) => ESC_CHROME_LINE.test(line) || CODEX_WORKING_LINE.test(line))) {
    return true;
  }
  // Inspect only lines ABOVE the composer prompt (`>`, `›`, `❯`), so long-lived
  // background daemons shown below the prompt (`● [02:13:25] server running`) never
  // masquerade as an active agent turn when the agent itself is idle/done.
  let composerIndex = lines.length;
  for (let i = lines.length - 1; i >= Math.max(0, lines.length - 12); i -= 1) {
    const line = lines[i];
    const isDividerBefore = i > 0 && /^[─━═]{8,}$/.test(lines[i - 1]);
    const isDividerAfter = i + 1 < lines.length && /^[─━═]{8,}$/.test(lines[i + 1]);
    const isComposer = /^>\s*$/.test(line)
      || ((isDividerBefore || isDividerAfter) && /^>\s/.test(line))
      || /^›(?:\s|$)/.test(line)
      || /^❯(?:\s|$)/.test(line);
    if (isComposer) {
      composerIndex = isDividerBefore ? i - 1 : i;
      break;
    }
  }
  const aboveComposer = lines.slice(Math.max(0, composerIndex - 24), composerIndex);
  return aboveComposer.some((line) =>
    BRAILLE_SPINNER_LINE.test(line)
    || CODEX_WORKING_LINE.test(line)
    || /^[○●]\s+Running\s*\(/i.test(line)
    || /^[○●]\s+(?:Using|Exploring|Editing|Reading|Searching|Checking)\s+\S.*\(ctrl\+o to expand\)\s*$/i.test(line)
    || /^[●○]?\s*Agent\([^)]*\)\s*·.*\b(?:Working|Reading file|Running|Thinking|Searching)\s*·\s*\d+[smh]/i.test(line),
  );
}

function isAgyScreen(lines: string[]): boolean {
  return lines.some((line) =>
    /^ctx\s+[█▓▒░·]/i.test(line)
    || /^esc to cancel\b/i.test(line)
    || /^[▸○]\s+Thought for\b/i.test(line),
  );
}

function extractAgyProsePreview(lines: string[]): string | undefined {
  // Locate the composer box near the bottom (divider + `>` prompt).
  let endIndex = lines.length;
  for (let i = lines.length - 1; i >= Math.max(0, lines.length - 12); i -= 1) {
    if (/^>\s*$/.test(lines[i])) {
      endIndex = i > 0 && /^[─━═]{8,}$/.test(lines[i - 1]) ? i - 1 : i;
      break;
    }
  }
  const block: string[] = [];
  for (let i = endIndex - 1; i >= 0; i -= 1) {
    const line = lines[i];
    if (!line) {
      if (block.length > 0) break;
      continue;
    }
    if (
      AGY_CHROME_LINE.test(line)
      || AGY_TOOL_OR_PROGRESS_LINE.test(line)
      || BRAILLE_SPINNER_LINE.test(line)
      || /^[─━═┼┬┴├┤]{4,}$/.test(line)
    ) {
      if (block.length > 0) break;
      continue;
    }
    const bulletStripped = line.replace(/^•\s+/, '');
    block.unshift(bulletStripped);
    if (line.startsWith('• ')) break;
    if (block.length >= 2) break;
  }
  const joined = block.join(' ').replace(/\s+/g, ' ').trim();
  return joined ? joined.slice(0, 240) : undefined;
}

/** Extract the latest human-readable agent reply, excluding terminal and tool UI. */
export function extractPanePreview(text: string): string | undefined {
  const lines = text.split(/\r?\n/).map(cleanPreviewLine);

  // Agy CLI renders tool calls with ●/○ and assistant prose as plain indented lines
  // above the ──── / > composer box. Parse Agy prose first when Agy chrome is present.
  if (isAgyScreen(lines)) {
    const agyReply = extractAgyProsePreview(lines);
    if (agyReply) return agyReply;
  }

  // Claude Code / Agy mark assistant prose with ⏺/●. Tool calls and running
  // progress rows share the same bullet, so exclude them and keep prose only.
  const claudeReplies = lines
    .map((line) => line.match(/^[⏺●]\s+(.+)$/)?.[1])
    .filter((line): line is string =>
      typeof line === 'string'
      && !CLAUDE_TOOL_LINE.test(line)
      && !AGY_TOOL_OR_PROGRESS_LINE.test(line)
      && !BRAILLE_SPINNER_LINE.test(line),
    );
  if (claudeReplies.length) return claudeReplies.at(-1);

  // Codex renders a final response as a bullet-led block. Keep the last such
  // block that is not a tool/event card, then return its final wrapped line.
  let finalBlock: string[] | undefined;
  for (let index = 0; index < lines.length; index += 1) {
    const match = lines[index].match(/^•\s+(.+)$/);
    if (!match || CODEX_EVENT_LINE.test(match[1])) continue;
    const block = [match[1]];
    for (let next = index + 1; next < lines.length; next += 1) {
      const line = lines[next];
      if (!line) continue;
      if (/^•\s+/.test(line) || TERMINAL_CHROME.test(line) || /^─\s*Worked for\b/i.test(line)) break;
      if (/^[+-]?\s*\d+\s/.test(line) || /^…\s*\+\d+ lines/.test(line)) continue;
      block.push(line.replace(/^[-*]\s+/, ''));
    }
    finalBlock = block;
  }
  return finalBlock?.filter(Boolean).at(-1);
}

/** Turn Herdr's linear ANSI read into an xterm redraw that wraps at phone width. */
export function renderMobilePaneText(text: string): Buffer {
  const body = compactMobilePaneLines(text).join('\r\n');
  return Buffer.from(MOBILE_REDRAW + body + '\x1b[0m', 'utf8');
}

export type TerminalInputPart = { text?: string; keys?: string[] };

const PASTE_START = '\x1b[200~';
const PASTE_END = '\x1b[201~';

/** Paste one logical multi-line prompt, then submit it exactly once. */
export function pasteAndSubmit(text: string): Buffer {
  return Buffer.from(`${PASTE_START}${text}${PASTE_END}\r`, 'utf8');
}

function appendParts(out: TerminalInputPart[], parts: TerminalInputPart[]): void {
  for (const part of parts) {
    const previous = out.at(-1);
    if (part.text && previous?.text && !previous.keys && !part.keys) previous.text += part.text;
    else out.push(part);
  }
}

/** Split non-paste terminal input into Herdr's public `pane.send_input` shape. */
function decodeKeysAndText(input: string): TerminalInputPart[] {
  const out: TerminalInputPart[] = [];
  let text = '';
  let keys: string[] = [];

  const flushText = () => {
    if (text) out.push({ text });
    text = '';
  };
  const flushKeys = () => {
    if (keys.length) out.push({ keys });
    keys = [];
  };
  const pushText = (value: string) => {
    flushKeys();
    text += value;
  };
  const pushKey = (value: string) => {
    flushText();
    keys.push(value);
  };

  const escapeKeys: Array<[string, string]> = [
    ['\x1b[3~', 'delete'],
    ['\x1b[5~', 'pageup'],
    ['\x1b[6~', 'pagedown'],
    ['\x1b[2~', 'insert'],
    ['\x1b[Z', 'shift+tab'],
    ['\x1bOH', 'home'],
    ['\x1bOF', 'end'],
    ['\x1bOA', 'up'],
    ['\x1bOB', 'down'],
    ['\x1bOC', 'right'],
    ['\x1bOD', 'left'],
    ['\x1b[A', 'up'],
    ['\x1b[B', 'down'],
    ['\x1b[C', 'right'],
    ['\x1b[D', 'left'],
    ['\x1b[H', 'home'],
    ['\x1b[F', 'end'],
  ];

  for (let i = 0; i < input.length; ) {
    // Decode modified cursor keys before the generic Escape/Alt path. Otherwise
    // Shift+Left becomes Alt+[ followed by the literal text "1;2D" in the Agent.
    const cursor = input[i] === '\x1b' ? /^\x1b\[1;([2-8])([ABCDHF])/.exec(input.slice(i)) : null;
    if (cursor) {
      const mask = Number(cursor[1]) - 1;
      const modifiers = [mask & 4 ? 'ctrl' : '', mask & 2 ? 'alt' : '', mask & 1 ? 'shift' : ''].filter(Boolean);
      const names: Record<string, string> = { A: 'up', B: 'down', C: 'right', D: 'left', H: 'home', F: 'end' };
      pushKey([...modifiers, names[cursor[2]]].join('+'));
      i += cursor[0].length;
      continue;
    }
    // Decode Kitty CSI-u key sequences (e.g. `\x1b[13;2u` Shift+Enter, `\x1b[13u`,
    // `\x1b[27u`, `\x1b[127u`) so compatible Herdr input never turns them into `alt+[` + `13u`.
    const csiU = input[i] === '\x1b'
      ? /^\x1b\[(\d+)(?::\d+)*(?:;(\d+)(?::(\d+))?)?u/.exec(input.slice(i))
      : null;
    if (csiU) {
      const keyCode = Number(csiU[1]);
      const modParam = csiU[2] ? Number(csiU[2]) : 1;
      const eventType = csiU[3] ? Number(csiU[3]) : 1;
      i += csiU[0].length;
      // Ignore key-release events (eventType === 3) in compatible snapshot mode.
      if (eventType === 3) continue;
      const mask = Math.max(0, modParam - 1);
      const modifiers = [mask & 4 ? 'ctrl' : '', mask & 2 ? 'alt' : '', mask & 1 ? 'shift' : ''].filter(Boolean);
      const specialNames: Record<number, string> = {
        9: 'tab',
        13: 'enter',
        27: 'esc',
        127: 'backspace',
        8: 'backspace',
        57414: 'enter', // KP_ENTER
      };
      const special = specialNames[keyCode];
      if (special) {
        pushKey(modifiers.length > 0 ? [...modifiers, special].join('+') : special);
      } else if (keyCode >= 32 && keyCode <= 126) {
        const ch = String.fromCodePoint(keyCode);
        if (mask & 4 || mask & 2) {
          pushKey([...modifiers, ch.toLowerCase()].join('+'));
        } else {
          pushText(mask & 1 ? ch.toUpperCase() : ch);
        }
      } else if (keyCode > 127 && keyCode <= 0x10ffff) {
        pushText(String.fromCodePoint(keyCode));
      }
      continue;
    }
    const matched = escapeKeys.find(([sequence]) => input.startsWith(sequence, i));
    if (matched) {
      pushKey(matched[1]);
      i += matched[0].length;
      continue;
    }

    const code = input.charCodeAt(i);
    if (code === 0x1b) {
      const next = input[i + 1];
      if (next && next.charCodeAt(0) >= 0x20 && next.charCodeAt(0) <= 0x7e) {
        pushKey(`alt+${next.toLowerCase()}`);
        i += 2;
      } else {
        pushKey('esc');
        i += 1;
      }
      continue;
    }
    if (code === 0x0d || code === 0x0a) {
      pushKey('enter');
      i += code === 0x0d && input.charCodeAt(i + 1) === 0x0a ? 2 : 1;
      continue;
    }
    if (code === 0x7f || code === 0x08) {
      pushKey('backspace');
      i += 1;
      continue;
    }
    if (code === 0x09) {
      pushKey('tab');
      i += 1;
      continue;
    }
    if (code >= 1 && code <= 26) {
      pushKey(`ctrl+${String.fromCharCode(96 + code)}`);
      i += 1;
      continue;
    }
    if (code === 0) {
      pushKey('ctrl+space');
      i += 1;
      continue;
    }

    const point = input.codePointAt(i)!;
    const char = String.fromCodePoint(point);
    pushText(char);
    i += char.length;
  }
  flushText();
  flushKeys();
  return out;
}

function markerPrefixAtEnd(value: string, marker: string): number {
  const longest = Math.min(value.length, marker.length - 1);
  // ESC and ESC+[ are complete user input in their own right. Waiting only
  // after ESC+[2 keeps standalone Escape responsive while still tolerating a
  // bracketed-paste marker split by stdin or WebSocket framing.
  for (let length = longest; length >= 3; length -= 1) {
    if (marker.startsWith(value.slice(-length))) return length;
  }
  return 0;
}

/**
 * Stateful terminal decoder. Bracketed paste can span stdin/WebSocket frames,
 * so its newlines must remain text until the closing marker arrives. Outside a
 * paste, CR/LF continue to be logical Enter keys.
 */
export class TerminalInputDecoder {
  private readonly utf8 = new StringDecoder('utf8');
  private buffered = '';
  private pasting = false;

  decode(data: Buffer): TerminalInputPart[] {
    this.buffered += this.utf8.write(data);
    const out: TerminalInputPart[] = [];

    while (this.buffered) {
      const marker = this.pasting ? PASTE_END : PASTE_START;
      const markerIndex = this.buffered.indexOf(marker);
      if (markerIndex >= 0) {
        this.appendSegment(out, this.buffered.slice(0, markerIndex));
        this.buffered = this.buffered.slice(markerIndex + marker.length);
        this.pasting = !this.pasting;
        continue;
      }

      const pendingCursorLength = this.pasting ? 0 : (/\x1b\[(?:1(?:;[2-8]?)?|\d+(?::\d+)*(?:;\d*(?::\d*)?)?)$/.exec(this.buffered)?.[0].length ?? 0);
      const heldMarkerLength = Math.max(markerPrefixAtEnd(this.buffered, marker), pendingCursorLength);
      let readyLength = this.buffered.length - heldMarkerLength;
      // A CR at the actual chunk boundary may be the first half of CRLF.
      if (this.pasting && heldMarkerLength === 0 && this.buffered.endsWith('\r')) readyLength -= 1;
      if (readyLength > 0) {
        this.appendSegment(out, this.buffered.slice(0, readyLength));
        this.buffered = this.buffered.slice(readyLength);
      }
      break;
    }

    return out;
  }

  private appendSegment(out: TerminalInputPart[], segment: string): void {
    if (!segment) return;
    if (this.pasting) appendParts(out, [{ text: segment.replace(/\r\n|\r/g, '\n') }]);
    else appendParts(out, decodeKeysAndText(segment));
  }
}

/** Decode one complete terminal input frame. Use TerminalInputDecoder for streams. */
export function decodeTerminalInput(data: Buffer): TerminalInputPart[] {
  return new TerminalInputDecoder().decode(data);
}

/** Direct adapter for Herdr's newline-delimited JSON Unix socket API. */
export class HerdrBridge {
  readonly sessions = new Map<string, HerdrSession>();
  readonly socketPath: string;
  private seq = 0;
  private announced = false;
  private outputMode: 'events' | 'poll' = 'events';
  private pollingAnnounced = false;
  private readonly inputTails = new Map<string, Promise<void>>();
  private readonly inputDecoders = new Map<string, TerminalInputDecoder>();
  private readonly pollWakeups = new Map<string, () => void>();
  private readonly inputEchoTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly processSessionCache = new Map<string, { agent: string; terminalTitle?: string; session?: HerdrAgentSessionInfo; at: number }>();
  private readonly recentTextCache = new Map<string, { revision: number; text: string; at: number }>();
  private readonly codexIndex: CodexSessionIndex;
  private processInfoSupported = true;
  private createTail: Promise<void> = Promise.resolve();
  private readonly resolveTranscriptLinks: (session: HerdrSession) => Promise<TranscriptLink[]>;
  private readonly shellReadyTimeoutMs: number;
  private readonly shellReadyPollMs: number;
  private readonly shellReadySettleMs: number;
  private readonly enterSettleDelayMs: number;

  constructor(private readonly opts: HerdrBridgeOptions) {
    this.socketPath = opts.socketPath || defaultSocketPath();
    this.codexIndex = new CodexSessionIndex(opts.home);
    this.resolveTranscriptLinks = opts.resolveTranscriptLinks ?? resolveLocalAgentTranscriptLinks;
    this.shellReadyTimeoutMs = opts.shellReadyTimeoutMs ?? DEFAULT_SHELL_READY_TIMEOUT_MS;
    this.shellReadyPollMs = opts.shellReadyPollMs ?? DEFAULT_SHELL_READY_POLL_MS;
    this.shellReadySettleMs = opts.shellReadySettleMs ?? DEFAULT_SHELL_READY_SETTLE_MS;
    this.enterSettleDelayMs = opts.enterSettleDelayMs ?? DEFAULT_ENTER_SETTLE_DELAY_MS;
  }

  get enabled(): boolean {
    return !/^(0|off|false)$/i.test(process.env.TB_HERDR || 'auto');
  }

  get available(): boolean {
    return this.enabled && existsSync(this.socketPath);
  }

  get canCreate(): boolean {
    return this.available
      && !/^(0|off|false)$/i.test(process.env.TB_HERDR_CREATE || 'auto');
  }

  async init(): Promise<void> {
    if (!this.enabled) {
      this.opts.log?.('[host] Herdr discovery disabled (TB_HERDR=off)');
      return;
    }
    try {
      await this.refresh();
    } catch (error) {
      this.opts.log?.(`[host] Herdr not detected at ${this.socketPath}: ${(error as Error).message}`);
    }
  }

  /** Refresh all workspaces/panes from one authoritative Herdr snapshot. */
  async refresh(): Promise<HerdrSession[]> {
    if (!this.enabled || !existsSync(this.socketPath)) return [];
    const response = await this.request('session.snapshot', {});
    const snapshot = response.result?.snapshot as HerdrSnapshot | undefined;
    if (!snapshot) throw new Error('Herdr returned no session snapshot');
    if (!(snapshot.protocol >= HERDR_PROTOCOLS.min && snapshot.protocol <= HERDR_PROTOCOLS.max)) {
      throw new Error(`Herdr protocol ${snapshot.protocol} is not supported `
        + `(supported ${HERDR_PROTOCOLS.min}-${HERDR_PROTOCOLS.max}); update TermBridge`);
    }

    const workspaces = new Map(snapshot.workspaces.map((w) => [w.workspace_id, w]));
    const agents = new Map(snapshot.agents.map((a) => [a.pane_id, a]));
    const sizes = new Map<string, { cols: number; rows: number }>();
    for (const layout of snapshot.layouts) {
      for (const pane of layout.panes) sizes.set(pane.pane_id, { cols: pane.rect.width, rows: pane.rect.height });
    }

    const seen = new Set<string>();
    const toProbe: HerdrSession[] = [];
    const now = Date.now();
    for (const pane of snapshot.panes) {
      const id = herdrSessionId(pane.pane_id);
      seen.add(id);
      const previous = this.sessions.get(id);
      const workspace = workspaces.get(pane.workspace_id)?.label || pane.workspace_id;
      const agentInfo = agents.get(pane.pane_id);
      const cwd = pane.foreground_cwd || agentInfo?.foreground_cwd || pane.cwd || agentInfo?.cwd || undefined;
      const explicitName = agentInfo?.name || pane.title || pane.label || undefined;
      const agent = pane.display_agent || pane.agent || agentInfo?.agent || undefined;
      const normalizedAgent = agent?.trim().toLowerCase();
      const terminalTitle = pane.terminal_title_stripped || pane.title || undefined;
      const rawHookAgentSession = agentInfo?.agent_session || pane.agent_session || undefined;
      const hookContradicted = normalizedAgent === 'codex'
        && rawHookAgentSession?.value
        && rawHookAgentSession.kind !== 'path'
        && await this.codexIndex.contradictsPaneTitle(rawHookAgentSession.value, terminalTitle);
      const hookAgentSession = hookContradicted ? undefined : rawHookAgentSession;
      let agentSession: HerdrAgentSessionInfo | undefined = hookAgentSession;
      let needsProcessProbe = false;
      if (hookAgentSession) {
        this.processSessionCache.delete(pane.pane_id);
      } else if (normalizedAgent === 'codex' || normalizedAgent === 'claude' || normalizedAgent === 'agy') {
        const cached = this.processSessionCache.get(pane.pane_id);
        const titleMatches = cached?.terminalTitle === terminalTitle;
        if (cached && cached.agent === normalizedAgent && titleMatches && now - cached.at < PROCESS_INFO_TTL_MS) {
          agentSession = cached.session;
        } else {
          if (cached && cached.agent === normalizedAgent && titleMatches) agentSession = cached.session;
          if (this.processInfoSupported || normalizedAgent === 'codex') {
            needsProcessProbe = true;
          }
        }
      } else {
        this.processSessionCache.delete(pane.pane_id);
      }
      const agentSessionId = agentSession?.value || undefined;
      const status = agentInfo?.agent_status || pane.agent_status || 'unknown';
      const stateChangeSeq = typeof agentInfo?.state_change_seq === 'number' ? agentInfo.state_change_seq : undefined;
      const completionSeq = typeof agentInfo?.completion_seq === 'number' ? agentInfo.completion_seq : undefined;
      const scrollMaxOffset = typeof pane.scroll?.max_offset_from_bottom === 'number'
        ? pane.scroll.max_offset_from_bottom
        : undefined;
      const terminal = pane.title || pane.label || pane.terminal_title_stripped || 'shell';
      const name = explicitName || workspace || terminal;
      const size = sizes.get(pane.pane_id) || { cols: 80, rows: 24 };
      const completionAdvanced = completionSeq !== undefined
        && previous?.completionSeq !== undefined
        && completionSeq > previous.completionSeq;
      const completedAt = status === 'done'
        ? (previous?.status === 'done' && !completionAdvanced)
          ? previous.completedAt
          : previous
            ? Date.now()
            : undefined
        : undefined;
      const session: HerdrSession = previous || {
        id,
        paneId: pane.pane_id,
        workspaceId: pane.workspace_id,
        workspace,
        name,
        command: '',
        cwd,
        agentSessionId,
        status,
        cols: size.cols,
        rows: size.rows,
        createdAt: Date.now(),
        revision: pane.revision,
        viewers: [],
        watching: false,
      };
      // Attached viewers and the watcher both retain this object. Replacing it
      // here leaves the old watcher observing an orphan while the new session
      // inherits `watching: true` and never starts another one.
      session.paneId = pane.pane_id;
      session.workspaceId = pane.workspace_id;
      session.terminalId = pane.terminal_id;
      session.workspace = workspace;
      session.name = name;
      session.terminalTitle = terminalTitle;
      session.command = `${workspace} · ${explicitName || agent || terminal}`;
      session.cwd = cwd;
      session.agent = agent;
      session.agentSessionId = agentSessionId;
      session.agentSessionRef = agentSession ?? undefined;
      session.status = status;
      session.completedAt = completedAt;
      session.stateChangeSeq = stateChangeSeq;
      session.completionSeq = completionSeq;
      session.scrollMaxOffset = scrollMaxOffset;
      session.cols = size.cols;
      session.rows = size.rows;
      session.revision = Math.max(session.revision, pane.revision);
      this.sessions.set(id, session);
      if (needsProcessProbe) toProbe.push(session);
    }

    for (const [id, session] of this.sessions) {
      if (seen.has(id)) continue;
      this.sessions.delete(id);
      this.processSessionCache.delete(session.paneId);
      for (const viewer of session.viewers) viewer.terminal?.close();
      if (session.viewers.length) this.opts.onExit(session);
    }

    if (toProbe.length > 0) {
      // Phase 1: probe explicit process argv (`resume <uuid>`) for all panes first so
      // resumed panes claim their exact session IDs before Phase 2 checks session_index.
      await Promise.allSettled(toProbe.map((session) => this.probeAgentSessionFromProcess(session)));
      const unresolvedCodex = toProbe.filter(
        (session) => session.agent?.trim().toLowerCase() === 'codex' && !session.agentSessionId,
      );
      if (unresolvedCodex.length > 0) {
        await Promise.allSettled(unresolvedCodex.map((session) => this.probeCodexSessionFromIndex(session)));
      }
    }

    if (!this.announced) {
      this.announced = true;
      this.opts.log?.(
        `[host] Herdr ${snapshot.version} detected: ${snapshot.workspaces.length} workspaces, ${snapshot.panes.length} panes via ${this.socketPath}`,
      );
    }
    return [...this.sessions.values()];
  }

  /**
   * Probe Herdr's `pane.process_info` (and, for Codex, `session_index.jsonl` +
   * rollout `session_meta`) when hook-based `agent_session` is absent or
   * contradicted by a shared Codex `app-server` daemon firing hooks for another pane.
   */
  async probeAgentSession(session: HerdrSession): Promise<HerdrAgentSessionInfo | undefined> {
    if (!this.enabled || !existsSync(this.socketPath)) return undefined;
    const normalizedAgent = session.agent?.trim().toLowerCase();
    if (normalizedAgent !== 'codex' && normalizedAgent !== 'claude' && normalizedAgent !== 'agy') {
      return undefined;
    }
    if (await this.hasTrustedAuthoritativeSession(session, normalizedAgent)) {
      return session.agentSessionRef;
    }
    if (session.agentSessionRef && !isDerivedSessionSource(session.agentSessionRef.source)) {
      session.agentSessionId = undefined;
      session.agentSessionRef = undefined;
    }
    const fromProcess = await this.probeAgentSessionFromProcess(session);
    if (fromProcess) return fromProcess;
    if (normalizedAgent === 'codex') {
      return this.probeCodexSessionFromIndex(session);
    }
    return undefined;
  }

  private async hasTrustedAuthoritativeSession(session: HerdrSession, normalizedAgent: string): Promise<boolean> {
    const ref = session.agentSessionRef;
    if (!ref || isDerivedSessionSource(ref.source)) return false;
    if (normalizedAgent === 'codex' && ref.value && ref.kind !== 'path') {
      if (await this.codexIndex.contradictsPaneTitle(ref.value, session.terminalTitle)) {
        return false;
      }
    }
    return true;
  }

  private async probeAgentSessionFromProcess(session: HerdrSession): Promise<HerdrAgentSessionInfo | undefined> {
    if (!this.processInfoSupported || !this.enabled || !existsSync(this.socketPath)) return undefined;
    const normalizedAgent = session.agent?.trim().toLowerCase();
    if (normalizedAgent !== 'codex' && normalizedAgent !== 'claude' && normalizedAgent !== 'agy') {
      return undefined;
    }
    if (session.agentSessionRef && !isDerivedSessionSource(session.agentSessionRef.source)) {
      return session.agentSessionRef;
    }
    try {
      const response = await this.request('pane.process_info', { pane_id: session.paneId }, PROCESS_INFO_TIMEOUT_MS);
      const info = response.result?.process_info as HerdrPaneProcessInfo | undefined;
      let derived = extractAgentSessionFromProcesses(normalizedAgent, info?.foreground_processes);
      if (normalizedAgent === 'codex' && derived?.value) {
        if (await this.codexIndex.contradictsPaneTitle(derived.value, session.terminalTitle)) {
          derived = undefined;
        }
      }
      this.processSessionCache.set(session.paneId, {
        agent: normalizedAgent,
        terminalTitle: session.terminalTitle,
        session: derived,
        at: Date.now(),
      });
      if (
        this.sessions.get(session.id) === session
        && (!session.agentSessionRef || isDerivedSessionSource(session.agentSessionRef.source))
      ) {
        session.agentSessionId = derived?.value;
        session.agentSessionRef = derived;
      }
      return derived;
    } catch (error) {
      if (isUnsupportedMethodRpcError(error)) {
        this.processInfoSupported = false;
      }
      return undefined;
    }
  }

  private async probeCodexSessionFromIndex(session: HerdrSession): Promise<HerdrAgentSessionInfo | undefined> {
    if (session.agent?.trim().toLowerCase() !== 'codex') return undefined;
    if (session.agentSessionRef && !isDerivedSessionSource(session.agentSessionRef.source)) {
      return session.agentSessionRef;
    }
    const excludeIds = new Set<string>();
    for (const other of this.sessions.values()) {
      if (other.id === session.id || !other.agentSessionId) continue;
      if (other.agent?.trim().toLowerCase() === 'codex') {
        excludeIds.add(other.agentSessionId);
      }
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
      terminalTitle: session.terminalTitle,
      session: derived,
      at: Date.now(),
    });
    if (
      this.sessions.get(session.id) === session
      && (!session.agentSessionRef || isDerivedSessionSource(session.agentSessionRef.source))
    ) {
      session.agentSessionId = derived?.value;
      session.agentSessionRef = derived;
    }
    return derived;
  }

  async addViewer(
    session: HerdrSession,
    clientId: number,
    sid: number,
    presentation: HerdrPresentation = 'terminal',
    mobilePatches = false,
    nativeTerminal?: { cols: number; rows: number },
    rows = session.rows,
  ): Promise<HerdrInitialView> {
    if (nativeTerminal) {
      if (!session.terminalId || presentation === 'mobile') throw new Error('Herdr native terminal unavailable; update Herdr on the Host');
      if (session.viewers.some((v) => v.clientId === clientId && v.sid === sid)) throw new Error('already attached');
      const viewer: HerdrViewer = { clientId, sid, presentation };
      const terminal = new HerdrTerminal({
        terminalId: session.terminalId, socketPath: this.socketPath, ...nativeTerminal,
        onData: (data) => this.opts.onTerminalOutput?.(session, viewer, data),
        onClose: (reason) => {
          session.viewers = session.viewers.filter((v) => v !== viewer);
          this.opts.onTerminalClose?.(session, viewer, reason);
        },
      });
      viewer.terminal = terminal;
      session.viewers.push(viewer);
      try {
        const screen = await terminal.ready;
        return { screen, activate: () => terminal.activate() };
      } catch (error) {
        session.viewers = session.viewers.filter((v) => v !== viewer);
        terminal.close();
        throw error;
      }
    }
    const mobile = presentation === 'mobile' ? await this.readMobilePresentation(session) : undefined;
    const screen = mobile?.screen ?? await this.readScreen(session);
    const viewer: HerdrViewer = { clientId, sid, presentation };
    if (presentation === 'terminal') {
      viewer.rows = rows;
      const current = () => this.sessions.get(session.id) === session && session.viewers.includes(viewer);
      viewer.history = new HerdrScrollback({
        rows: () => viewer.rows ?? session.rows,
        readHistory: async lines => {
          const response = await this.request('pane.read', {
            pane_id: session.paneId, source: 'recent', format: 'text', strip_ansi: true, lines,
          });
          const read = response.result?.read as { text?: string } | undefined;
          if (typeof read?.text !== 'string') throw new Error('History unavailable');
          return read.text;
        },
        // A private viewer refresh must not consume the broadcast revision: other
        // viewers still need the next changed-screen notification.
        readLive: () => this.readScreen(session, false),
        output: data => { if (current()) this.opts.onTerminalOutput?.(session, viewer, data); },
        error: () => { if (current()) this.opts.onScrollError?.(session, viewer); },
      });
    }
    if (presentation === 'mobile' && mobilePatches && mobile) {
      viewer.mobilePatches = true;
      viewer.mobileSnapshot = mobile.transcript;
      if ((session.scrollMaxOffset ?? 0) > 0) {
        viewer.mobileLines = DEFAULT_MOBILE_SCROLLBACK_LINES;
      }
    }
    session.viewers.push(viewer);
    this.startWatching(session);
    return {
      screen,
      mobileTranscript: viewer.mobilePatches ? mobile?.transcript : undefined,
    };
  }

  async resyncMobileViewer(
    session: HerdrSession,
    clientId: number,
    sid: number,
    requestedLines?: number,
  ): Promise<MobileTranscriptSnapshot | undefined> {
    const viewer = session.viewers.find((candidate) =>
      candidate.clientId === clientId && candidate.sid === sid && candidate.mobilePatches,
    );
    if (!viewer) return undefined;
    if (typeof requestedLines === 'number' && Number.isFinite(requestedLines)) {
      const clamped = Math.max(100, Math.min(MAX_MOBILE_SCROLLBACK_LINES, Math.floor(requestedLines)));
      viewer.mobileLines = Math.max(viewer.mobileLines ?? 0, clamped);
    }
    const mobile = await this.readMobilePresentation(session, viewer.mobileLines);
    viewer.mobileSnapshot = mobile.transcript;
    return mobile.transcript;
  }

  /**
   * Create a new background (`focus: false`) pane inside Herdr's dedicated
   * `TermBridge` workspace (reusing it as tabs when present) so remotely
   * started agents survive TermBridge Host restarts without disturbing existing
   * desktop workspaces or focus.
   */
  createSession(options: CreateHerdrSessionOptions): Promise<HerdrSession> {
    const run = this.createTail.catch(() => undefined).then(() => this.createSessionNow(options));
    this.createTail = run.then(() => undefined, () => undefined);
    return run;
  }

  private async createSessionNow(options: CreateHerdrSessionOptions): Promise<HerdrSession> {
    if (!this.canCreate) {
      throw new HerdrCreateUnavailableError('Herdr is not available');
    }

    let snapshot: HerdrSnapshot | undefined;
    try {
      const response = await this.request('session.snapshot', {});
      snapshot = response.result?.snapshot as HerdrSnapshot | undefined;
    } catch (error) {
      if (isHerdrUnavailableRpcError(error)) {
        throw new HerdrCreateUnavailableError((error as Error).message);
      }
      throw error;
    }
    if (!snapshot) throw new HerdrCreateUnavailableError('Herdr returned no session snapshot');
    if (!(snapshot.protocol >= HERDR_PROTOCOLS.min && snapshot.protocol <= HERDR_PROTOCOLS.max)) {
      throw new HerdrCreateUnavailableError(
        `Herdr protocol ${snapshot.protocol} is not supported (supported ${HERDR_PROTOCOLS.min}-${HERDR_PROTOCOLS.max})`,
      );
    }

    const cwd = options.cwd || process.env.HOME || process.cwd();
    const label = options.label.trim() || 'shell';
    const existingWorkspace = snapshot.workspaces.find((w) => w.label === TERMBRIDGE_HERDR_WORKSPACE);

    let rootPane: HerdrPaneInfo | undefined;
    let createdTabId: string | undefined;
    try {
      if (existingWorkspace) {
        const res = await this.request('tab.create', {
          workspace_id: existingWorkspace.workspace_id,
          label,
          cwd,
          focus: false,
        });
        rootPane = res.result?.root_pane as HerdrPaneInfo | undefined;
      } else {
        const res = await this.request('workspace.create', {
          label: TERMBRIDGE_HERDR_WORKSPACE,
          cwd,
          focus: false,
        });
        rootPane = res.result?.root_pane as HerdrPaneInfo | undefined;
        const tab = res.result?.tab as { tab_id?: string } | undefined;
        createdTabId = typeof tab?.tab_id === 'string' ? tab.tab_id : undefined;
      }
    } catch (error) {
      if (isHerdrUnavailableRpcError(error)) {
        throw new HerdrCreateUnavailableError((error as Error).message);
      }
      throw error;
    }

    if (!rootPane?.pane_id) {
      throw new HerdrCreateUnavailableError('Herdr did not return a created pane');
    }

    const paneId = rootPane.pane_id;
    // Pane exists in Herdr from this point forward: never throw HerdrCreateUnavailableError.
    if (createdTabId) {
      await this.request('tab.rename', { tab_id: createdTabId, label }).catch(() => undefined);
    }
    await this.request('pane.rename', { pane_id: paneId, label }).catch(() => undefined);
    await this.refresh();

    const session = this.sessions.get(herdrSessionId(paneId));
    if (!session) {
      throw new Error(`Herdr created pane ${paneId} but it did not appear in session.snapshot`);
    }

    if (options.shellCommand && !options.deferLaunch) {
      this.enqueueLaunch(session, options.shellCommand);
    }
    return session;
  }

  /** Queue an interactive agent launch into a freshly created Herdr pane. */
  launchSession(session: HerdrSession, shellCommand: string): void {
    this.enqueueLaunch(session, shellCommand);
  }

  private enqueueLaunch(session: HerdrSession, shellCommand: string): void {
    const previous = this.inputTails.get(session.id) || Promise.resolve();
    const current = previous
      .catch(() => undefined)
      .then(async () => {
        await this.waitForShellReady(session);
        if (this.sessions.get(session.id) !== session) return;
        // Prefix with a space so shells with HIST_IGNORE_SPACE stay clean.
        await this.writeNow(session, Buffer.from(` ${shellCommand}\r`, 'utf8'), 'launch');
      })
      .catch((error) => {
        this.opts.log?.(`[host] Herdr agent launch failed in ${session.id}: ${(error as Error).message}`);
      });
    this.inputTails.set(session.id, current);
    void current.finally(() => {
      if (this.inputTails.get(session.id) === current) this.inputTails.delete(session.id);
    });
  }

  private async waitForShellReady(session: HerdrSession): Promise<void> {
    const deadline = Date.now() + this.shellReadyTimeoutMs;
    let sawOutput = false;
    while (Date.now() < deadline && this.sessions.get(session.id) === session) {
      try {
        const response = await this.request('pane.read', {
          pane_id: session.paneId,
          source: 'visible',
          format: 'text',
          strip_ansi: true,
        }, 1_000);
        const read = response.result?.read as { text?: string } | undefined;
        if (read?.text && read.text.trim().length > 0) {
          sawOutput = true;
          break;
        }
      } catch {
        break;
      }
      if (this.shellReadyPollMs > 0) {
        await new Promise((resolve) => setTimeout(resolve, this.shellReadyPollMs));
      }
    }
    if (sawOutput && this.shellReadySettleMs > 0 && this.sessions.get(session.id) === session) {
      await new Promise((resolve) => setTimeout(resolve, this.shellReadySettleMs));
    }
  }

  removeViewer(session: HerdrSession, clientId: number, sid: number): void {
    for (const viewer of session.viewers) {
      if (viewer.clientId === clientId && viewer.sid === sid) {
        viewer.terminal?.close();
        viewer.history?.close();
      }
    }
    session.viewers = session.viewers.filter((viewer) => !(viewer.clientId === clientId && viewer.sid === sid));
    this.inputDecoders.delete(`${session.id}\0client:${clientId}:${sid}`);
    if (session.viewers.length === 0) this.clearSessionWatchTimers(session.id);
  }

  removeViewersForClient(clientId: number): void {
    for (const session of this.sessions.values()) {
      for (const viewer of session.viewers) if (viewer.clientId === clientId) {
        viewer.terminal?.close(); viewer.history?.close();
      }
      session.viewers = session.viewers.filter((viewer) => viewer.clientId !== clientId);
      if (session.viewers.length === 0) this.clearSessionWatchTimers(session.id);
    }
    const marker = `\0client:${clientId}:`;
    for (const key of this.inputDecoders.keys()) {
      if (key.includes(marker)) this.inputDecoders.delete(key);
    }
  }

  writeViewer(session: HerdrSession, clientId: number, sid: number, data: Buffer): Promise<void> {
    const viewer = session.viewers.find((v) => v.clientId === clientId && v.sid === sid);
    if (!viewer) return Promise.reject(new Error('Terminal session is not attached'));
    if (viewer.terminal) { viewer.terminal.write(data); return Promise.resolve(); }
    viewer.history?.resume();
    return this.write(session, data, `client:${clientId}:${sid}`);
  }

  scrollViewer(session: HerdrSession, clientId: number, sid: number, direction: 'up' | 'down', lines: number): boolean {
    const viewer = session.viewers.find(v => v.clientId === clientId && v.sid === sid);
    if (!viewer || (!viewer.terminal && !viewer.history)) return false;
    if (viewer.terminal) viewer.terminal.scroll(direction, lines);
    else viewer.history?.scroll(direction, lines);
    return true;
  }

  resizeViewer(session: HerdrSession, clientId: number, sid: number, cols: number, rows: number): void {
    const viewer = session.viewers.find((v) => v.clientId === clientId && v.sid === sid);
    if (viewer) { viewer.rows = rows; viewer.terminal?.resize(cols, rows); }
  }

  write(session: HerdrSession, data: Buffer, inputSource = 'default'): Promise<void> {
    // Raw TTY input commonly arrives as one WebSocket frame per key. Keep all
    // requests for a pane ordered so a later Enter cannot overtake preceding
    // text while separate pane.send_input socket calls are still in flight.
    const previous = this.inputTails.get(session.id) || Promise.resolve();
    const current = previous
      .catch(() => undefined)
      .then(() => this.writeNow(session, data, inputSource));
    this.inputTails.set(session.id, current);
    return current.finally(() => {
      if (this.inputTails.get(session.id) === current) this.inputTails.delete(session.id);
    });
  }

  /** Rename a pane (and its agent record when present) through Herdr itself. */
  async rename(session: HerdrSession, rawLabel: string): Promise<string> {
    const label = rawLabel.replace(/[\u0000-\u001f\u007f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 80);
    if (!label) throw new Error('Session name must not be empty');
    if (session.agent) {
      await this.request('agent.rename', { target: session.paneId, name: label }).catch(() => undefined);
    }
    await this.request('pane.rename', { pane_id: session.paneId, label });
    session.name = label;
    await this.refresh().catch(() => undefined);
    return label;
  }

  /** Close a pane through Herdr itself, preserving Herdr as lifecycle owner. */
  async close(session: HerdrSession): Promise<void> {
    await this.request('pane.close', { pane_id: session.paneId });
    this.clearSessionWatchTimers(session.id);
    this.inputTails.delete(session.id);
    this.processSessionCache.delete(session.paneId);
    this.recentTextCache.delete(session.id);
    const prefix = `${session.id}\0`;
    for (const key of this.inputDecoders.keys()) {
      if (key.startsWith(prefix)) this.inputDecoders.delete(key);
    }
    if (this.sessions.delete(session.id)) this.opts.onExit(session);
  }

  private async writeNow(session: HerdrSession, data: Buffer, inputSource: string): Promise<void> {
    const decoderKey = `${session.id}\0${inputSource}`;
    let decoder = this.inputDecoders.get(decoderKey);
    if (!decoder) {
      decoder = new TerminalInputDecoder();
      this.inputDecoders.set(decoderKey, decoder);
    }
    const parts = decoder.decode(data);
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i]!;
      const previous = i > 0 ? parts[i - 1] : undefined;
      if (
        this.enterSettleDelayMs > 0
        && previous?.text
        && part.keys?.length === 1
        && part.keys[0] === 'enter'
      ) {
        await new Promise((resolve) => setTimeout(resolve, this.enterSettleDelayMs));
      }
      await this.request('pane.send_input', { pane_id: session.paneId, ...part });
      session.lastInputAt = Date.now();
      session.previewFingerprint = undefined;
      session.contextFingerprint = undefined;
    }
    session.lastInputAt = Date.now();
    session.previewFingerprint = undefined;
    session.contextFingerprint = undefined;
    if (session.viewers.some((viewer) => !viewer.terminal)) {
      this.scheduleInputEcho(session);
    }
  }

  private scheduleInputEcho(session: HerdrSession): void {
    const existing = this.inputEchoTimers.get(session.id);
    if (existing) clearTimeout(existing);
    const timer = setTimeout(() => {
      this.inputEchoTimers.delete(session.id);
      this.wakeWatcher(session.id);
    }, INPUT_ECHO_DELAY_MS);
    timer.unref?.();
    this.inputEchoTimers.set(session.id, timer);
  }

  private wakeWatcher(sessionId: string): void {
    const wake = this.pollWakeups.get(sessionId);
    if (!wake) return;
    this.pollWakeups.delete(sessionId);
    wake();
  }

  private clearSessionWatchTimers(sessionId: string): void {
    const echo = this.inputEchoTimers.get(sessionId);
    if (echo) {
      clearTimeout(echo);
      this.inputEchoTimers.delete(sessionId);
    }
    this.wakeWatcher(sessionId);
  }

  private waitForPollInterval(session: HerdrSession): Promise<void> {
    const now = Date.now();
    const recentlyTyped = Boolean(session.lastInputAt && now - session.lastInputAt < ACTIVE_INPUT_WINDOW_MS);
    const active = session.status === 'working' || session.liveWorking || recentlyTyped;
    const delayMs = active ? ACTIVE_POLL_INTERVAL_MS : POLL_INTERVAL_MS;
    return new Promise((resolve) => {
      let settled = false;
      const done = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (this.pollWakeups.get(session.id) === done) this.pollWakeups.delete(session.id);
        resolve();
      };
      const timer = setTimeout(done, delayMs);
      timer.unref?.();
      this.pollWakeups.set(session.id, done);
    });
  }

  private activityFingerprint(session: HerdrSession): string {
    return `${session.revision}:${session.stateChangeSeq ?? ''}:${session.completionSeq ?? ''}:${session.scrollMaxOffset ?? ''}:${session.status}:${session.hookStatus ?? ''}`;
  }

  private shouldReuseCachedScreen(session: HerdrSession, cachedFingerprint: string | undefined, fingerprint: string): boolean {
    if (cachedFingerprint !== fingerprint) return false;
    if (session.status === 'working' || session.liveWorking || session.hookStatus === 'working' || session.hookStatus === 'blocked') {
      return false;
    }
    if (session.viewers.length > 0) return false;
    const now = Date.now();
    if (session.lastInputAt && now - session.lastInputAt < 15_000) return false;
    // Periodically re-check idle/done/unknown panes so in-place spinners/tool runs
    // started on quiet panes are caught even when scrollMaxOffset and revision do not move.
    if (now - (session.lastScreenCheckAt ?? 0) >= 4_000) return false;
    return true;
  }

  async getPreview(session: HerdrSession): Promise<string | undefined> {
    const fingerprint = this.activityFingerprint(session);
    if (this.shouldReuseCachedScreen(session, session.previewFingerprint, fingerprint)) return session.preview;
    try {
      const response = await this.request('pane.read', {
        pane_id: session.paneId,
        // History reads can drive the application's own scrollback on alternate
        // screens. Background observation must never send implicit input.
        source: 'visible',
        format: 'text',
        strip_ansi: true,
      }, 2_000);
      const read = response.result?.read as { text?: string; revision?: number } | undefined;
      if (!read) return session.preview;
      const text = read.text || '';
      session.liveWorking = detectPaneWorkingStatus(text);
      session.lastScreenCheckAt = Date.now();
      session.preview = extractPanePreview(text);
      session.previewRevision = typeof read.revision === 'number' && read.revision > 0 ? read.revision : session.revision;
      session.previewFingerprint = fingerprint;
      return session.preview;
    } catch {
      return session.preview;
    }
  }

  /** Capture the current viewport without driving the running Agent's UI. */
  async getContext(session: HerdrSession): Promise<string | undefined> {
    const fingerprint = this.activityFingerprint(session);
    if (this.shouldReuseCachedScreen(session, session.contextFingerprint, fingerprint)) return session.context;
    try {
      const response = await this.request('pane.read', {
        pane_id: session.paneId,
        source: 'visible',
        format: 'text',
        strip_ansi: true,
      }, 3_000);
      const read = response.result?.read as { text?: string; revision?: number } | undefined;
      if (!read) return session.context;
      const rawText = read.text || '';
      const text = rawText.trim();
      session.liveWorking = detectPaneWorkingStatus(rawText);
      session.lastScreenCheckAt = Date.now();
      session.context = text.length <= 16_000 ? text : text.slice(text.length - 16_000);
      session.contextRevision = typeof read.revision === 'number' && read.revision > 0 ? read.revision : session.revision;
      session.contextFingerprint = fingerprint;
      if (text) {
        session.preview = extractPanePreview(rawText) || session.preview;
        session.previewRevision = session.contextRevision;
        session.previewFingerprint = fingerprint;
      }
      return session.context;
    } catch {
      return session.context;
    }
  }

  /** On-demand bounded recent scrollback read for Cmd+Shift+P quick search (never drives UI). */
  async readRecentText(session: HerdrSession, lines = 300, maxChars = 12_000): Promise<string | undefined> {
    const now = Date.now();
    const cached = this.recentTextCache.get(session.id);
    if (cached && cached.revision === session.revision && now - cached.at < SEARCH_CORPUS_CACHE_TTL_MS) {
      return cached.text;
    }
    try {
      const response = await this.request('pane.read', {
        pane_id: session.paneId,
        source: 'recent',
        format: 'text',
        strip_ansi: true,
        lines: Math.max(40, Math.min(600, lines)),
      }, 2_000);
      const read = response.result?.read as { text?: string; revision?: number } | undefined;
      const trimmed = (read?.text || '').trim();
      if (!trimmed) return session.context;
      const bounded = trimmed.length <= maxChars ? trimmed : trimmed.slice(trimmed.length - maxChars);
      const rev = typeof read?.revision === 'number' && read.revision > 0 ? read.revision : session.revision;
      this.recentTextCache.set(session.id, { revision: rev, text: bounded, at: now });
      return bounded;
    } catch {
      return cached?.text ?? session.context;
    }
  }

  private async readScreen(
    session: HerdrSession,
    cache = true,
  ): Promise<Buffer> {
    const response = await this.request('pane.read', {
      pane_id: session.paneId,
      source: 'visible',
      format: 'ansi',
      strip_ansi: false,
    });
    const read = response.result?.read as { text?: string; revision?: number } | undefined;
    if (!read) throw new Error(`Herdr returned no screen for ${session.paneId}`);
    if (cache && typeof read.revision === 'number') session.revision = Math.max(session.revision, read.revision);
    const text = read.text || '';
    if (cache) {
      session.lastScreen = text;
      session.liveWorking = detectPaneWorkingStatus(text);
      session.lastScreenCheckAt = Date.now();
    }
    return Buffer.from(REDRAW + text, 'utf8');
  }

  private async readMobilePresentation(
    session: HerdrSession,
    requestedLines?: number,
  ): Promise<{
    screen: Buffer;
    transcript: MobileTranscriptSnapshot;
  }> {
    const hasScrollback = (session.scrollMaxOffset ?? 0) > 0;
    const useRecent = requestedLines !== undefined || hasScrollback;
    const targetLines = useRecent
      ? Math.max(80, Math.min(MAX_MOBILE_SCROLLBACK_LINES, Math.floor(requestedLines ?? DEFAULT_MOBILE_SCROLLBACK_LINES)))
      : undefined;
    const params: Record<string, unknown> = useRecent
      ? {
          pane_id: session.paneId,
          source: 'recent',
          format: 'ansi',
          strip_ansi: false,
          lines: targetLines,
        }
      : {
          pane_id: session.paneId,
          // Keep passive alternate-screen observation free of implicit desktop scrolling;
          // explicit user scroll-up passes `requestedLines` to load deeper history on demand.
          source: 'visible',
          format: 'ansi',
          strip_ansi: false,
        };
    const response = await this.request('pane.read', params);
    const read = response.result?.read as { text?: string; revision?: number; truncated?: boolean } | undefined;
    if (!read) throw new Error(`Herdr returned no mobile transcript for ${session.paneId}`);
    const revision = typeof read.revision === 'number' ? read.revision : session.revision;
    session.revision = Math.max(session.revision, revision);
    const text = read.text || '';
    session.liveWorking = detectPaneWorkingStatus(text);
    session.lastScreenCheckAt = Date.now();
    const links = await this.resolveTranscriptLinks(session);
    const rawLineCount = text ? text.split('\n').length : 0;
    const totalAvailable = (session.scrollMaxOffset ?? 0) + (session.rows || 24);
    const hasMore = useRecent
      ? (read.truncated === true || (hasScrollback && (targetLines ?? 0) < totalAvailable && rawLineCount >= Math.min(targetLines ?? 0, 80)))
      : (rawLineCount >= Math.max(10, (session.rows || 24) - 6));
    return {
      screen: renderMobilePaneText(text),
      transcript: { revision, lines: parseMobileTranscript(text, links), hasMore },
    };
  }

  private async readScreens(session: HerdrSession, terminal?: Buffer): Promise<HerdrScreens> {
    const screens: HerdrScreens = { terminal: terminal || await this.readScreen(session) };
    const mobileViewers = session.viewers.filter((viewer) => viewer.presentation === 'mobile');
    if (mobileViewers.length > 0) {
      let maxRequested: number | undefined;
      for (const viewer of mobileViewers) {
        if (typeof viewer.mobileLines === 'number') {
          maxRequested = maxRequested === undefined ? viewer.mobileLines : Math.max(maxRequested, viewer.mobileLines);
        }
      }
      const mobile = await this.readMobilePresentation(session, maxRequested);
      screens.mobile = mobile.screen;
      screens.mobileTranscript = mobile.transcript;
    }
    return screens;
  }

  private async emitScreenIfChanged(session: HerdrSession): Promise<void> {
    const previousScreen = session.lastScreen;
    const previousRevision = session.revision;
    const screen = await this.readScreen(session);
    if (session.lastScreen === previousScreen && session.revision === previousRevision) return;
    this.opts.onOutput(session, await this.readScreens(session, screen));
  }

  private startWatching(session: HerdrSession): void {
    if (session.watching) return;
    session.watching = true;
    void this.watch(session);
  }

  private async watch(session: HerdrSession): Promise<void> {
    try {
      while (session.viewers.length > 0 && this.sessions.get(session.id) === session) {
        try {
          if (this.outputMode === 'poll') {
            await this.waitForPollInterval(session);
            if (session.viewers.length === 0 || this.sessions.get(session.id) !== session) break;
            await this.emitScreenIfChanged(session);
            continue;
          }
          await this.request(
            'events.wait',
            {
              match_event: { event: 'pane_output_changed', pane_id: session.paneId, min_revision: session.revision },
              timeout_ms: WAIT_TIMEOUT_MS,
            },
            WAIT_TIMEOUT_MS + LOCAL_TIMEOUT_GRACE_MS,
          );
          await this.emitScreenIfChanged(session);
        } catch (error) {
          if (/pane_not_found/i.test((error as Error).message)) {
            this.sessions.delete(session.id);
            this.opts.onExit(session);
            break;
          }
          if (/unsupported_event_wait_match/i.test((error as Error).message)) {
            this.outputMode = 'poll';
            if (!this.pollingAnnounced) {
              this.pollingAnnounced = true;
              this.opts.log?.('[host] Herdr output wait is unavailable; using attached-pane screen polling');
            }
            continue;
          }
          // Herdr reports wait timeouts as ordinary API errors. Use the timeout
          // as a low-frequency heartbeat so a missed event cannot freeze a
          // Working pane indefinitely.
          if (/timeout/i.test((error as Error).message)) {
            try {
              await this.emitScreenIfChanged(session);
            } catch (readError) {
              if (/pane_not_found/i.test((readError as Error).message)) {
                this.sessions.delete(session.id);
                this.opts.onExit(session);
                break;
              }
            }
            continue;
          }
          await new Promise((resolve) => setTimeout(resolve, 500));
        }
      }
    } finally {
      session.watching = false;
      if (session.viewers.length > 0 && this.sessions.get(session.id) === session) this.startWatching(session);
    }
  }

  private request(method: string, params: Record<string, unknown>, timeoutMs = 5_000): Promise<ApiResponse> {
    const id = `tb-herdr-${process.pid}-${++this.seq}`;
    return new Promise<ApiResponse>((resolve, reject) => {
      const socket = net.createConnection(this.socketPath);
      let buffer = '';
      let settled = false;
      const finish = (error?: Error, response?: ApiResponse) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        socket.destroy();
        if (error) reject(error);
        else resolve(response!);
      };
      const timer = setTimeout(() => finish(new Error(`${method} timed out after ${timeoutMs}ms`)), timeoutMs);
      socket.on('connect', () => socket.write(JSON.stringify({ id, method, params }) + '\n'));
      socket.on('data', (chunk) => {
        buffer += chunk.toString('utf8');
        const newline = buffer.indexOf('\n');
        if (newline === -1) return;
        try {
          const response = JSON.parse(buffer.slice(0, newline)) as ApiResponse;
          if (response.id !== id) return finish(new Error(`unexpected Herdr response id ${response.id}`));
          if (response.error) return finish(new Error(`${response.error.code}: ${response.error.message}`));
          finish(undefined, response);
        } catch (error) {
          finish(error as Error);
        }
      });
      socket.on('error', (error) => finish(error));
      socket.on('close', () => {
        if (!settled) finish(new Error(`Herdr closed the socket during ${method}`));
      });
    });
  }
}
