import { applyRevisionedTranscriptPatch, type TranscriptPatch } from './transcript-patch.js';
import { activateTranscriptSnapshot, updateTranscriptNodes } from './transcript-reconcile.js';
import {
  findFilePathLinks,
  hasKnownFileExtension,
  looksLikeFilePath,
  safeExternalHttpUrl,
  safeSessionFilePath,
  trimLinkCandidate,
} from './external-links.js';

interface TranscriptSpan {
  text: string;
  style?: string;
  href?: string;
  file?: string;
}

interface TranscriptLine {
  spans: TranscriptSpan[];
}

interface SnapshotPayload {
  lines: TranscriptLine[];
}

type PatchPayload = TranscriptPatch<TranscriptLine>;

export interface MobileTranscriptController {
  readonly active: boolean;
  applySnapshot(revision: number, payloadBase64: string, hasMore?: boolean): void;
  applyPatch(baseRevision: number, revision: number, payloadBase64: string): void;
  maybeLoadEarlier(overscrollUp?: boolean): void;
  reset(): void;
}

/** Owns the negotiated structured mobile transcript and revision recovery. */
export function createMobileTranscriptController(
  host: HTMLElement,
  transcript: HTMLElement,
  requestResync: (revision: number | undefined) => void,
  openExternalLink?: (href: string) => void,
  openFileLink?: (file: string) => void,
  onLoadEarlier?: (targetLines: number) => void,
): MobileTranscriptController {
  let revision: number | undefined;
  let nodes: HTMLElement[] = [];
  let resyncRequested = false;
  let hasMore = false;
  let loadingMore = false;
  let exhausted = false;
  let lastRequestedTarget = 0;
  let lastLoadAt = 0;

  const failClosed = (): void => {
    if (resyncRequested) return;
    resyncRequested = true;
    requestResync(revision);
  };

  const setLoadingState = (loading: boolean): void => {
    loadingMore = loading;
    if (loading) transcript.dataset.loadingEarlier = '1';
    else delete transcript.dataset.loadingEarlier;
  };

  const triggerLoadEarlier = (force = false): void => {
    if (!onLoadEarlier || revision === undefined || loadingMore || exhausted) return;
    if (!force && !hasMore) return;
    const now = Date.now();
    if (now - lastLoadAt < 700) return;
    const nextTarget = Math.min(2_000, Math.max(nodes.length + 450, lastRequestedTarget + 450, 600));
    if (lastRequestedTarget >= 2_000 && nextTarget <= lastRequestedTarget) {
      exhausted = true;
      return;
    }
    lastRequestedTarget = nextTarget;
    lastLoadAt = now;
    setLoadingState(true);
    onLoadEarlier(nextTarget);
  };

  transcript.addEventListener?.('scroll', () => {
    if (revision === undefined) return;
    if (transcript.scrollTop <= 64 && transcript.scrollHeight > transcript.clientHeight + 24) {
      triggerLoadEarlier(false);
    }
  }, { passive: true });

  return {
    get active(): boolean { return revision !== undefined; },

    applySnapshot(nextRevision, payloadBase64, nextHasMore): void {
      const payload = decodePayload<SnapshotPayload>(payloadBase64);
      if (!validRevision(nextRevision) || !payload || !validLines(payload.lines)) {
        failClosed();
        return;
      }
      const previousCount = nodes.length;
      const wasLoadingMore = loadingMore;
      const linkedLines = linkWrappedUnderlinedFilePaths(payload.lines);
      const candidates = linkedLines.map((line) => createLineNode(line, openExternalLink, openFileLink));
      activateTranscriptSnapshot(host, transcript, candidates);
      nodes = Array.from(transcript.children) as HTMLElement[];
      revision = nextRevision;
      resyncRequested = false;
      setLoadingState(false);
      if (nextHasMore !== undefined) hasMore = nextHasMore;
      if (wasLoadingMore) {
        if (nodes.length <= previousCount || nextHasMore === false) exhausted = true;
        else exhausted = false;
      } else if (nodes.length > previousCount) {
        exhausted = false;
      }
    },

    applyPatch(baseRevision, nextRevision, payloadBase64): void {
      if (!validRevision(nextRevision)) {
        failClosed();
        return;
      }
      const payload = decodePayload<PatchPayload>(payloadBase64);
      if (!payload || !validLines(payload.before) || !validLines(payload.after)) {
        failClosed();
        return;
      }
      const before = linkWrappedUnderlinedFilePaths(payload.before).map((line) =>
        createLineNode(line, openExternalLink, openFileLink),
      );
      const after = linkWrappedUnderlinedFilePaths(payload.after).map((line) =>
        createLineNode(line, openExternalLink, openFileLink),
      );
      const update = applyRevisionedTranscriptPatch(revision, nodes, baseRevision, nextRevision, {
        oldStart: payload.oldStart,
        newStart: payload.newStart,
        retainCount: payload.retainCount,
        before,
        after,
      });
      if (!update) {
        failClosed();
        return;
      }
      updateTranscriptNodes(transcript, update.lines);
      nodes = update.lines;
      revision = update.revision;
    },

    maybeLoadEarlier(overscrollUp = false): void {
      if (revision === undefined) return;
      if (transcript.scrollTop <= 64 || overscrollUp) {
        triggerLoadEarlier(overscrollUp);
      }
    },

    reset(): void {
      revision = undefined;
      nodes = [];
      resyncRequested = false;
      hasMore = false;
      exhausted = false;
      lastRequestedTarget = 0;
      lastLoadAt = 0;
      setLoadingState(false);
      transcript.replaceChildren();
      host.classList.remove('mobile-reading');
    },
  };
}

/**
 * Reconstruct long file paths and URLs that Herdr/Codex/Claude/Agy wrapped across adjacent lines
 * (both ANSI-underlined runs with optional hanging indentation and bare incomplete path fragments).
 */
export function linkWrappedUnderlinedFilePaths(lines: readonly TranscriptLine[]): TranscriptLine[] {
  const cloned: TranscriptLine[] = lines.map((line) => ({
    spans: line.spans.map((span) => ({ ...span })),
  }));
  const isHorizontalSpaces = (text: string): boolean => /^[ \t]+$/.test(text);
  const isUnderlinedCandidate = (span: TranscriptSpan | undefined): boolean =>
    Boolean(span && !span.href && !span.file && span.style?.includes('text-decoration:underline') && span.text.trim().length > 0);
  const lastNonBlankSpanIndex = (spans: readonly TranscriptSpan[]): number => {
    for (let i = spans.length - 1; i >= 0; i -= 1) {
      if (spans[i].text.trim().length > 0) return i;
      if (!isHorizontalSpaces(spans[i].text)) return -1;
    }
    return -1;
  };
  const firstNonBlankSpanIndex = (spans: readonly TranscriptSpan[]): number => {
    let indentLen = 0;
    for (let i = 0; i < spans.length; i += 1) {
      const text = spans[i].text;
      if (text.trim().length > 0) return i;
      if (!isHorizontalSpaces(text)) return -1;
      indentLen += text.length;
      if (indentLen > 16) return -1;
    }
    return -1;
  };
  const hasTrailingNonBlank = (spans: readonly TranscriptSpan[], index: number): boolean =>
    spans.slice(index + 1).some((span) => span.text.trim().length > 0);

  // Pass 1: wrapped ANSI-underlined file paths and HTTP(S) URLs (tolerates hanging continuation indents).
  let lineIndex = 0;
  while (lineIndex < cloned.length) {
    const spans = cloned[lineIndex].spans;
    const lastIndex = lastNonBlankSpanIndex(spans);
    if (lastIndex < 0 || !isUnderlinedCandidate(spans[lastIndex])) {
      lineIndex += 1;
      continue;
    }
    const run: Array<{ line: number; span: number }> = [{ line: lineIndex, span: lastIndex }];
    const pieces: string[] = [spans[lastIndex].text.trimStart()];
    let cursor = lineIndex + 1;
    while (cursor < cloned.length) {
      const nextSpans = cloned[cursor].spans;
      const headIndex = firstNonBlankSpanIndex(nextSpans);
      if (headIndex < 0 || !isUnderlinedCandidate(nextSpans[headIndex])) break;
      run.push({ line: cursor, span: headIndex });
      pieces.push(nextSpans[headIndex].text);
      if (hasTrailingNonBlank(nextSpans, headIndex)) break;
      cursor += 1;
    }
    if (run.length > 1) {
      const rawCandidate = trimLinkCandidate(pieces.join(''));
      const noIndentCandidate = trimLinkCandidate(
        pieces.map((piece, idx) => (idx === 0 ? piece.trimStart() : piece.replace(/^[ \t]+/, ''))).join(''),
      );
      const href = safeExternalHttpUrl(rawCandidate) ?? safeExternalHttpUrl(noIndentCandidate);
      const file = !href
        ? (looksLikeFilePath(rawCandidate)
          ? safeSessionFilePath(rawCandidate)
          : looksLikeFilePath(noIndentCandidate)
            ? safeSessionFilePath(noIndentCandidate)
            : undefined)
        : undefined;
      if (href) {
        for (const ref of run) cloned[ref.line].spans[ref.span].href = href;
      } else if (file) {
        for (const ref of run) cloned[ref.line].spans[ref.span].file = file;
      }
      const endRef = run[run.length - 1];
      const endLast = lastNonBlankSpanIndex(cloned[endRef.line].spans);
      lineIndex = endLast > endRef.span ? endRef.line : endRef.line + 1;
    } else {
      lineIndex += 1;
    }
  }

  // Pass 2: wrapped plain/colored (non-underlined) incomplete file paths across adjacent lines.
  const TAIL_PATH_FRAGMENT = /(?:^|[\s([{"'（【：:，,、])((?:(?:~\/|\.{1,2}\/|\/)(?:[A-Za-z0-9._+-]+\/)*|(?:[A-Za-z0-9._+-]+\/)+)[A-Za-z0-9._+-]*)$/;
  const HEAD_PATH_CONTINUATION = /^([ \t]{0,16})([A-Za-z0-9._:/#+-]+)/;
  let plainLineIndex = 0;
  while (plainLineIndex < cloned.length - 1) {
    const spans = cloned[plainLineIndex].spans;
    const tailIndex = lastNonBlankSpanIndex(spans);
    if (tailIndex < 0 || spans[tailIndex].href || spans[tailIndex].file) {
      plainLineIndex += 1;
      continue;
    }
    const tailSpanText = spans[tailIndex].text;
    const trimmedTailText = tailSpanText.replace(/[ \t]+$/, '');
    const tailMatch = TAIL_PATH_FRAGMENT.exec(trimmedTailText);
    const tailToken = tailMatch?.[1];
    if (!tailToken || !tailToken.includes('/') || hasKnownFileExtension(trimLinkCandidate(tailToken))) {
      plainLineIndex += 1;
      continue;
    }
    const tailStart = trimmedTailText.length - tailToken.length;
    const tailEnd = trimmedTailText.length;

    const slices: Array<{ line: number; span: number; start: number; end: number }> = [
      { line: plainLineIndex, span: tailIndex, start: tailStart, end: tailEnd },
    ];
    let joined = tailToken;
    let cursor = plainLineIndex + 1;
    while (cursor < cloned.length) {
      const nextSpans = cloned[cursor].spans;
      const headIndex = firstNonBlankSpanIndex(nextSpans);
      if (headIndex < 0 || nextSpans[headIndex].href || nextSpans[headIndex].file) break;
      const headText = nextSpans[headIndex].text;
      const headMatch = HEAD_PATH_CONTINUATION.exec(headText);
      if (!headMatch) break;
      if (headIndex > 0 && headMatch[1].length > 0) break;
      const start = headMatch[1].length;
      const chunk = headMatch[2];
      const end = start + chunk.length;
      slices.push({ line: cursor, span: headIndex, start, end });
      joined += chunk;
      const reachesLineEnd = headText.slice(end).trim().length === 0 && !hasTrailingNonBlank(nextSpans, headIndex);
      if (!reachesLineEnd || hasKnownFileExtension(trimLinkCandidate(joined))) break;
      cursor += 1;
    }
    if (slices.length > 1) {
      const candidate = trimLinkCandidate(joined);
      const file = hasKnownFileExtension(candidate) && looksLikeFilePath(candidate) ? safeSessionFilePath(candidate) : undefined;
      if (file) {
        const trimDelta = joined.length - candidate.length;
        if (trimDelta > 0) {
          const lastSlice = slices[slices.length - 1];
          lastSlice.end = Math.max(lastSlice.start, lastSlice.end - trimDelta);
        }
        for (const slice of slices) {
          if (slice.end <= slice.start) continue;
          const targetSpans = cloned[slice.line].spans;
          const orig = targetSpans[slice.span];
          const replacement: TranscriptSpan[] = [];
          if (slice.start > 0) {
            replacement.push({ text: orig.text.slice(0, slice.start), ...(orig.style ? { style: orig.style } : {}) });
          }
          replacement.push({
            text: orig.text.slice(slice.start, slice.end),
            ...(orig.style ? { style: orig.style } : {}),
            file,
          });
          if (slice.end < orig.text.length) {
            replacement.push({ text: orig.text.slice(slice.end), ...(orig.style ? { style: orig.style } : {}) });
          }
          targetSpans.splice(slice.span, 1, ...replacement);
        }
        plainLineIndex = slices[slices.length - 1].line + 1;
        continue;
      }
    }
    plainLineIndex += 1;
  }
  return cloned;
}

function createLineNode(
  line: TranscriptLine,
  openExternalLink?: (href: string) => void,
  openFileLink?: (file: string) => void,
): HTMLDivElement {
  const node = document.createElement('div');
  node.className = 'transcript-line';
  for (const segment of line.spans) {
    const href = segment.href && safeExternalHttpUrl(segment.href);
    const file = !href && segment.file ? safeSessionFilePath(segment.file) : undefined;
    if (href) {
      node.appendChild(createLinkElement(segment.text, segment.style, href, () => openExternalLink?.(href)));
      continue;
    }
    if (file && openFileLink) {
      node.appendChild(createFileLinkElement(segment.text, segment.style, file, openFileLink));
      continue;
    }
    if (openFileLink) {
      const matches = findFilePathLinks(segment.text);
      if (matches.length > 0) {
        let cursor = 0;
        for (const match of matches) {
          if (match.start > cursor) {
            node.appendChild(createPlainSpan(segment.text.slice(cursor, match.start), segment.style));
          }
          node.appendChild(createFileLinkElement(match.text, segment.style, match.file, openFileLink));
          cursor = match.end;
        }
        if (cursor < segment.text.length) {
          node.appendChild(createPlainSpan(segment.text.slice(cursor), segment.style));
        }
        continue;
      }
    }
    node.appendChild(createPlainSpan(segment.text, segment.style));
  }
  node.dataset.transcriptKey = JSON.stringify(line.spans);
  return node;
}

function createPlainSpan(text: string, style?: string): HTMLSpanElement {
  const span = document.createElement('span');
  if (style) span.setAttribute('style', style);
  span.textContent = text;
  return span;
}

function createLinkElement(
  text: string,
  style: string | undefined,
  href: string,
  onClick: () => void,
): HTMLAnchorElement {
  const anchor = document.createElement('a');
  if (style) anchor.setAttribute('style', style);
  anchor.textContent = text;
  anchor.href = href;
  anchor.rel = 'noopener noreferrer';
  anchor.addEventListener('click', (event) => {
    event.preventDefault();
    onClick();
  });
  return anchor;
}

function createFileLinkElement(
  text: string,
  style: string | undefined,
  file: string,
  openFileLink: (file: string) => void,
): HTMLAnchorElement {
  const anchor = document.createElement('a');
  if (style) anchor.setAttribute('style', style);
  anchor.className = 'tb-file-link';
  anchor.textContent = text;
  anchor.href = '#';
  anchor.dataset.tbFile = file;
  anchor.addEventListener('click', (event) => {
    event.preventDefault();
    openFileLink(file);
  });
  return anchor;
}

function validRevision(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

function validLines(value: unknown): value is TranscriptLine[] {
  if (!Array.isArray(value) || value.length > 2_000) return false;
  let characters = 0;
  for (const line of value) {
    if (!line || typeof line !== 'object' || !Array.isArray((line as TranscriptLine).spans)) return false;
    const spans = (line as TranscriptLine).spans;
    if (spans.length > 1_024) return false;
    for (const span of spans) {
      if (!span || typeof span.text !== 'string') return false;
      if (span.style !== undefined && (typeof span.style !== 'string' || span.style.length > 256)) return false;
      if (span.href !== undefined && (typeof span.href !== 'string' || !safeExternalHttpUrl(span.href))) return false;
      if (span.file !== undefined && (typeof span.file !== 'string' || !safeSessionFilePath(span.file))) return false;
      characters += span.text.length;
      if (characters > 1_000_000) return false;
    }
  }
  return true;
}

function decodePayload<T>(base64: string): T | undefined {
  if (!base64 || base64.length > 2_000_000) return undefined;
  try {
    const binary = atob(base64);
    const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
    return JSON.parse(new TextDecoder().decode(bytes)) as T;
  } catch {
    return undefined;
  }
}
