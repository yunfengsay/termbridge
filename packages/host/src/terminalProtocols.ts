import { basename } from 'node:path';

export type Osc7501State = 'idle' | 'working' | 'blocked' | 'done' | 'error' | 'clear';
export type Osc7501BlockedKind = 'permission' | 'question' | 'auth';

export interface Osc7501Record {
  id: string;
  state: Exclude<Osc7501State, 'clear'>;
  kind?: Osc7501BlockedKind;
  progress?: number;
  app?: string;
  title?: string;
  msg?: string;
  updatedAt: number;
}

export interface ProgramStatusSnapshot {
  /** Normalized TermBridge status: waiting_approval | blocked | error | working | done | idle */
  status: string;
  statusKind?: Osc7501BlockedKind;
  progress?: number;
  statusTitle?: string;
  statusMessage?: string;
  statusApp?: string;
  /** Compact preview for session lists & notifications (msg preferred, fallback to title). */
  preview?: string;
  /** Live working directory from initial cwd or OSC 7. */
  cwd?: string;
  /** Basename of cwd for workspace grouping. */
  workspace?: string;
  completedAt?: number;
  statusChangedAt: number;
  /** True once at least one OSC 7501 or OSC 133 sequence was observed. */
  hasProtocolStatus: boolean;
}

export interface TerminalProtocolCallbacks {
  onQueryReply?: (reply: string) => void;
  onStatusChange?: (snapshot: ProgramStatusSnapshot) => void;
  onCwdChange?: (cwd: string) => void;
  now?: () => number;
}

const MAX_OSC7501_SEQUENCE_BYTES = 4096;
const MAX_OSC7501_TITLE_BYTES = 192;
const MAX_OSC7501_MSG_BYTES = 2048;
const MAX_OSC7501_APP_BYTES = 32;
const MAX_OSC7501_ID_BYTES = 128;
const MAX_OSC7501_ID_SEGMENTS = 8;
const MAX_OSC7501_ID_SEGMENT_BYTES = 32;
const MAX_OSC_CAPTURE_BYTES = 4096 + 32;
const MAX_PREVIEW_CHARS = 240;

const VALID_STATES = new Set<string>(['idle', 'working', 'blocked', 'done', 'error', 'clear']);
const VALID_KINDS = new Set<string>(['permission', 'question', 'auth']);
const STRICT_BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

type ParserMode = 'normal' | 'esc' | 'osc' | 'osc_esc' | 'osc_discard' | 'osc_discard_esc';

/**
 * Streaming host-side PTY protocol tracker implementing:
 *  - OSC 7501 (Program Status Protocol: states, blocked kind, progress, hierarchical id, base64 title/msg, capability `?` reply)
 *  - OSC 133 (FinalTerm shell integration: prompt/command lifecycle + stale working/blocked cleanup)
 *  - OSC 7   (Current working directory tracking via `file://` URI)
 *
 * Non-7501 bytes (including UTF-8, ANSI colors, OSC 8 links, OSC 52 clipboard) pass through untouched.
 * OSC 7501 sequences are consumed at the host layer so raw base64 payloads never pollute scrollback or viewers.
 */
export class TerminalProtocolTracker {
  private mode: ParserMode = 'normal';
  private oscBytes: number[] = [];
  private readonly records = new Map<string, Osc7501Record>();
  private shellState: 'idle' | 'working' | 'error' | undefined;
  private cwd: string | undefined;
  private completedAt: number | undefined;
  private statusChangedAt: number;
  private lastFingerprint = '';
  private readonly now: () => number;
  private readonly callbacks: TerminalProtocolCallbacks;

  constructor(initialCwd?: string, callbacks: TerminalProtocolCallbacks = {}) {
    this.cwd = initialCwd;
    this.callbacks = callbacks;
    this.now = callbacks.now ?? Date.now;
    this.statusChangedAt = this.now();
    this.lastFingerprint = this.snapshotFingerprint(this.buildSnapshot());
  }

  /**
   * Process one raw PTY output chunk. Returns the cleaned byte buffer to forward
   * to viewers and scrollback (with OSC 7501 sequences stripped).
   */
  feed(chunk: Buffer): Buffer {
    if (chunk.length === 0) return chunk;
    const out: number[] = [];

    for (let i = 0; i < chunk.length; i += 1) {
      const b = chunk[i]!;
      switch (this.mode) {
        case 'normal':
          if (b === 0x1b) {
            this.mode = 'esc';
          } else {
            out.push(b);
          }
          break;

        case 'esc':
          if (b === 0x5d) {
            this.oscBytes = [];
            this.mode = 'osc';
          } else if (b === 0x1b) {
            out.push(0x1b);
            // remain in 'esc'
          } else {
            out.push(0x1b, b);
            this.mode = 'normal';
          }
          break;

        case 'osc':
          if (b === 0x07) {
            this.completeOsc('\x07', out);
            this.mode = 'normal';
          } else if (b === 0x1b) {
            this.mode = 'osc_esc';
          } else {
            this.oscBytes.push(b);
            if (this.oscBytes.length > MAX_OSC_CAPTURE_BYTES) {
              if (this.isOsc7501Prefix()) {
                // Spec: discard overlong OSC 7501 sequences entirely without buffering unboundedly.
                this.oscBytes = [];
                this.mode = 'osc_discard';
              } else {
                // Non-7501 large OSC (e.g., OSC 52 clipboard): pass through untouched.
                out.push(0x1b, 0x5d, ...this.oscBytes);
                this.oscBytes = [];
                this.mode = 'normal';
              }
            }
          }
          break;

        case 'osc_esc':
          if (b === 0x5c) {
            this.completeOsc('\x1b\\', out);
            this.mode = 'normal';
          } else if (b === 0x5d) {
            // Unterminated previous OSC followed immediately by a new ESC ]
            if (!this.isOsc7501Prefix()) {
              out.push(0x1b, 0x5d, ...this.oscBytes);
            }
            this.oscBytes = [];
            this.mode = 'osc';
          } else if (b === 0x1b) {
            if (!this.isOsc7501Prefix()) {
              out.push(0x1b, 0x5d, ...this.oscBytes, 0x1b);
            }
            this.oscBytes = [];
            this.mode = 'esc';
          } else {
            if (!this.isOsc7501Prefix()) {
              out.push(0x1b, 0x5d, ...this.oscBytes, 0x1b, b);
            }
            this.oscBytes = [];
            this.mode = 'normal';
          }
          break;

        case 'osc_discard':
          if (b === 0x07) {
            this.mode = 'normal';
          } else if (b === 0x1b) {
            this.mode = 'osc_discard_esc';
          }
          break;

        case 'osc_discard_esc':
          if (b === 0x5c) {
            this.mode = 'normal';
          } else if (b === 0x5d) {
            this.oscBytes = [];
            this.mode = 'osc';
          } else if (b !== 0x1b) {
            this.mode = 'osc_discard';
          }
          break;
      }
    }

    return Buffer.from(out);
  }

  /** Clear transient working/blocked records when the underlying process exits. */
  onProcessExit(exitCode: number): void {
    this.clearTransientRecords();
    if (this.records.size === 0) {
      this.shellState = exitCode === 0 ? 'idle' : 'error';
    }
    this.emitIfChanged();
  }

  getSnapshot(): ProgramStatusSnapshot {
    return this.buildSnapshot();
  }

  private isOsc7501Prefix(): boolean {
    return (
      this.oscBytes.length >= 5 &&
      this.oscBytes[0] === 0x37 && // '7'
      this.oscBytes[1] === 0x35 && // '5'
      this.oscBytes[2] === 0x30 && // '0'
      this.oscBytes[3] === 0x31 && // '1'
      this.oscBytes[4] === 0x3b // ';'
    );
  }

  private completeOsc(terminator: '\x07' | '\x1b\\', out: number[]): void {
    const raw = Buffer.from(this.oscBytes);
    this.oscBytes = [];
    const payload = raw.toString('utf8');

    if (payload.startsWith('7501;')) {
      const totalBytes = 2 + raw.length + terminator.length;
      this.handleOsc7501(payload.slice(5), terminator, totalBytes);
      // Consumed by Host: do not forward raw 7501 sequence to viewers/scrollback.
      return;
    }

    // Pass all other OSC sequences through verbatim to viewers.
    out.push(0x1b, 0x5d);
    for (let i = 0; i < raw.length; i += 1) out.push(raw[i]!);
    if (terminator === '\x07') out.push(0x07);
    else out.push(0x1b, 0x5c);

    if (payload.startsWith('133;')) {
      this.handleOsc133(payload.slice(4));
    } else if (payload.startsWith('7;')) {
      this.handleOsc7(payload.slice(2));
    }
  }

  private handleOsc7501(body: string, terminator: '\x07' | '\x1b\\', totalBytes: number): void {
    if (body === '?') {
      // Respond to capability probe with the matching terminator so Codex/AGY/Claude enable OSC 7501.
      this.callbacks.onQueryReply?.(`\x1b]7501;?${terminator}`);
      return;
    }
    if (totalBytes > MAX_OSC7501_SEQUENCE_BYTES || body.length === 0) return;

    const pairs = body.split(':');
    const kv = new Map<string, string>();
    for (const pair of pairs) {
      if (!pair) continue;
      const eq = pair.indexOf('=');
      if (eq <= 0) return; // malformed pair -> discard entire sequence per spec
      const key = pair.slice(0, eq);
      const value = pair.slice(eq + 1);
      kv.set(key, value);
    }

    const rawState = kv.get('state');
    if (!rawState || !VALID_STATES.has(rawState)) return;
    const state = rawState as Osc7501State;

    const id = kv.get('id') ?? '';
    if (id && !validateOsc7501Id(id)) return;

    if (state === 'clear') {
      if (!id) {
        this.records.clear();
      } else {
        this.records.delete(id);
        const prefix = `${id}/`;
        for (const key of Array.from(this.records.keys())) {
          if (key.startsWith(prefix)) this.records.delete(key);
        }
      }
      this.emitIfChanged();
      return;
    }

    let app: string | undefined;
    if (kv.has('app')) {
      const candidate = sanitizeInlineText(kv.get('app') ?? '');
      if (Buffer.byteLength(candidate, 'utf8') > MAX_OSC7501_APP_BYTES) return;
      if (candidate) app = candidate;
    }

    let kind: Osc7501BlockedKind | undefined;
    if (kv.has('kind')) {
      const candidate = kv.get('kind') ?? '';
      if (state === 'blocked' && VALID_KINDS.has(candidate)) {
        kind = candidate as Osc7501BlockedKind;
      }
    }

    let progress: number | undefined;
    if (kv.has('progress')) {
      const rawProgress = kv.get('progress') ?? '';
      if ((state === 'working' || state === 'blocked') && /^\d{1,3}$/.test(rawProgress)) {
        const parsed = Number.parseInt(rawProgress, 10);
        if (parsed >= 0 && parsed <= 100) progress = parsed;
      }
    }

    let title: string | undefined;
    if (kv.has('title')) {
      const decoded = decodeStrictBase64Utf8(kv.get('title') ?? '', MAX_OSC7501_TITLE_BYTES);
      if (decoded === null) return; // invalid or oversized base64 -> discard sequence
      const cleaned = sanitizeInlineText(decoded);
      if (cleaned) title = cleaned;
    }

    let msg: string | undefined;
    if (kv.has('msg')) {
      const decoded = decodeStrictBase64Utf8(kv.get('msg') ?? '', MAX_OSC7501_MSG_BYTES);
      if (decoded === null) return;
      const cleaned = sanitizeMessageText(decoded);
      if (cleaned) msg = cleaned;
    }

    this.records.set(id, {
      id,
      state,
      ...(kind ? { kind } : {}),
      ...(progress !== undefined ? { progress } : {}),
      ...(app ? { app } : {}),
      ...(title ? { title } : {}),
      ...(msg ? { msg } : {}),
      updatedAt: this.now(),
    });
    this.emitIfChanged();
  }

  private handleOsc133(body: string): void {
    const parts = body.split(';');
    const mark = parts[0]?.trim();
    if (!mark) return;
    if (mark === 'A') {
      // Prompt start: spec requires clearing transient working/blocked records.
      this.clearTransientRecords();
      this.shellState = 'idle';
      this.emitIfChanged();
    } else if (mark === 'C') {
      this.shellState = 'working';
      this.emitIfChanged();
    } else if (mark === 'D') {
      this.clearTransientRecords();
      const exitText = parts[1]?.trim();
      const exitCode = exitText !== undefined && /^-?\d+$/.test(exitText)
        ? Number.parseInt(exitText, 10)
        : undefined;
      this.shellState = exitCode !== undefined && exitCode !== 0 ? 'error' : 'idle';
      this.emitIfChanged();
    }
  }

  private handleOsc7(body: string): void {
    const nextCwd = parseOsc7Directory(body);
    if (!nextCwd || nextCwd === this.cwd) return;
    this.cwd = nextCwd;
    this.callbacks.onCwdChange?.(nextCwd);
    this.emitIfChanged();
  }

  private clearTransientRecords(): void {
    for (const [id, record] of Array.from(this.records.entries())) {
      if (record.state === 'working' || record.state === 'blocked') {
        this.records.delete(id);
      }
    }
  }

  private selectPrimaryRecord(): Osc7501Record | undefined {
    let best: Osc7501Record | undefined;
    let bestRank = Number.POSITIVE_INFINITY;
    for (const record of this.records.values()) {
      const rank = recordRank(record);
      if (rank < bestRank || (rank === bestRank && best && record.updatedAt >= best.updatedAt)) {
        best = record;
        bestRank = rank;
      }
    }
    return best;
  }

  private buildSnapshot(): ProgramStatusSnapshot {
    const primary = this.selectPrimaryRecord();
    let status: string;
    let statusKind: Osc7501BlockedKind | undefined;
    let progress: number | undefined;
    let statusTitle: string | undefined;
    let statusMessage: string | undefined;
    let statusApp: string | undefined;
    let hasProtocolStatus = false;

    if (primary) {
      hasProtocolStatus = true;
      statusKind = primary.kind;
      progress = primary.progress;
      statusTitle = primary.title;
      statusMessage = primary.msg;
      statusApp = primary.app;
      if (primary.state === 'blocked') {
        status = primary.kind === 'permission' ? 'waiting_approval' : 'blocked';
      } else {
        status = primary.state;
      }
    } else if (this.shellState) {
      hasProtocolStatus = true;
      status = this.shellState;
    } else {
      status = 'working';
    }

    const previewSource = statusMessage || statusTitle;
    const preview = previewSource
      ? previewSource.replace(/\s+/g, ' ').trim().slice(0, MAX_PREVIEW_CHARS) || undefined
      : undefined;
    const workspace = this.cwd ? (basename(this.cwd) || this.cwd) : undefined;

    return {
      status,
      ...(statusKind ? { statusKind } : {}),
      ...(progress !== undefined ? { progress } : {}),
      ...(statusTitle ? { statusTitle } : {}),
      ...(statusMessage ? { statusMessage } : {}),
      ...(statusApp ? { statusApp } : {}),
      ...(preview ? { preview } : {}),
      ...(this.cwd ? { cwd: this.cwd } : {}),
      ...(workspace ? { workspace } : {}),
      ...(this.completedAt !== undefined ? { completedAt: this.completedAt } : {}),
      statusChangedAt: this.statusChangedAt,
      hasProtocolStatus,
    };
  }

  private emitIfChanged(): void {
    const previewSnapshot = this.buildSnapshot();
    const prevStatus = this.lastFingerprint.split('|')[0];
    if (previewSnapshot.status !== prevStatus) {
      const timestamp = this.now();
      this.statusChangedAt = timestamp;
      if (previewSnapshot.status === 'done') {
        this.completedAt = timestamp;
      } else if (previewSnapshot.status === 'working' || previewSnapshot.status === 'blocked' || previewSnapshot.status === 'waiting_approval') {
        this.completedAt = undefined;
      }
    }
    const finalSnapshot = this.buildSnapshot();
    const fingerprint = this.snapshotFingerprint(finalSnapshot);
    if (fingerprint === this.lastFingerprint) return;
    this.lastFingerprint = fingerprint;
    this.callbacks.onStatusChange?.(finalSnapshot);
  }

  private snapshotFingerprint(s: ProgramStatusSnapshot): string {
    return [
      s.status,
      s.statusKind ?? '',
      s.progress ?? '',
      s.statusTitle ?? '',
      s.statusMessage ?? '',
      s.statusApp ?? '',
      s.cwd ?? '',
    ].join('|');
  }
}

function recordRank(record: Osc7501Record): number {
  switch (record.state) {
    case 'blocked':
      if (record.kind === 'permission') return 0;
      if (record.kind === 'question') return 1;
      if (record.kind === 'auth') return 2;
      return 3;
    case 'error':
      return 4;
    case 'working':
      return 5;
    case 'done':
      return 6;
    case 'idle':
      return 7;
  }
}

function validateOsc7501Id(id: string): boolean {
  if (Buffer.byteLength(id, 'utf8') > MAX_OSC7501_ID_BYTES) return false;
  if (/[\x00-\x1f\x7f]/.test(id)) return false;
  const segments = id.split('/');
  if (segments.length > MAX_OSC7501_ID_SEGMENTS) return false;
  return segments.every((segment) => {
    const len = Buffer.byteLength(segment, 'utf8');
    return len > 0 && len <= MAX_OSC7501_ID_SEGMENT_BYTES;
  });
}

function decodeStrictBase64Utf8(encoded: string, maxDecodedBytes: number): string | null {
  if (!encoded) return '';
  if (encoded.length % 4 === 1 || !STRICT_BASE64.test(encoded)) return null;
  const padded = encoded.length % 4 === 0 ? encoded : encoded + '='.repeat(4 - (encoded.length % 4));
  const buf = Buffer.from(padded, 'base64');
  if (buf.length > maxDecodedBytes) return null;
  return buf.toString('utf8');
}

function sanitizeInlineText(text: string): string {
  return text.replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim();
}

function sanitizeMessageText(text: string): string {
  return text
    .replace(/\r\n/g, '\n')
    .replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/g, '')
    .trim();
}

export function parseOsc7Directory(raw: string): string | undefined {
  const trimmed = raw.trim();
  if (!trimmed.toLowerCase().startsWith('file://')) return undefined;
  try {
    const url = new URL(trimmed);
    if (url.protocol !== 'file:') return undefined;
    const decoded = decodeURIComponent(url.pathname);
    if (!decoded || !decoded.startsWith('/') || decoded.includes('\0')) return undefined;
    // Strip trailing slash except root '/'
    return decoded.length > 1 && decoded.endsWith('/') ? decoded.slice(0, -1) : decoded;
  } catch {
    return undefined;
  }
}
