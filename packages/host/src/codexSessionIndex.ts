/**
 * Verifiable Codex session lookup via Codex's own `session_index.jsonl` and
 * rollout `session_meta` headers.
 *
 * Why this exists: modern Codex (`app-server --managed-daemon`) runs a single
 * shared background daemon that inherits `HERDR_PANE_ID` from whichever pane
 * spawned it first. Subsequent `codex` panes never receive their own
 * `SessionStart` hook (`agent_session` stays absent) and instead overwrite that
 * first pane's `agent_session`.
 *
 * This module never guesses by "newest file" or `cwd` alone:
 * - It extracts the exact `thread_name` Codex renders into the pane's own
 *   terminal title (`<thread_name> | <cwd_basename>`).
 * - It matches exact `thread_name` entries in `~/.codex/session_index.jsonl`.
 * - It verifies every candidate against its rollout file's `session_meta`
 *   header (exact session id + normalized `cwd`) and accepts ONLY a unique
 *   unambiguous match.
 * - It also detects when a `herdr:codex` hook session contradicts the pane's
 *   own terminal title (the daemon-hijack signature).
 */

import { open, readdir, readFile, realpath, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { codexDaysOf, isCodexRolloutForSession } from './agentChat/transcriptLocator.js';

const SESSION_ID_PATTERN = /^[0-9a-fA-F][0-9a-fA-F-]{19,79}$/;
const LEADING_SPINNER = /^[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⢿⣻⣽⣾⣷⣯⣟⡿⣿]\s+/;
const GENERIC_TITLES = new Set(['codex', 'claude', 'agy', 'shell', 'zsh', 'bash', 'sh', 'fish', 'tmux']);
const HEADER_READ_BYTES = 64 * 1024;
const CODEX_SCAN_DEPTH = 3;
const CODEX_SCAN_DIRS = 8;
const MIN_TRUNCATED_PREFIX_CODEPOINTS = 12;

function stripTrailingEllipsis(value: string): { prefix: string; truncated: boolean } {
  if (value.endsWith('...')) {
    return { prefix: value.slice(0, -3), truncated: true };
  }
  if (value.endsWith('…')) {
    return { prefix: value.slice(0, -1), truncated: true };
  }
  return { prefix: value, truncated: false };
}

function hasSufficientTruncatedPrefix(prefix: string): boolean {
  let count = 0;
  for (const _ of prefix.trim()) {
    count += 1;
    if (count >= MIN_TRUNCATED_PREFIX_CODEPOINTS) return true;
  }
  return false;
}

/**
 * True when a pane's OSC terminal title candidate and a `session_index.jsonl`
 * `thread_name` refer to the same prompt, accounting for Codex truncating OSC
 * titles at ~45 codepoints + `...` while `session_index.jsonl` truncates at
 * ~60 codepoints + `…`.
 */
export function codexThreadNamesMatch(paneCandidate: string, indexedName: string): boolean {
  if (paneCandidate === indexedName) return true;
  const pane = stripTrailingEllipsis(paneCandidate);
  const indexed = stripTrailingEllipsis(indexedName);
  if (pane.truncated && hasSufficientTruncatedPrefix(pane.prefix) && indexed.prefix.startsWith(pane.prefix)) {
    return true;
  }
  if (indexed.truncated && hasSufficientTruncatedPrefix(indexed.prefix) && pane.prefix.startsWith(indexed.prefix)) {
    return true;
  }
  return false;
}

interface CachedIndex {
  stamp: string;
  byId: Map<string, string>;
  byName: Map<string, string[]>;
}

interface RolloutMeta {
  id: string;
  cwd?: string;
  path: string;
}

/**
 * Extract candidate Codex `thread_name` values from a pane's terminal title.
 *
 * Codex formats titles as:
 * - `[<spinner> ]<thread_name> | <cwd_basename>`
 * - `[ ! ] Action Required | <thread_name> | <cwd_basename>` (or similar status prefix)
 *
 * Returns candidates ordered from most-specific to fallback, filtering out
 * empty, generic, or shell-path titles so callers never match an untitled shell.
 */
export function extractCodexThreadNameCandidates(terminalTitle: string | undefined): string[] {
  if (!terminalTitle) return [];
  const cleaned = terminalTitle.replace(LEADING_SPINNER, '').trim();
  if (!cleaned) return [];

  const parts = cleaned.split(' | ').map((part) => part.trim()).filter(Boolean);
  const rawCandidates: string[] = [];
  if (parts.length >= 2) {
    rawCandidates.push(parts.slice(0, -1).join(' | '));
    if (parts.length >= 3) {
      rawCandidates.push(parts[parts.length - 2]!);
    }
  } else if (parts.length === 1) {
    rawCandidates.push(parts[0]!);
  }

  const seen = new Set<string>();
  const valid: string[] = [];
  for (const candidate of rawCandidates) {
    const normalized = candidate.replace(LEADING_SPINNER, '').trim();
    if (!normalized || normalized.length > 500) continue;
    if (GENERIC_TITLES.has(normalized.toLowerCase())) continue;
    if (/^(?:\/|~\/|\.\/|\.\.\/)/.test(normalized) || /^[^\s@]+@[^\s:]+:/.test(normalized)) {
      continue;
    }
    if (!seen.has(normalized)) {
      seen.add(normalized);
      valid.push(normalized);
    }
  }
  return valid;
}

/** Primary extracted Codex `thread_name` from a terminal title. */
export function extractCodexThreadName(terminalTitle: string | undefined): string | undefined {
  return extractCodexThreadNameCandidates(terminalTitle)[0];
}

export class CodexSessionIndex {
  private readonly home: string;
  private indexCache?: CachedIndex;
  private readonly rolloutMetaCache = new Map<string, RolloutMeta | null>();

  constructor(home?: string) {
    this.home = home ?? homedir();
  }

  /** Latest `thread_name` recorded by Codex for `sessionId`, if any. */
  async threadNameFor(sessionId: string): Promise<string | undefined> {
    if (!isSessionId(sessionId)) return undefined;
    const index = await this.loadIndex();
    return index.byId.get(sessionId);
  }

  /**
   * True when `session_index.jsonl` explicitly names a DIFFERENT `thread_name`
   * for `sessionId` than the Codex pane's own terminal title.
   *
   * Returns `false` whenever either side has no recorded title (e.g. a brand
   * new session before Codex names it), so valid hooks are never discarded.
   */
  async contradictsPaneTitle(sessionId: string | undefined, terminalTitle: string | undefined): Promise<boolean> {
    if (!sessionId || !isSessionId(sessionId)) return false;
    const candidates = extractCodexThreadNameCandidates(terminalTitle);
    if (candidates.length === 0) return false;
    const recorded = await this.threadNameFor(sessionId);
    return Boolean(recorded && !candidates.some((candidate) => codexThreadNamesMatch(candidate, recorded)));
  }

  /**
   * Resolve a Codex pane to a session id strictly when `session_index.jsonl`
   * and the rollout file's own `session_meta` header yield a single unique,
   * `cwd`-verified match for the pane's `thread_name` (including OSC-truncated
   * `...` titles with >=12 codepoints of unambiguous prefix).
   */
  async resolveUniqueByTitle(input: {
    terminalTitle?: string;
    cwd?: string;
    excludeIds?: ReadonlySet<string>;
  }): Promise<string | undefined> {
    const titleCandidates = extractCodexThreadNameCandidates(input.terminalTitle);
    if (titleCandidates.length === 0) return undefined;
    const index = await this.loadIndex();
    const targetCwd = input.cwd ? await normalizeDirPath(input.cwd) : undefined;

    for (const paneThreadName of titleCandidates) {
      const exactCandidates = (index.byName.get(paneThreadName) ?? [])
        .filter((id) => !input.excludeIds?.has(id));
      let candidates = exactCandidates;
      if (candidates.length === 0) {
        const prefixMatches: string[] = [];
        for (const [id, recordedName] of index.byId) {
          if (input.excludeIds?.has(id)) continue;
          if (codexThreadNamesMatch(paneThreadName, recordedName)) {
            prefixMatches.push(id);
          }
        }
        candidates = prefixMatches;
      }
      if (candidates.length === 0) continue;

      const verified: string[] = [];
      for (const id of candidates) {
        const meta = await this.readRolloutMeta(id);
        if (!meta || meta.id !== id) continue;
        if (targetCwd) {
          if (!meta.cwd) continue;
          const metaCwd = await normalizeDirPath(meta.cwd);
          if (metaCwd !== targetCwd) continue;
        }
        verified.push(id);
        if (verified.length > 1) return undefined;
      }
      if (verified.length === 1) return verified[0];
    }
    return undefined;
  }

  private async loadIndex(): Promise<CachedIndex> {
    const indexPath = join(this.home, '.codex', 'session_index.jsonl');
    let fileStat;
    try {
      fileStat = await stat(indexPath);
    } catch {
      return { stamp: '', byId: new Map(), byName: new Map() };
    }
    const stamp = `${fileStat.ino}:${fileStat.size}:${fileStat.mtimeMs}`;
    if (this.indexCache && this.indexCache.stamp === stamp) {
      return this.indexCache;
    }

    const byId = new Map<string, string>();
    try {
      const raw = await readFile(indexPath, 'utf8');
      for (const line of raw.split('\n')) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        try {
          const record = JSON.parse(trimmed) as { id?: unknown; thread_name?: unknown };
          if (typeof record.id === 'string' && isSessionId(record.id) && typeof record.thread_name === 'string') {
            const name = record.thread_name.trim();
            if (name) byId.set(record.id, name);
          }
        } catch {
          // Ignore malformed or half-written trailing line.
        }
      }
    } catch {
      return { stamp: '', byId: new Map(), byName: new Map() };
    }

    const byName = new Map<string, string[]>();
    for (const [id, name] of byId) {
      const list = byName.get(name);
      if (list) list.push(id);
      else byName.set(name, [id]);
    }
    this.indexCache = { stamp, byId, byName };
    return this.indexCache;
  }

  private async readRolloutMeta(sessionId: string): Promise<RolloutMeta | null> {
    const cached = this.rolloutMetaCache.get(sessionId);
    if (cached) return cached;
    const path = await findCodexRolloutPath(this.home, sessionId);
    if (!path) return null;
    const meta = await parseRolloutSessionMeta(path);
    if (meta && meta.id === sessionId) {
      this.rolloutMetaCache.set(sessionId, meta);
      if (this.rolloutMetaCache.size > 512) {
        this.rolloutMetaCache.delete(this.rolloutMetaCache.keys().next().value!);
      }
      return meta;
    }
    return null;
  }
}

function isSessionId(value: string): boolean {
  return SESSION_ID_PATTERN.test(value) && !value.includes('..');
}

async function normalizeDirPath(value: string): Promise<string> {
  const trimmed = value.trim();
  if (!trimmed) return '';
  try {
    return (await realpath(trimmed)).replace(/\/+$/, '') || '/';
  } catch {
    return resolve(trimmed).replace(/\/+$/, '') || '/';
  }
}

async function findCodexRolloutPath(home: string, sessionId: string): Promise<string | undefined> {
  const root = join(home, '.codex', 'sessions');
  for (const day of codexDaysOf(sessionId)) {
    const directory = join(root, ...day);
    try {
      const names = (await readdir(directory)).sort((left, right) => right.localeCompare(left));
      const match = names.find((entry) => isCodexRolloutForSession(entry, sessionId));
      if (match) return join(directory, match);
    } catch {
      // Directory for this day does not exist.
    }
  }

  let found: string | undefined;
  async function walk(directory: string, depth: number): Promise<void> {
    if (found) return;
    let entries;
    try {
      entries = await readdir(directory, { withFileTypes: true });
    } catch {
      return;
    }
    const sorted = entries.sort((left, right) => right.name.localeCompare(left.name));
    for (const entry of sorted) {
      if (entry.isFile() && isCodexRolloutForSession(entry.name, sessionId)) {
        found = join(directory, entry.name);
        return;
      }
    }
    if (depth <= 0) return;
    let visited = 0;
    for (const entry of sorted) {
      if (!entry.isDirectory()) continue;
      if (visited++ >= CODEX_SCAN_DIRS) return;
      await walk(join(directory, entry.name), depth - 1);
      if (found) return;
    }
  }
  await walk(root, CODEX_SCAN_DEPTH);
  return found;
}

async function parseRolloutSessionMeta(path: string): Promise<RolloutMeta | null> {
  let handle;
  try {
    handle = await open(path, 'r');
    const buffer = Buffer.alloc(HEADER_READ_BYTES);
    const { bytesRead } = await handle.read(buffer, 0, buffer.length, 0);
    if (bytesRead <= 0) return null;
    const text = buffer.subarray(0, bytesRead).toString('utf8');
    for (const line of text.split('\n').slice(0, 20)) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      try {
        const parsed = JSON.parse(trimmed) as {
          type?: unknown;
          payload?: { id?: unknown; session_id?: unknown; cwd?: unknown };
        };
        if (parsed.type !== 'session_meta' || !parsed.payload) continue;
        const id = typeof parsed.payload.id === 'string'
          ? parsed.payload.id
          : typeof parsed.payload.session_id === 'string'
            ? parsed.payload.session_id
            : undefined;
        if (!id || !isSessionId(id)) continue;
        const cwd = typeof parsed.payload.cwd === 'string' && parsed.payload.cwd.trim()
          ? parsed.payload.cwd.trim()
          : undefined;
        return { id, ...(cwd ? { cwd } : {}), path };
      } catch {
        // Ignore truncated last line in buffer.
      }
    }
    return null;
  } catch {
    return null;
  } finally {
    await handle?.close();
  }
}
