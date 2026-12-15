import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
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

export interface Osc7577Record {
  pid: number;
  program: string;
  argv: string[];
  cwd?: string;
  reportedAt: number;
}

export interface TerminalNotification {
  title?: string;
  body: string;
  receivedAt: number;
}

export interface ProgramStatusSnapshot {
  /** Normalized TermBridge status: waiting_approval | blocked | error | working | done | idle */
  status: string;
  statusKind?: Osc7501BlockedKind;
  progress?: number;
  statusTitle?: string;
  statusMessage?: string;
  statusApp?: string;
  /** Compact preview for session lists & notifications (msg preferred, fallback to title/notification). */
  preview?: string;
  /** Latest OSC 0 / OSC 2 window title (pass-through metadata, lower priority than OSC 7501). */
  terminalTitle?: string;
  /** Program name reported by the newest verified OSC 7577 record (safe to display; argv stays private). */
  resumeProgram?: string;
  /** Live working directory from initial cwd, OSC 7, OSC 633;P;Cwd, or verified OSC 7577 cwd. */
  cwd?: string;
  /** Basename of cwd for workspace grouping. */
  workspace?: string;
  completedAt?: number;
  statusChangedAt: number;
  /** True once at least one structured terminal protocol (OSC 7501/7577/9;4/133/633/9/777) was observed. */
  hasProtocolStatus: boolean;
}

export interface TerminalProtocolCallbacks {
  /** Per-PTY random secret injected as `OSC7577_TOKEN` for authenticating OSC 7577 reports. */
  osc7577Token?: string;
  onQueryReply?: (reply: string) => void;
  onStatusChange?: (snapshot: ProgramStatusSnapshot) => void;
  onCwdChange?: (cwd: string) => void;
  onResumeChange?: (records: readonly Osc7577Record[]) => void;
  onNotification?: (notification: TerminalNotification) => void;
  now?: () => number;
}

const OSC7501_QUERY_CAPABILITIES = '?:states=idle,working,done,blocked,error:kinds=permission,question,auth';
const MAX_OSC7501_SEQUENCE_BYTES = 4096;
const MAX_OSC7501_KEY_BYTES = 16;
const MAX_OSC7501_TITLE_ENCODED_BYTES = 256;
const MAX_OSC7501_TITLE_BYTES = 192;
const MAX_OSC7501_MSG_ENCODED_BYTES = 2732;
const MAX_OSC7501_MSG_BYTES = 2048;
const MAX_OSC7501_APP_BYTES = 32;
const MAX_OSC7501_ID_BYTES = 128;
const MAX_OSC7501_ID_SEGMENTS = 8;
const MAX_OSC7501_ID_SEGMENT_BYTES = 32;
const MAX_OSC7501_RECORDS = 256;

const MAX_OSC7577_SEQUENCE_BYTES = 4096;
const MAX_OSC7577_ARGV_ELEMENTS = 64;
const MAX_OSC7577_RECORDS = 8;
const OSC7577_TIME_WINDOW_SECONDS = 60;
const OSC7577_KNOWN_KEYS = new Set(['pid', 'time', 'mac', 'argv', 'cwd', 'clear', 'need']);

const MAX_OSC_CAPTURE_BYTES = 4096 + 32;
const MAX_PREVIEW_CHARS = 240;
const MAX_TITLE_CHARS = 192;

const VALID_STATES = new Set<string>(['idle', 'working', 'blocked', 'done', 'error', 'clear']);
const VALID_KINDS = new Set<string>(['permission', 'question', 'auth']);
const VALID_OSC7501_APP = /^[A-Za-z0-9_.+-]{1,32}$/;
const VALID_OSC7501_ID_SEGMENT = /^[A-Za-z0-9_.+-]{1,32}$/;
const VALID_OSC_KEY = /^[a-z]+$/;
const VALID_OSC_VALUE = /^[A-Za-z0-9_.,+/=-]*$/;
const STRICT_BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;
const STRICT_HEX_64 = /^[0-9a-f]{64}$/;
const POSITIVE_INT = /^[1-9][0-9]*$/;
// C0 controls (U+0000..001F), DEL (U+007F), and C1 controls (U+0080..009F)
const DISALLOWED_CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/;

type ParserMode = 'normal' | 'esc' | 'osc' | 'osc_esc' | 'osc_discard' | 'osc_discard_esc';

interface Osc94State {
  state: 'working' | 'blocked' | 'error';
  progress?: number;
  updatedAt: number;
}

/** Generate a spec-compliant per-PTY `OSC7577_TOKEN` (43 chars in `[A-Za-z0-9_-]`, 256 bits). */
export function generateOsc7577Token(): string {
  return randomBytes(32).toString('base64url');
}

/** Compute the OSC 7577 plain SHA-256 MAC: `SHA256(bodyBeforeMac + ":" + token)` in 64 lower-hex chars. */
export function computeOsc7577Mac(bodyBeforeMac: string, token: string): string {
  return createHash('sha256').update(`${bodyBeforeMac}:${token}`, 'utf8').digest('hex');
}

/**
 * Streaming host-side PTY protocol tracker consuming standard terminal protocols in
 * protocol-first priority order (matching Rex):
 *  - OSC 7501 (Program Status Protocol v0.4: states, blocked kind, progress, hierarchical id + app inheritance, base64 title/msg, capability `?` reply)
 *  - OSC 7577 (Program Resume Protocol: per-PTY `OSC7577_TOKEN` SHA-256 authenticated resume command + cwd)
 *  - OSC 9;4  (ConEmu/Ghostty/Windows Terminal/Rex progress bar — mapped only until OSC 7501 is observed, per spec)
 *  - OSC 133 & OSC 633 (FinalTerm / VS Code shell integration: prompt/command lifecycle, cwd, stale working/blocked cleanup)
 *  - OSC 7    (Current working directory via `file://` URI)
 *  - OSC 9 & OSC 777 (Standard desktop notifications — lower-priority preview hints, passed through to viewers)
 *  - OSC 0 & OSC 2 (Window title tracking — passed through to viewers)
 *  - RIS (`ESC c`) full terminal reset (clears OSC 7501 & OSC 9;4, preserves OSC 7577 per spec)
 *
 * OSC 7501 and OSC 7577 sequences are consumed at the host layer so raw base64/signed payloads
 * never pollute scrollback or viewers. All other OSC sequences pass through untouched.
 */
export class TerminalProtocolTracker {
  private mode: ParserMode = 'normal';
  private oscBytes: number[] = [];
  private readonly records = new Map<string, Osc7501Record>();
  private readonly resumeRecords = new Map<number, Osc7577Record>();
  private readonly resumeLastTimeByPid = new Map<number, number>();
  private seenOsc7501SinceReset = false;
  private osc94: Osc94State | undefined;
  private lastNotification: TerminalNotification | undefined;
  private terminalTitle: string | undefined;
  private shellState: 'idle' | 'working' | 'error' | undefined;
  private cwd: string | undefined;
  private completedAt: number | undefined;
  private statusChangedAt: number;
  private lastFingerprint = '';
  private readonly osc7577Token: string | undefined;
  private readonly now: () => number;
  private readonly callbacks: TerminalProtocolCallbacks;

  constructor(initialCwd?: string, callbacks: TerminalProtocolCallbacks = {}) {
    this.cwd = initialCwd;
    this.callbacks = callbacks;
    this.osc7577Token = callbacks.osc7577Token?.trim() || undefined;
    this.now = callbacks.now ?? Date.now;
    this.statusChangedAt = this.now();
    this.lastFingerprint = this.snapshotFingerprint(this.buildSnapshot());
  }

  /**
   * Process one raw PTY output chunk. Returns the cleaned byte buffer to forward
   * to viewers and scrollback (with OSC 7501 and OSC 7577 sequences stripped).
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
            if (b === 0x63) {
              // ESC c (RIS full terminal reset): clear OSC 7501 & OSC 9;4, preserve OSC 7577 per spec.
              this.handleFullReset();
            }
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
              if (this.isConsumedOscPrefix()) {
                // Spec: discard overlong OSC 7501 / 7577 sequences entirely without buffering unboundedly.
                this.oscBytes = [];
                this.mode = 'osc_discard';
              } else {
                // Non-consumed large OSC (e.g., OSC 52 clipboard): pass through untouched.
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
            if (!this.isConsumedOscPrefix()) {
              out.push(0x1b, 0x5d, ...this.oscBytes);
            }
            this.oscBytes = [];
            this.mode = 'osc';
          } else if (b === 0x1b) {
            if (!this.isConsumedOscPrefix()) {
              out.push(0x1b, 0x5d, ...this.oscBytes, 0x1b);
            }
            this.oscBytes = [];
            this.mode = 'esc';
          } else {
            if (!this.isConsumedOscPrefix()) {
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
    this.osc94 = undefined;
    if (this.records.size === 0) {
      this.shellState = exitCode === 0 ? 'idle' : 'error';
    }
    this.emitIfChanged();
  }

  getSnapshot(): ProgramStatusSnapshot {
    return this.buildSnapshot();
  }

  /** Newest verified OSC 7577 resume records first (max 8). Never log raw `argv`. */
  getResumeRecords(): Osc7577Record[] {
    return [...this.resumeRecords.values()].sort((a, b) => b.reportedAt - a.reportedAt);
  }

  private handleFullReset(): void {
    this.records.clear();
    this.osc94 = undefined;
    this.seenOsc7501SinceReset = false;
    this.lastNotification = undefined;
    this.emitIfChanged();
  }

  private isConsumedOscPrefix(): boolean {
    if (this.oscBytes.length < 5 || this.oscBytes[4] !== 0x3b) return false;
    // '7501;'
    if (
      this.oscBytes[0] === 0x37 &&
      this.oscBytes[1] === 0x35 &&
      this.oscBytes[2] === 0x30 &&
      this.oscBytes[3] === 0x31
    ) {
      return true;
    }
    // '7577;'
    if (
      this.oscBytes[0] === 0x37 &&
      this.oscBytes[1] === 0x35 &&
      this.oscBytes[2] === 0x37 &&
      this.oscBytes[3] === 0x37
    ) {
      return true;
    }
    return false;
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

    if (payload.startsWith('7577;')) {
      const totalBytes = 2 + raw.length + terminator.length;
      this.handleOsc7577(payload.slice(5), totalBytes);
      // Consumed by Host: never forward signed 7577 sequence to viewers/scrollback.
      return;
    }

    // Pass all other OSC sequences through verbatim to viewers.
    out.push(0x1b, 0x5d);
    for (let i = 0; i < raw.length; i += 1) out.push(raw[i]!);
    if (terminator === '\x07') out.push(0x07);
    else out.push(0x1b, 0x5c);

    if (payload.startsWith('133;')) {
      this.handleShellPromptMark(payload.slice(4));
    } else if (payload.startsWith('633;')) {
      this.handleOsc633(payload.slice(4));
    } else if (payload.startsWith('7;')) {
      this.handleOsc7(payload.slice(2));
    } else if (payload.startsWith('9;4;')) {
      this.handleOsc94(payload.slice(4));
    } else if (payload.startsWith('9;')) {
      this.handleOsc9Notification(payload.slice(2));
    } else if (payload.startsWith('777;')) {
      this.handleOsc777(payload.slice(4));
    } else if (payload.startsWith('0;') || payload.startsWith('2;')) {
      this.handleOscTitle(payload.slice(2));
    }
  }

  private handleOsc7501(body: string, terminator: '\x07' | '\x1b\\', totalBytes: number): void {
    if (body === '?') {
      // Spec 0.4 capability reply advertising supported states and blocked kinds.
      this.callbacks.onQueryReply?.(`\x1b]7501;${OSC7501_QUERY_CAPABILITIES}${terminator}`);
      return;
    }
    if (totalBytes > MAX_OSC7501_SEQUENCE_BYTES || body.length === 0) return;

    const pairs = body.split(':');
    const kv = new Map<string, string>();
    for (const pair of pairs) {
      if (!pair) continue;
      const eq = pair.indexOf('=');
      if (eq <= 0) continue; // Spec: skip malformed pair and still process the rest
      const key = pair.slice(0, eq).trim();
      const value = pair.slice(eq + 1).trim();
      if (!key || !VALID_OSC_KEY.test(key)) continue;
      if (Buffer.byteLength(key, 'utf8') > MAX_OSC7501_KEY_BYTES) return; // limit exceeded -> discard whole report
      if (!VALID_OSC_VALUE.test(value)) continue;
      kv.set(key, value); // last value wins
    }

    const rawState = kv.get('state');
    if (!rawState || !VALID_STATES.has(rawState)) return;
    const state = rawState as Osc7501State;

    const id = kv.get('id') ?? '';
    if (id && !validateOsc7501Id(id)) return;

    // Validate all limits & base64 BEFORE mutating any stored record.
    let app: string | undefined;
    if (kv.has('app')) {
      const candidate = kv.get('app') ?? '';
      if (Buffer.byteLength(candidate, 'utf8') > MAX_OSC7501_APP_BYTES) return;
      if (VALID_OSC7501_APP.test(candidate)) app = candidate;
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
      const encoded = kv.get('title') ?? '';
      if (Buffer.byteLength(encoded, 'utf8') > MAX_OSC7501_TITLE_ENCODED_BYTES) return;
      const decoded = decodeStrictBase64Utf8(encoded, MAX_OSC7501_TITLE_BYTES, true);
      if (decoded === null) return;
      const cleaned = sanitizeInlineText(decoded);
      if (cleaned) title = cleaned;
    }

    let msg: string | undefined;
    if (kv.has('msg')) {
      const encoded = kv.get('msg') ?? '';
      if (Buffer.byteLength(encoded, 'utf8') > MAX_OSC7501_MSG_ENCODED_BYTES) return;
      const decoded = decodeStrictBase64Utf8(encoded, MAX_OSC7501_MSG_BYTES, true);
      if (decoded === null) return;
      const cleaned = sanitizeInlineText(decoded);
      if (cleaned) msg = cleaned;
    }

    // Spec: stop mapping OSC 9;4 once any valid OSC 7501 report has been received (until RIS).
    this.seenOsc7501SinceReset = true;
    this.osc94 = undefined;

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

    // Enforce 256-record LRU cap.
    if (!this.records.has(id) && this.records.size >= MAX_OSC7501_RECORDS) {
      let oldestId: string | undefined;
      let oldestAt = Number.POSITIVE_INFINITY;
      for (const [recId, rec] of this.records) {
        if (rec.updatedAt < oldestAt) {
          oldestAt = rec.updatedAt;
          oldestId = recId;
        }
      }
      if (oldestId !== undefined) this.records.delete(oldestId);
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

  private handleOsc7577(body: string, totalBytes: number): void {
    // Spec: `?` is reserved; ignore if no token configured or oversized.
    if (!this.osc7577Token || body === '?' || body.length === 0 || totalBytes > MAX_OSC7577_SEQUENCE_BYTES) {
      return;
    }

    // Step 1: Verify trailing `:mac=<64-hex>` BEFORE decoding or mutating anything.
    const macMarker = ':mac=';
    const macIdx = body.lastIndexOf(macMarker);
    if (macIdx <= 0) return;
    const bodyBeforeMac = body.slice(0, macIdx);
    const providedMac = body.slice(macIdx + macMarker.length);
    if (!STRICT_HEX_64.test(providedMac)) return;

    const expectedMac = computeOsc7577Mac(bodyBeforeMac, this.osc7577Token);
    const macValid = timingSafeEqual(Buffer.from(providedMac, 'hex'), Buffer.from(expectedMac, 'hex'));
    if (!macValid) return; // Failed MAC -> silently ignore without touching records

    // Step 2: Strict key=value parse (no duplicate keys, valid grammar) and verify `time` window.
    const pairs = bodyBeforeMac.split(':');
    const kv = new Map<string, string>();
    let malformed = false;
    let rawPidValue: string | undefined;
    for (const pair of pairs) {
      const eq = pair.indexOf('=');
      if (eq <= 0) {
        malformed = true;
        continue;
      }
      const key = pair.slice(0, eq);
      const value = pair.slice(eq + 1);
      if (key === 'pid' && rawPidValue === undefined) rawPidValue = value;
      if (!VALID_OSC_KEY.test(key) || !VALID_OSC_VALUE.test(value) || kv.has(key) || key === 'mac') {
        malformed = true;
        continue;
      }
      kv.set(key, value);
    }

    // Validate `time` before acting (spec: failed `time` check -> ignore without removing records).
    const rawTime = kv.get('time');
    if (!rawTime || !POSITIVE_INT.test(rawTime)) return;
    const reportTimeSec = Number(rawTime);
    if (!Number.isSafeInteger(reportTimeSec)) return;
    const nowSec = Math.floor(this.now() / 1_000);
    if (Math.abs(nowSec - reportTimeSec) > OSC7577_TIME_WINDOW_SECONDS) return;

    const pidCandidate = kv.get('pid') ?? rawPidValue;
    const pid = pidCandidate && POSITIVE_INT.test(pidCandidate) ? Number(pidCandidate) : NaN;
    const hasUsablePid = Number.isSafeInteger(pid) && pid > 0 && pid <= 0x7fffffff;

    // Spec: ignore if `time` is earlier than the last accepted report for the same `pid`.
    if (hasUsablePid) {
      const previousTime = this.resumeLastTimeByPid.get(pid);
      if (previousTime !== undefined && reportTimeSec < previousTime) return;
    }

    const rejectForOwner = () => {
      if (hasUsablePid && this.resumeRecords.delete(pid)) {
        this.callbacks.onResumeChange?.(this.getResumeRecords());
        this.emitIfChanged();
      }
    };

    if (malformed || !hasUsablePid) {
      rejectForOwner();
      return;
    }

    // Check `need` key: reject if any required key is not implemented.
    if (kv.has('need')) {
      const needed = (kv.get('need') ?? '').split(',');
      if (needed.some((k) => !k || !OSC7577_KNOWN_KEYS.has(k))) {
        rejectForOwner();
        return;
      }
    }

    const hasClear = kv.has('clear');
    const hasArgv = kv.has('argv');
    if (hasClear === hasArgv) {
      // Spec: a report must have exactly one of `argv` and `clear`.
      rejectForOwner();
      return;
    }

    if (hasClear) {
      if (kv.get('clear') !== '1') {
        rejectForOwner();
        return;
      }
      this.resumeLastTimeByPid.set(pid, reportTimeSec);
      if (this.resumeRecords.delete(pid)) {
        this.callbacks.onResumeChange?.(this.getResumeRecords());
        this.emitIfChanged();
      }
      return;
    }

    const rawArgv = kv.get('argv') ?? '';
    if (!rawArgv) {
      rejectForOwner();
      return;
    }
    const encodedArgs = rawArgv.split(',');
    if (encodedArgs.length === 0 || encodedArgs.length > MAX_OSC7577_ARGV_ELEMENTS) {
      rejectForOwner();
      return;
    }
    const argv: string[] = [];
    for (let i = 0; i < encodedArgs.length; i += 1) {
      const encoded = encodedArgs[i]!;
      if (i === 0 && !encoded) {
        rejectForOwner();
        return;
      }
      const decoded = decodeStrictBase64Utf8(encoded, MAX_OSC7577_SEQUENCE_BYTES, true);
      if (decoded === null) {
        rejectForOwner();
        return;
      }
      argv.push(decoded);
    }

    const programArg = argv[0]!;
    if (!isValidOsc7577Program(programArg)) {
      rejectForOwner();
      return;
    }

    let cwd: string | undefined;
    if (kv.has('cwd')) {
      const encodedCwd = kv.get('cwd') ?? '';
      if (!encodedCwd) {
        rejectForOwner();
        return;
      }
      const decodedCwd = decodeStrictBase64Utf8(encodedCwd, MAX_OSC7577_SEQUENCE_BYTES, true);
      if (decodedCwd === null || !isAbsoluteResumePath(decodedCwd)) {
        rejectForOwner();
        return;
      }
      cwd = decodedCwd.length > 1 && decodedCwd.endsWith('/') ? decodedCwd.slice(0, -1) : decodedCwd;
    }

    this.resumeLastTimeByPid.set(pid, reportTimeSec);
    if (!this.resumeRecords.has(pid) && this.resumeRecords.size >= MAX_OSC7577_RECORDS) {
      let oldestPid: number | undefined;
      let oldestAt = Number.POSITIVE_INFINITY;
      for (const [recPid, rec] of this.resumeRecords) {
        if (rec.reportedAt < oldestAt) {
          oldestAt = rec.reportedAt;
          oldestPid = recPid;
        }
      }
      if (oldestPid !== undefined) this.resumeRecords.delete(oldestPid);
    }

    const program = basename(programArg.replace(/\\/g, '/'));
    this.resumeRecords.set(pid, {
      pid,
      program,
      argv,
      ...(cwd ? { cwd } : {}),
      reportedAt: reportTimeSec * 1_000,
    });
    if (cwd && cwd !== this.cwd) {
      this.cwd = cwd;
      this.callbacks.onCwdChange?.(cwd);
    }
    this.callbacks.onResumeChange?.(this.getResumeRecords());
    this.emitIfChanged();
  }

  private handleOsc94(body: string): void {
    // Per OSC 7501 spec: stop mapping OSC 9;4 once an OSC 7501 report has been observed.
    if (this.seenOsc7501SinceReset) return;
    const parts = body.split(';');
    const rawState = parts[0]?.trim();
    const rawProgress = parts[1]?.trim();
    const parsedProgress = rawProgress !== undefined && /^\d{1,3}$/.test(rawProgress)
      ? Math.min(100, Math.max(0, Number.parseInt(rawProgress, 10)))
      : undefined;

    if (rawState === '0') {
      if (this.osc94) {
        this.osc94 = undefined;
        this.emitIfChanged();
      }
      return;
    }
    if (rawState === '1') {
      this.osc94 = { state: 'working', ...(parsedProgress !== undefined ? { progress: parsedProgress } : {}), updatedAt: this.now() };
      this.emitIfChanged();
    } else if (rawState === '2') {
      this.osc94 = { state: 'error', ...(parsedProgress !== undefined ? { progress: parsedProgress } : {}), updatedAt: this.now() };
      this.emitIfChanged();
    } else if (rawState === '3') {
      this.osc94 = { state: 'working', updatedAt: this.now() };
      this.emitIfChanged();
    } else if (rawState === '4') {
      this.osc94 = { state: 'blocked', ...(parsedProgress !== undefined ? { progress: parsedProgress } : {}), updatedAt: this.now() };
      this.emitIfChanged();
    }
  }

  private handleOsc9Notification(body: string): void {
    const cleaned = sanitizeInlineText(body).slice(0, MAX_PREVIEW_CHARS);
    if (!cleaned) return;
    const notification: TerminalNotification = { body: cleaned, receivedAt: this.now() };
    this.lastNotification = notification;
    this.callbacks.onNotification?.(notification);
    this.emitIfChanged();
  }

  private handleOsc777(body: string): void {
    if (!body.startsWith('notify;')) return;
    const rest = body.slice('notify;'.length);
    const sep = rest.indexOf(';');
    const rawTitle = sep >= 0 ? rest.slice(0, sep) : '';
    const rawBody = sep >= 0 ? rest.slice(sep + 1) : rest;
    const title = sanitizeInlineText(rawTitle).slice(0, MAX_TITLE_CHARS) || undefined;
    const message = sanitizeInlineText(rawBody).slice(0, MAX_PREVIEW_CHARS);
    if (!title && !message) return;
    const notification: TerminalNotification = {
      ...(title ? { title } : {}),
      body: message || title!,
      receivedAt: this.now(),
    };
    this.lastNotification = notification;
    this.callbacks.onNotification?.(notification);
    this.emitIfChanged();
  }

  private handleOscTitle(body: string): void {
    const cleaned = sanitizeInlineText(body).slice(0, MAX_TITLE_CHARS);
    if (!cleaned || cleaned === this.terminalTitle) return;
    this.terminalTitle = cleaned;
    this.emitIfChanged();
  }

  private handleOsc633(body: string): void {
    if (body.startsWith('P;')) {
      const prop = body.slice(2);
      if (prop.startsWith('Cwd=')) {
        const candidate = prop.slice(4).trim();
        if (candidate && candidate.startsWith('/') && !candidate.includes('\0')) {
          const normalized = candidate.length > 1 && candidate.endsWith('/') ? candidate.slice(0, -1) : candidate;
          if (normalized !== this.cwd) {
            this.cwd = normalized;
            this.callbacks.onCwdChange?.(normalized);
            this.emitIfChanged();
          }
        }
      }
      return;
    }
    this.handleShellPromptMark(body);
  }

  private handleShellPromptMark(body: string): void {
    const parts = body.split(';');
    const mark = parts[0]?.trim();
    if (!mark) return;
    if (mark === 'A') {
      // Prompt start: spec requires clearing transient working/blocked records.
      this.clearTransientRecords();
      if (this.osc94 && (this.osc94.state === 'working' || this.osc94.state === 'blocked')) {
        this.osc94 = undefined;
      }
      this.shellState = 'idle';
      this.emitIfChanged();
    } else if (mark === 'C') {
      this.shellState = 'working';
      this.emitIfChanged();
    } else if (mark === 'D') {
      this.clearTransientRecords();
      if (this.osc94 && (this.osc94.state === 'working' || this.osc94.state === 'blocked')) {
        this.osc94 = undefined;
      }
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

  private resolveInheritedApp(record: Osc7501Record): string | undefined {
    if (record.app) return record.app;
    if (!record.id) return undefined;
    const segments = record.id.split('/');
    for (let len = segments.length - 1; len >= 1; len -= 1) {
      const parent = this.records.get(segments.slice(0, len).join('/'));
      if (parent?.app) return parent.app;
    }
    return this.records.get('')?.app;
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
    const newestResume = this.getResumeRecords()[0];
    let status: string;
    let statusKind: Osc7501BlockedKind | undefined;
    let progress: number | undefined;
    let statusTitle: string | undefined;
    let statusMessage: string | undefined;
    let statusApp: string | undefined;
    let hasProtocolStatus = Boolean(newestResume || this.lastNotification);

    if (primary) {
      hasProtocolStatus = true;
      statusKind = primary.kind;
      progress = primary.progress;
      statusTitle = primary.title;
      statusMessage = primary.msg;
      statusApp = this.resolveInheritedApp(primary);
      if (primary.state === 'blocked') {
        status = primary.kind === 'permission' ? 'waiting_approval' : 'blocked';
      } else {
        status = primary.state;
      }
    } else if (this.osc94) {
      hasProtocolStatus = true;
      status = this.osc94.state;
      progress = this.osc94.progress;
    } else if (this.shellState) {
      hasProtocolStatus = true;
      status = this.shellState;
    } else {
      status = 'working';
    }

    if (!statusApp && newestResume?.program) {
      statusApp = newestResume.program;
    }
    if (!statusTitle && this.lastNotification?.title) {
      statusTitle = this.lastNotification.title;
    }

    const previewSource = primary?.msg || primary?.title || this.lastNotification?.body || this.lastNotification?.title;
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
      ...(this.terminalTitle ? { terminalTitle: this.terminalTitle } : {}),
      ...(newestResume?.program ? { resumeProgram: newestResume.program } : {}),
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
      s.preview ?? '',
      s.terminalTitle ?? '',
      s.resumeProgram ?? '',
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
  if (DISALLOWED_CONTROL_CHARS.test(id)) return false;
  const segments = id.split('/');
  if (segments.length > MAX_OSC7501_ID_SEGMENTS) return false;
  return segments.every((segment) => VALID_OSC7501_ID_SEGMENT.test(segment));
}

function isAbsoluteResumePath(path: string): boolean {
  if (!path) return false;
  if (path.startsWith('/')) return !path.startsWith('//') && !/^\/[A-Za-z]:\//.test(path);
  if (/^[A-Za-z]:[\\/]/.test(path)) return true;
  if (path.startsWith('\\\\')) return true;
  return false;
}

function isValidOsc7577Program(arg0: string): boolean {
  if (!arg0) return false;
  if (isAbsoluteResumePath(arg0)) return true;
  // Bare command name: no '/', no '\', no drive letter, cannot start with '-'
  if (arg0.startsWith('-')) return false;
  if (arg0.includes('/') || arg0.includes('\\') || /^[A-Za-z]:/.test(arg0)) return false;
  return true;
}

function decodeStrictBase64Utf8(
  encoded: string,
  maxDecodedBytes: number,
  rejectControlChars = false,
): string | null {
  if (!encoded) return '';
  if (encoded.length % 4 === 1 || !STRICT_BASE64.test(encoded)) return null;
  // Reject malformed non-trailing '=' padding
  const eqIdx = encoded.indexOf('=');
  if (eqIdx !== -1 && !/^=+$/.test(encoded.slice(eqIdx))) return null;
  if (eqIdx !== -1 && encoded.length % 4 !== 0) return null;
  const padded = encoded.length % 4 === 0 ? encoded : encoded + '='.repeat(4 - (encoded.length % 4));
  const buf = Buffer.from(padded, 'base64');
  if (buf.length > maxDecodedBytes) return null;
  let decoded: string;
  try {
    decoded = new TextDecoder('utf-8', { fatal: true }).decode(buf);
  } catch {
    return null;
  }
  if (rejectControlChars && DISALLOWED_CONTROL_CHARS.test(decoded)) return null;
  return decoded;
}

function sanitizeInlineText(text: string): string {
  return text.replace(/[\x00-\x1f\x7f-\x9f]/g, ' ').replace(/\s+/g, ' ').trim();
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
