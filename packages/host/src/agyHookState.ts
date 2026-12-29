import {
  chmodSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  unlinkSync,
  watch as fsWatch,
  writeFileSync,
  type FSWatcher,
} from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

export type AgyHookLifecycleState = 'working' | 'blocked' | 'done' | 'error' | 'idle';
export type AgyHookStatusKind = 'permission' | 'question' | 'auth';

export interface AgyHookStateRecord {
  version: 1;
  agent: 'agy';
  conversationId: string;
  paneId?: string;
  cwd?: string;
  agentPid: number;
  event: string;
  state: AgyHookLifecycleState;
  statusKind?: AgyHookStatusKind;
  statusTitle?: string;
  fullyIdle?: boolean;
  terminationReason?: string;
  updatedAt: number;
}

export interface AgyHookInstallOptions {
  homeDir?: string;
  geminiConfigDir?: string;
  hooksJsonPath?: string;
  hookScriptPath?: string;
  stateDir?: string;
  pythonBin?: string;
}

export interface AgyHookInstallResult {
  installed: boolean;
  changed: boolean;
  hookScriptPath: string;
  hooksJsonPath: string;
  reason?: string;
}

export interface AgyHookStoreOptions {
  stateDir?: string;
  isPidAlive?: (pid: number) => boolean;
  now?: () => number;
  maxActiveAgeMs?: number;
  maxTerminalAgeMs?: number;
}

const VALID_STATES = new Set<string>(['working', 'blocked', 'done', 'error', 'idle']);
const VALID_KINDS = new Set<string>(['permission', 'question', 'auth']);
const DEFAULT_MAX_ACTIVE_AGE_MS = 2 * 60 * 60 * 1_000;
const DEFAULT_MAX_TERMINAL_AGE_MS = 24 * 60 * 60 * 1_000;

const STATE_PRIORITY: Record<AgyHookLifecycleState, number> = {
  blocked: 5,
  working: 4,
  error: 3,
  done: 2,
  idle: 1,
};

export function defaultAgyHookStateDir(home = homedir()): string {
  return process.env.TB_AGY_HOOK_STATE_DIR?.trim() || join(home, '.termbridge', 'agent-hooks');
}

export function defaultAgyHookScriptPath(home = homedir()): string {
  return join(home, '.termbridge', 'hooks', 'agy-lifecycle.py');
}

export function defaultGeminiConfigDir(home = homedir()): string {
  return join(home, '.gemini', 'config');
}

function shellSingleQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

/**
 * Self-contained Python 3 Antigravity CLI lifecycle hook script.
 * Writes minimal, secret-free protocol state into `~/.termbridge/agent-hooks/`
 * and always emits `{}` on stdout so it never disrupts the agent loop.
 */
export function buildAgyLifecycleHookScript(defaultStateDir?: string): string {
  const fallbackDirExpr = defaultStateDir
    ? JSON.stringify(defaultStateDir)
    : 'os.path.join(os.path.expanduser("~"), ".termbridge", "agent-hooks")';
  return `#!/usr/bin/env python3
# Managed by TermBridge — Antigravity CLI lifecycle status hook.
# Records protocol-level turn/tool/stop state (no prompts or secrets) for TermBridge Host.
import json
import os
import re
import subprocess
import sys
import time

SHELL_NAMES = {"sh", "bash", "zsh", "dash", "ksh", "fish"}


def emit_and_exit() -> None:
    sys.stdout.write("{}\\n")
    sys.stdout.flush()
    raise SystemExit(0)


def resolve_agent_pid() -> int:
    pid = os.getppid()
    if pid <= 1:
        return pid
    cur = pid
    for _ in range(5):
        try:
            out = subprocess.check_output(
                ["ps", "-o", "ppid=,comm=", "-p", str(cur)],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=0.3,
            ).strip()
        except Exception:
            break
        if not out:
            break
        parts = out.split(None, 1)
        if len(parts) < 2:
            break
        comm = os.path.basename(parts[1].strip()).lstrip("-").lower()
        if comm not in SHELL_NAMES:
            return cur
        try:
            nxt = int(parts[0])
        except ValueError:
            break
        if nxt <= 1 or nxt == cur:
            break
        cur = nxt
    return pid


def non_empty_str(value):
    return value.strip() if isinstance(value, str) and value.strip() else None


def map_event(payload: dict):
    event = non_empty_str(payload.get("hookEventName")) or ""
    status_kind = None
    status_title = None
    fully_idle = payload.get("fullyIdle") if isinstance(payload.get("fullyIdle"), bool) else None
    termination_reason = non_empty_str(payload.get("terminationReason"))

    if event == "SessionStart":
        state = "idle"
    elif event in ("PreInvocation", "PostInvocation", "PostToolUse"):
        state = "working"
    elif event == "PreToolUse":
        tool_call = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
        tool_name = non_empty_str(tool_call.get("name")) or ""
        if tool_name == "ask_question":
            state = "blocked"
            status_kind = "question"
            status_title = "等待回答"
        else:
            state = "working"
    elif event == "Stop":
        if termination_reason == "USER_CANCELED":
            state = "idle"
        elif termination_reason == "ERROR":
            state = "error"
            status_title = "执行出错"
        elif fully_idle is False:
            state = "working"
            status_title = "等待后台任务"
        else:
            state = "done"
    else:
        return None

    return {
        "event": event,
        "state": state,
        "statusKind": status_kind,
        "statusTitle": status_title,
        "fullyIdle": fully_idle,
        "terminationReason": termination_reason,
    }


def main() -> None:
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        emit_and_exit()
    if not isinstance(payload, dict):
        emit_and_exit()

    conversation_id = non_empty_str(payload.get("conversationId"))
    if not conversation_id:
        emit_and_exit()

    mapped = map_event(payload)
    if mapped is None:
        emit_and_exit()

    state_dir = non_empty_str(os.environ.get("TB_AGY_HOOK_STATE_DIR")) or ${fallbackDirExpr}
    pane_id = non_empty_str(os.environ.get("HERDR_PANE_ID"))
    cwd = non_empty_str(payload.get("cwd"))
    agent_pid = resolve_agent_pid()

    record = {
        "version": 1,
        "agent": "agy",
        "conversationId": conversation_id,
        "agentPid": agent_pid,
        "event": mapped["event"],
        "state": mapped["state"],
        "updatedAt": int(time.time() * 1000),
    }
    if pane_id:
        record["paneId"] = pane_id
    if cwd:
        record["cwd"] = cwd
    if mapped["statusKind"]:
        record["statusKind"] = mapped["statusKind"]
    if mapped["statusTitle"]:
        record["statusTitle"] = mapped["statusTitle"]
    if mapped["fullyIdle"] is not None:
        record["fullyIdle"] = mapped["fullyIdle"]
    if mapped["terminationReason"]:
        record["terminationReason"] = mapped["terminationReason"]

    safe_id = re.sub(r"[^A-Za-z0-9_.-]+", "_", conversation_id)[:96]
    try:
        os.makedirs(state_dir, mode=0o700, exist_ok=True)
        final_path = os.path.join(state_dir, f"conv-{safe_id}.json")
        tmp_path = f"{final_path}.{os.getpid()}.tmp"
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(record, handle, ensure_ascii=False)
            handle.write("\\n")
        os.replace(tmp_path, final_path)
    except Exception:
        pass

    emit_and_exit()


if __name__ == "__main__":
    main()
`;
}

function desiredHooksEntry(hookScriptPath: string, pythonBin: string): Record<string, unknown> {
  const command = `exec ${pythonBin} ${shellSingleQuote(hookScriptPath)}`;
  const handler = { type: 'command', command, timeout: 5 };
  return {
    SessionStart: [handler],
    PreInvocation: [handler],
    PreToolUse: [
      {
        matcher: 'ask_question',
        hooks: [handler],
      },
    ],
    PostToolUse: [
      {
        matcher: 'ask_question',
        hooks: [handler],
      },
    ],
    Stop: [handler],
  };
}

/**
 * Idempotently install TermBridge's `agy` lifecycle hook alongside existing hooks
 * (e.g. Herdr's `"herdr"` entry) in `~/.gemini/config/hooks.json`.
 */
export function installAgyLifecycleHook(options: AgyHookInstallOptions = {}): AgyHookInstallResult {
  const home = options.homeDir ?? homedir();
  const geminiConfigDir = options.geminiConfigDir ?? defaultGeminiConfigDir(home);
  const hooksJsonPath = options.hooksJsonPath ?? join(geminiConfigDir, 'hooks.json');
  const hookScriptPath = options.hookScriptPath ?? defaultAgyHookScriptPath(home);
  const pythonBin = options.pythonBin ?? 'python3';

  if (!existsSync(geminiConfigDir)) {
    return {
      installed: false,
      changed: false,
      hookScriptPath,
      hooksJsonPath,
      reason: 'gemini_config_missing',
    };
  }

  let changed = false;

  // 1. Write hook script atomically when missing or outdated.
  const desiredScript = buildAgyLifecycleHookScript(options.stateDir);
  mkdirSync(dirname(hookScriptPath), { recursive: true, mode: 0o700 });
  const existingScript = existsSync(hookScriptPath) ? readFileSync(hookScriptPath, 'utf8') : undefined;
  if (existingScript !== desiredScript) {
    const tmpScript = `${hookScriptPath}.${process.pid}.tmp`;
    writeFileSync(tmpScript, desiredScript, { mode: 0o755 });
    renameSync(tmpScript, hookScriptPath);
    changed = true;
  } else {
    try {
      chmodSync(hookScriptPath, 0o755);
    } catch { /* ignore */ }
  }

  // 2. Merge ONLY the `"termbridge"` top-level key in hooks.json, preserving all other keys.
  let hooksConfig: Record<string, unknown> = {};
  if (existsSync(hooksJsonPath)) {
    try {
      const parsed = JSON.parse(readFileSync(hooksJsonPath, 'utf8')) as unknown;
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return {
          installed: false,
          changed,
          hookScriptPath,
          hooksJsonPath,
          reason: 'invalid_hooks_json',
        };
      }
      hooksConfig = parsed as Record<string, unknown>;
    } catch {
      return {
        installed: false,
        changed,
        hookScriptPath,
        hooksJsonPath,
        reason: 'invalid_hooks_json',
      };
    }
  }

  const desiredEntry = desiredHooksEntry(hookScriptPath, pythonBin);
  if (JSON.stringify(hooksConfig.termbridge) !== JSON.stringify(desiredEntry)) {
    const nextConfig = { ...hooksConfig, termbridge: desiredEntry };
    const tmpHooks = `${hooksJsonPath}.${process.pid}.tmp`;
    writeFileSync(tmpHooks, `${JSON.stringify(nextConfig, null, 2)}\n`, { mode: 0o644 });
    renameSync(tmpHooks, hooksJsonPath);
    changed = true;
  }

  return {
    installed: true,
    changed,
    hookScriptPath,
    hooksJsonPath,
  };
}

export function isProcessAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException)?.code;
    return code === 'EPERM';
  }
}

function parseRecord(raw: unknown): AgyHookStateRecord | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  if (obj.version !== 1 || obj.agent !== 'agy') return undefined;
  if (typeof obj.conversationId !== 'string' || !obj.conversationId.trim()) return undefined;
  if (typeof obj.agentPid !== 'number' || !Number.isInteger(obj.agentPid) || obj.agentPid <= 0) return undefined;
  if (typeof obj.state !== 'string' || !VALID_STATES.has(obj.state)) return undefined;
  if (typeof obj.updatedAt !== 'number' || !Number.isFinite(obj.updatedAt) || obj.updatedAt <= 0) return undefined;
  const statusKind = typeof obj.statusKind === 'string' && VALID_KINDS.has(obj.statusKind)
    ? obj.statusKind as AgyHookStatusKind
    : undefined;
  const statusTitle = typeof obj.statusTitle === 'string' && obj.statusTitle.trim()
    ? obj.statusTitle.trim().slice(0, 120)
    : undefined;
  return {
    version: 1,
    agent: 'agy',
    conversationId: obj.conversationId.trim(),
    ...(typeof obj.paneId === 'string' && obj.paneId.trim() ? { paneId: obj.paneId.trim() } : {}),
    ...(typeof obj.cwd === 'string' && obj.cwd.trim() ? { cwd: obj.cwd.trim() } : {}),
    agentPid: obj.agentPid,
    event: typeof obj.event === 'string' ? obj.event : '',
    state: obj.state as AgyHookLifecycleState,
    ...(statusKind ? { statusKind } : {}),
    ...(statusTitle ? { statusTitle } : {}),
    ...(typeof obj.fullyIdle === 'boolean' ? { fullyIdle: obj.fullyIdle } : {}),
    ...(typeof obj.terminationReason === 'string' && obj.terminationReason.trim()
      ? { terminationReason: obj.terminationReason.trim() }
      : {}),
    updatedAt: obj.updatedAt,
  };
}

interface CachedFile {
  mtimeMs: number;
  size: number;
  record: AgyHookStateRecord;
}

export class AgyHookStateStore {
  readonly stateDir: string;
  private readonly isPidAlive: (pid: number) => boolean;
  private readonly now: () => number;
  private readonly maxActiveAgeMs: number;
  private readonly maxTerminalAgeMs: number;
  private readonly fileCache = new Map<string, CachedFile>();
  private watcher: FSWatcher | undefined;
  private debounceTimer: NodeJS.Timeout | undefined;

  constructor(options: AgyHookStoreOptions = {}) {
    this.stateDir = options.stateDir ?? defaultAgyHookStateDir();
    this.isPidAlive = options.isPidAlive ?? isProcessAlive;
    this.now = options.now ?? Date.now;
    this.maxActiveAgeMs = options.maxActiveAgeMs ?? DEFAULT_MAX_ACTIVE_AGE_MS;
    this.maxTerminalAgeMs = options.maxTerminalAgeMs ?? DEFAULT_MAX_TERMINAL_AGE_MS;
  }

  /** Read all live, unexpired Agy hook records, pruning dead-PID files best-effort. */
  load(): AgyHookStateRecord[] {
    if (!existsSync(this.stateDir)) {
      this.fileCache.clear();
      return [];
    }
    let names: string[];
    try {
      names = readdirSync(this.stateDir);
    } catch {
      return [];
    }
    const now = this.now();
    const presentFiles = new Set<string>();
    const live: AgyHookStateRecord[] = [];

    for (const name of names) {
      if (!name.endsWith('.json') || name.endsWith('.tmp')) continue;
      presentFiles.add(name);
      const fullPath = join(this.stateDir, name);
      let stat;
      try {
        stat = statSync(fullPath);
      } catch {
        continue;
      }
      if (!stat.isFile() || stat.size === 0 || stat.size > 16_384) continue;

      let record: AgyHookStateRecord | undefined;
      const cached = this.fileCache.get(name);
      if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
        record = cached.record;
      } else {
        try {
          record = parseRecord(JSON.parse(readFileSync(fullPath, 'utf8')));
          if (record) {
            this.fileCache.set(name, { mtimeMs: stat.mtimeMs, size: stat.size, record });
          } else {
            this.fileCache.delete(name);
          }
        } catch {
          this.fileCache.delete(name);
          continue;
        }
      }
      if (!record) continue;

      const ageMs = now - record.updatedAt;
      const isActive = record.state === 'working' || record.state === 'blocked';
      const maxAge = isActive ? this.maxActiveAgeMs : this.maxTerminalAgeMs;
      const expired = ageMs > maxAge;
      const alive = this.isPidAlive(record.agentPid);

      if (!alive || expired) {
        this.fileCache.delete(name);
        if (!alive || ageMs > this.maxTerminalAgeMs) {
          try {
            unlinkSync(fullPath);
          } catch { /* ignore */ }
        }
        continue;
      }

      live.push(record);
    }

    for (const key of this.fileCache.keys()) {
      if (!presentFiles.has(key)) this.fileCache.delete(key);
    }

    return live;
  }

  /**
   * Resolve the authoritative hook record for an Agy session.
   * - Active (`blocked` / `working`) records on the pane (parent or live child subagents)
   *   keep the pane active as long as they are not superseded by a newer terminal
   *   `Stop(fullyIdle: true)` on the parent conversation.
   * - A child subagent finishing (`done`) never clobbers a still-working parent.
   */
  resolve(
    query: { paneId?: string; conversationId?: string },
    records?: readonly AgyHookStateRecord[],
  ): AgyHookStateRecord | undefined {
    const list = records ?? this.load();
    const convId = query.conversationId?.trim();
    const paneId = query.paneId?.trim();

    const parent = convId ? list.find((r) => r.conversationId === convId) : undefined;
    const paneRecords = paneId ? list.filter((r) => r.paneId === paneId) : [];

    const parentTerminalAt = parent
      && (parent.state === 'done' || parent.state === 'idle' || parent.state === 'error')
      && parent.fullyIdle !== false
      ? parent.updatedAt
      : 0;

    const activeCandidates: AgyHookStateRecord[] = [];
    if (parent && (parent.state === 'blocked' || parent.state === 'working')) {
      activeCandidates.push(parent);
    }
    for (const record of paneRecords) {
      if (record === parent) continue;
      if ((record.state === 'blocked' || record.state === 'working') && record.updatedAt > parentTerminalAt) {
        activeCandidates.push(record);
      }
    }
    if (activeCandidates.length > 0) {
      activeCandidates.sort((a, b) => {
        const rankDiff = STATE_PRIORITY[b.state] - STATE_PRIORITY[a.state];
        if (rankDiff !== 0) return rankDiff;
        if (a === parent) return -1;
        if (b === parent) return 1;
        return b.updatedAt - a.updatedAt;
      });
      return activeCandidates[0];
    }

    if (parent) return parent;
    if (paneRecords.length === 0) return undefined;
    paneRecords.sort((a, b) => {
      const rankDiff = STATE_PRIORITY[b.state] - STATE_PRIORITY[a.state];
      if (rankDiff !== 0) return rankDiff;
      return b.updatedAt - a.updatedAt;
    });
    return paneRecords[0];
  }

  /** Watch the hook state directory so turn transitions propagate in ~200ms instead of waiting for poll intervals. */
  watch(onChange: () => void, debounceMs = 150): void {
    this.close();
    try {
      mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
      this.watcher = fsWatch(this.stateDir, () => {
        if (this.debounceTimer) clearTimeout(this.debounceTimer);
        this.debounceTimer = setTimeout(() => {
          this.debounceTimer = undefined;
          onChange();
        }, debounceMs);
        this.debounceTimer.unref?.();
      });
      this.watcher.unref?.();
    } catch {
      // Watching is an optimization; periodic refresh still loads hook state.
    }
  }

  close(): void {
    if (this.debounceTimer) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = undefined;
    }
    if (this.watcher) {
      try {
        this.watcher.close();
      } catch { /* ignore */ }
      this.watcher = undefined;
    }
  }
}
