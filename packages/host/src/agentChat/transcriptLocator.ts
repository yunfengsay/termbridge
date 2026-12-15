/**
 * Locate the structured transcript for an already-running Agent session.
 *
 * Two rules hold everywhere here. Herdr's own session reference is preferred:
 * when it reports `kind: 'path'` that path is the authority and nothing is
 * derived. And a derived path is only accepted after the file states the same
 * session id — never because it is the newest file, sits in a matching cwd, or
 * has a promising name. Failing to locate a transcript is a reported downgrade,
 * not a guess. A record that simply has not been written yet is reported as
 * pending rather than failed, so the caller can wait for exactly that file.
 *
 * The on-disk layouts below are a versioned adapter detail. They are internal
 * to this file and never travel to a client.
 */

import { readdir, stat } from 'node:fs/promises';
import { createReadStream } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import type { AgentChatProvider } from '@termbridge/agent-chat';
import { decoderFor } from '@termbridge/agent-chat';

/** Herdr's `agent_session` reference, as its snapshot reports it. */
export interface AgentSessionRef {
  kind?: string;
  source?: string;
  value?: string;
}

export interface LocatedTranscript {
  path: string;
  provider: AgentChatProvider;
}

export interface LocateFailure {
  reason: string;
  /**
   * Nothing contradicts the identity; the record just is not there yet — a
   * session that has not had its first turn writes no file. Only a file that
   * names a different session, or an identity that cannot be one, is final.
   */
  pending?: true;
}

export type LocateResult = LocatedTranscript | LocateFailure;

export function isLocated(result: LocateResult): result is LocatedTranscript {
  return 'path' in result;
}

/** How many leading records may be scanned while verifying a session id. */
const VERIFY_RECORD_LIMIT = 400;
const VERIFY_BYTES = 512 * 1024;
/** Codex stores rollouts under year/month/day; nothing deeper is walked. */
const CODEX_SCAN_DAYS = 120;
const CODEX_MAX_CANDIDATES = 8;

/**
 * Matches both original Codex rollouts (`rollout-<ts>-<sessionId>.jsonl`) and
 * continuation/split rollout segments (`rollout-<ts>-<sessionId>_<segmentId>.jsonl`).
 */
export function isCodexRolloutForSession(fileName: string, sessionId: string): boolean {
  if (!fileName.endsWith('.jsonl')) return false;
  const stem = fileName.slice(0, -'.jsonl'.length);
  if (stem === sessionId || stem.endsWith(`-${sessionId}`)) return true;
  const marker = `-${sessionId}_`;
  const idx = stem.lastIndexOf(marker);
  if (idx >= 0) {
    const suffix = stem.slice(idx + marker.length);
    return /^[0-9a-zA-Z-]+$/.test(suffix);
  }
  if (stem.startsWith(`${sessionId}_`)) {
    const suffix = stem.slice(sessionId.length + 1);
    return /^[0-9a-zA-Z-]+$/.test(suffix);
  }
  return false;
}

export interface LocateOptions {
  provider: AgentChatProvider;
  providerSessionId: string;
  sessionRef?: AgentSessionRef;
  cwd?: string;
  /** Overridable for tests; production always resolves the real home. */
  home?: string;
}

export async function locateTranscript(options: LocateOptions): Promise<LocateResult> {
  const { provider, providerSessionId } = options;
  if (!isSessionId(providerSessionId)) {
    return { reason: '该会话没有可用的 Agent 会话标识，无法定位结构化记录。' };
  }
  const home = options.home ?? homedir();

  // 1. Herdr's own reference wins when it names a file. For Codex, if a newer
  // verified continuation segment (`...-<sessionId>_<segment>.jsonl`) exists
  // for the exact same session id, prefer the active continuation file.
  if (options.sessionRef?.kind === 'path' && options.sessionRef.value) {
    const path = options.sessionRef.value;
    const verdict = await verifyTranscript(path, provider, providerSessionId);
    if (verdict === 'match') {
      if (provider === 'codex') {
        const continued = await newerCodexContinuation(home, providerSessionId, path);
        if (continued) return { path: continued, provider };
      }
      return { path, provider };
    }
    if (verdict === 'unwritten') return { reason: 'Herdr 报告的记录文件还没有写入内容。', pending: true };
    return { reason: 'Herdr 报告的记录文件与该会话标识不一致，已停用对话模式。' };
  }

  // 2. Derive candidates, then verify each against the session's own id.
  const candidates = provider === 'claude'
    ? await claudeCandidates(home, providerSessionId, options.cwd)
    : await codexCandidates(home, providerSessionId);
  let contradicted = false;
  for (const path of candidates) {
    const verdict = await verifyTranscript(path, provider, providerSessionId);
    if (verdict === 'match') return { path, provider };
    if (verdict === 'mismatch') contradicted = true;
  }
  return {
    reason: provider === 'claude'
      ? '没有找到与该会话标识匹配的 Claude 记录文件。'
      : '没有找到与该会话标识匹配的 Codex 记录文件。',
    ...(contradicted ? {} : { pending: true as const }),
  };
}

/**
 * Claude stores one file per session under a per-workspace directory whose name
 * is the workspace path with separators replaced. The cwd Herdr reports gives
 * the exact directory; a bounded one-level scan covers a session that started
 * in a different directory. Either way the file must claim the same session id.
 */
async function claudeCandidates(home: string, sessionId: string, cwd?: string): Promise<string[]> {
  const root = join(home, '.claude', 'projects');
  const candidates: string[] = [];
  if (cwd) candidates.push(join(root, claudeProjectSlug(cwd), `${sessionId}.jsonl`));
  let entries: string[];
  try {
    entries = (await readdir(root, { withFileTypes: true }))
      .filter((entry) => entry.isDirectory())
      .map((entry) => entry.name);
  } catch {
    return candidates;
  }
  for (const entry of entries) {
    const path = join(root, entry, `${sessionId}.jsonl`);
    if (!candidates.includes(path)) candidates.push(path);
  }
  return candidates;
}

export function claudeProjectSlug(cwd: string): string {
  return cwd.replace(/[/\\:]/g, '-');
}

/**
 * Codex names each rollout after its own session id inside a dated directory,
 * and may roll long or interrupted threads over into a newer continuation file
 * (`rollout-<ts>-<sessionId>_<segmentId>.jsonl`) under a later date directory.
 *
 * Newest dated directories are scanned first so an active continuation file
 * always precedes an older frozen segment; every candidate is still verified
 * against its own `session_meta` header before acceptance.
 *
 * For older v7 ids beyond the recent-day walk, `codexDaysOf(sessionId)` checks
 * the creation day directly so resumed threads from weeks ago are still found.
 */
async function codexCandidates(home: string, sessionId: string): Promise<string[]> {
  const root = join(home, '.codex', 'sessions');
  const seen = new Set<string>();
  const matched: string[] = [];
  const add = (fullPath: string): void => {
    if (!seen.has(fullPath)) {
      seen.add(fullPath);
      matched.push(fullPath);
    }
  };

  const createdDays = codexDaysOf(sessionId);
  const minDayKey = createdDays.length > 0
    ? [...createdDays].map((parts) => parts.join('/')).sort()[0]
    : undefined;
  const minYear = minDayKey?.slice(0, 4);
  const minMonth = minDayKey?.slice(0, 7);

  let scannedDays = 0;
  const years = await listSortedDirs(root);
  for (const year of years) {
    if (minYear && /^\d{4}$/.test(year) && year < minYear) break;
    const months = await listSortedDirs(join(root, year));
    for (const month of months) {
      const monthKey = `${year}/${month}`;
      if (minMonth && /^\d{4}\/\d{2}$/.test(monthKey) && monthKey < minMonth) break;
      const days = await listSortedDirs(join(root, year, month));
      for (const day of days) {
        const dayKey = `${year}/${month}/${day}`;
        if (minDayKey && /^\d{4}\/\d{2}\/\d{2}$/.test(dayKey) && dayKey < minDayKey) break;
        if (scannedDays >= CODEX_SCAN_DAYS) break;
        scannedDays += 1;
        const dir = join(root, year, month, day);
        await collectCodexMatchesInDir(dir, sessionId, add);
        if (matched.length >= CODEX_MAX_CANDIDATES) break;
      }
      if (scannedDays >= CODEX_SCAN_DAYS || matched.length >= CODEX_MAX_CANDIDATES) break;
    }
    if (scannedDays >= CODEX_SCAN_DAYS || matched.length >= CODEX_MAX_CANDIDATES) break;
  }

  for (const day of createdDays) {
    await collectCodexMatchesInDir(join(root, ...day), sessionId, add);
  }

  if (matched.length <= 1) return matched;
  const withStat = await Promise.all(
    matched.map(async (filePath) => {
      try {
        const info = await stat(filePath);
        return { filePath, mtimeMs: info.mtimeMs };
      } catch {
        return { filePath, mtimeMs: 0 };
      }
    }),
  );
  withStat.sort((left, right) => right.mtimeMs - left.mtimeMs || right.filePath.localeCompare(left.filePath));
  return withStat.map((entry) => entry.filePath);
}

async function newerCodexContinuation(home: string, sessionId: string, currentPath: string): Promise<string | undefined> {
  const candidates = await codexCandidates(home, sessionId);
  if (candidates.length === 0) return undefined;
  let currentMtime = 0;
  try {
    currentMtime = (await stat(currentPath)).mtimeMs;
  } catch {
    currentMtime = 0;
  }
  for (const candidate of candidates) {
    if (candidate === currentPath) return undefined;
    try {
      const info = await stat(candidate);
      if (info.mtimeMs <= currentMtime) continue;
    } catch {
      continue;
    }
    if ((await verifyTranscript(candidate, 'codex', sessionId)) === 'match') {
      return candidate;
    }
  }
  return undefined;
}

async function listSortedDirs(directory: string): Promise<string[]> {
  try {
    const entries = await readdir(directory, { withFileTypes: true });
    return entries
      .filter((entry) => entry.isDirectory())
      .map((entry) => entry.name)
      .sort((left, right) => right.localeCompare(left));
  } catch {
    return [];
  }
}

async function collectCodexMatchesInDir(
  directory: string,
  sessionId: string,
  add: (fullPath: string) => void,
): Promise<void> {
  let names: string[];
  try {
    names = await readdir(directory);
  } catch {
    return;
  }
  names.sort((left, right) => right.localeCompare(left));
  for (const name of names) {
    if (isCodexRolloutForSession(name, sessionId)) {
      add(join(directory, name));
    }
  }
}

/**
 * The `YYYY/MM/DD` directories a v7 session id can live in. Its leading 48 bits
 * are the creation time; Codex files the rollout under that day in its own
 * local time, so the neighbouring days cover a Host running in another zone.
 */
export function codexDaysOf(sessionId: string): string[][] {
  const hex = sessionId.replace(/-/g, '');
  if (!/^[0-9a-fA-F]{32}$/.test(hex) || hex[12] !== '7') return [];
  const created = parseInt(hex.slice(0, 12), 16);
  const day = 86_400_000;
  return [created, created - day, created + day].map((at) => {
    const date = new Date(at);
    const pad = (value: number) => String(value).padStart(2, '0');
    return [String(date.getFullYear()), pad(date.getMonth() + 1), pad(date.getDate())];
  });
}

/** Accept only the id shapes both CLIs emit, so no path fragment can slip in. */
function isSessionId(value: string): boolean {
  return /^[0-9a-fA-F][0-9a-fA-F-]{19,79}$/.test(value) && !value.includes('..');
}

/**
 * What a file says about the session it is supposed to hold.
 *
 * `unwritten` covers both an absent file and one that has not yet written a
 * record naming any session — an Agent creates its record lazily, and a file
 * caught mid-creation is empty or holds half a line. Neither contradicts the
 * identity, so neither is final. Only a file that names another session is.
 */
type TranscriptVerdict = 'match' | 'mismatch' | 'unwritten';

/**
 * Confirm the file itself claims this session. Reads a bounded prefix only: the
 * identity record sits at the head of both formats.
 */
async function verifyTranscript(
  path: string,
  provider: AgentChatProvider,
  providerSessionId: string,
): Promise<TranscriptVerdict> {
  const decoder = decoderFor(provider);
  try {
    if (!(await stat(path)).isFile()) return 'mismatch';
  } catch {
    return 'unwritten';
  }
  const stream = createReadStream(path, { start: 0, end: VERIFY_BYTES - 1, encoding: 'utf8' });
  let buffered = '';
  let records = 0;
  let namesAnother = false;
  const verdictOf = (line: string): TranscriptVerdict | undefined => {
    const claimed = decoder.sessionIdOf(line);
    if (claimed === providerSessionId) return 'match';
    if (claimed) namesAnother = true;
    return undefined;
  };
  const settled = (): TranscriptVerdict => (namesAnother ? 'mismatch' : 'unwritten');
  try {
    for await (const chunk of stream) {
      buffered += chunk as string;
      let newline = buffered.indexOf('\n');
      while (newline >= 0) {
        const line = buffered.slice(0, newline);
        buffered = buffered.slice(newline + 1);
        if (verdictOf(line) === 'match') return 'match';
        if (++records >= VERIFY_RECORD_LIMIT) return settled();
        newline = buffered.indexOf('\n');
      }
    }
    if (buffered && verdictOf(buffered) === 'match') return 'match';
    return settled();
  } catch {
    return settled();
  } finally {
    stream.destroy();
  }
}
