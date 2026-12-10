import { randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const MAX_SESSION_UPLOAD_BYTES = 4 * 1024 * 1024;
export const MAX_SESSION_VIDEO_UPLOAD_BYTES = 24 * 1024 * 1024;
export const MAX_SESSION_UPLOAD_CHUNK_BYTES = 512 * 1024;
export const MAX_SESSION_UPLOAD_CHUNKS = 512;

interface SaveSessionUploadOptions {
  sessionId: string;
  mime: string;
  fileName?: string;
  data: Uint8Array;
  root?: string;
  maxBytes?: number;
}

export interface ChunkedSessionUploadInput {
  clientId: number;
  id: string;
  sessionId: string;
  mime: string;
  fileName?: string;
  data: Uint8Array;
  chunkIndex: number;
  totalChunks: number;
  totalBytes?: number;
  root?: string;
}

export type ChunkedSessionUploadResult =
  | { done: false; ackChunkIndex: number }
  | { done: true; path: string };

const ISO_BMFF_BOXES = new Set(['ftyp', 'moov', 'mdat', 'wide', 'free', 'skip']);

function isIsoBmffVideo(data: Uint8Array): boolean {
  if (data.length < 12) return false;
  const box = Buffer.from(data.subarray(4, 8)).toString('ascii');
  return ISO_BMFF_BOXES.has(box);
}

const formats = {
  'image/jpeg': {
    extension: 'jpg',
    isVideo: false,
    valid: (data: Uint8Array) => data.length >= 4 && data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff,
    error: 'invalid JPEG data',
  },
  'image/png': {
    extension: 'png',
    isVideo: false,
    valid: (data: Uint8Array) =>
      data.length >= 8 && Buffer.from(data.subarray(0, 8)).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])),
    error: 'invalid PNG data',
  },
  'image/webp': {
    extension: 'webp',
    isVideo: false,
    valid: (data: Uint8Array) =>
      data.length >= 12 && Buffer.from(data.subarray(0, 4)).toString('ascii') === 'RIFF' &&
      Buffer.from(data.subarray(8, 12)).toString('ascii') === 'WEBP',
    error: 'invalid WebP data',
  },
  'video/mp4': {
    extension: 'mp4',
    isVideo: true,
    valid: isIsoBmffVideo,
    error: 'invalid MP4 data',
  },
  'video/quicktime': {
    extension: 'mov',
    isVideo: true,
    valid: isIsoBmffVideo,
    error: 'invalid QuickTime video data',
  },
  'video/webm': {
    extension: 'webm',
    isVideo: true,
    valid: (data: Uint8Array) =>
      data.length >= 4 && data[0] === 0x1a && data[1] === 0x45 && data[2] === 0xdf && data[3] === 0xa3,
    error: 'invalid WebM data',
  },
} as const;

/** Save a phone-provided image, video, or file to a private path that a local agent can inspect. */
export function saveSessionUpload(options: SaveSessionUploadOptions): string {
  // Opaque files are never executed or rendered by Host. Keep only a bounded
  // extension; neither the original name nor a path supplied by a peer is trusted.
  const extension = options.fileName?.match(/\.([a-zA-Z0-9]{1,16})$/)?.[1].toLowerCase() ?? 'bin';
  const normalizedMime = options.mime === 'image/jpg'
    ? 'image/jpeg'
    : options.mime === 'video/x-m4v'
      ? 'video/mp4'
      : options.mime;
  const format = normalizedMime === 'application/octet-stream'
    ? { extension, isVideo: false, valid: (_data: Uint8Array) => true, error: 'invalid file data' }
    : formats[normalizedMime as keyof typeof formats];
  if (!format) throw new Error(`unsupported upload type ${options.mime}`);
  if (options.data.length === 0) throw new Error('empty upload');
  const maxBytes = options.maxBytes ?? (format.isVideo ? MAX_SESSION_VIDEO_UPLOAD_BYTES : MAX_SESSION_UPLOAD_BYTES);
  if (options.data.length > maxBytes) {
    throw new Error(`upload exceeds ${maxBytes} bytes`);
  }
  if (!format.valid(options.data)) throw new Error(format.error);

  const root = options.root || join(homedir(), '.termbridge', 'uploads');
  const safeSessionId = options.sessionId.replace(/[^a-zA-Z0-9._-]+/g, '-').slice(0, 80) || 'session';
  const directory = join(root, safeSessionId);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  chmodSync(directory, 0o700);
  const path = join(directory, `${randomUUID()}.${format.extension}`);
  writeFileSync(path, options.data, { flag: 'wx', mode: 0o600 });
  return path;
}

interface PendingChunkedUpload {
  clientId: number;
  sessionId: string;
  mime: string;
  fileName?: string;
  totalChunks: number;
  expectedBytes?: number;
  maxBytes: number;
  nextChunkIndex: number;
  receivedBytes: number;
  chunks: Buffer[];
  updatedAt: number;
}

/**
 * Bounded in-order assembler for chunked `session_upload` transfers.
 * Keeps individual WebSocket frames <= 512 KiB so relay heartbeats and
 * Cloudflare Workers' 1 MiB frame cap never starve during video uploads.
 */
export class ChunkedUploadAssembler {
  private static readonly MAX_ACTIVE_PER_CLIENT = 4;
  private static readonly IDLE_TTL_MS = 2 * 60 * 1000;
  private readonly active = new Map<string, PendingChunkedUpload>();

  receive(input: ChunkedSessionUploadInput): ChunkedSessionUploadResult {
    this.sweepExpired();
    if (!Number.isInteger(input.totalChunks) || input.totalChunks < 1 || input.totalChunks > MAX_SESSION_UPLOAD_CHUNKS) {
      throw new Error('invalid upload chunk count');
    }
    if (!Number.isInteger(input.chunkIndex) || input.chunkIndex < 0 || input.chunkIndex >= input.totalChunks) {
      throw new Error('invalid upload chunk index');
    }
    if (input.data.length === 0 || input.data.length > MAX_SESSION_UPLOAD_CHUNK_BYTES) {
      throw new Error(`upload chunk size must be 1..${MAX_SESSION_UPLOAD_CHUNK_BYTES} bytes`);
    }

    const normalizedMime = input.mime === 'image/jpg'
      ? 'image/jpeg'
      : input.mime === 'video/x-m4v'
        ? 'video/mp4'
        : input.mime;
    const isVideo = normalizedMime === 'video/mp4' || normalizedMime === 'video/quicktime' || normalizedMime === 'video/webm';
    const maxBytes = isVideo ? MAX_SESSION_VIDEO_UPLOAD_BYTES : MAX_SESSION_UPLOAD_BYTES;
    if (input.totalBytes !== undefined && (!Number.isInteger(input.totalBytes) || input.totalBytes <= 0 || input.totalBytes > maxBytes)) {
      throw new Error(`upload exceeds ${maxBytes} bytes`);
    }

    const key = `${input.clientId}:${input.id}`;
    let entry = this.active.get(key);
    if (input.chunkIndex === 0) {
      if (entry) this.active.delete(key);
      let clientCount = 0;
      for (const existing of this.active.values()) {
        if (existing.clientId === input.clientId) clientCount++;
      }
      if (clientCount >= ChunkedUploadAssembler.MAX_ACTIVE_PER_CLIENT) {
        throw new Error('too many concurrent uploads');
      }
      entry = {
        clientId: input.clientId,
        sessionId: input.sessionId,
        mime: input.mime,
        fileName: input.fileName,
        totalChunks: input.totalChunks,
        expectedBytes: input.totalBytes,
        maxBytes,
        nextChunkIndex: 0,
        receivedBytes: 0,
        chunks: [],
        updatedAt: Date.now(),
      };
      this.active.set(key, entry);
    }

    if (!entry) {
      throw new Error('missing initial upload chunk');
    }
    if (
      entry.sessionId !== input.sessionId
      || entry.mime !== input.mime
      || entry.totalChunks !== input.totalChunks
      || input.chunkIndex !== entry.nextChunkIndex
    ) {
      this.active.delete(key);
      throw new Error('out-of-order or mismatched upload chunk');
    }

    const nextSize = entry.receivedBytes + input.data.length;
    if (nextSize > entry.maxBytes || (entry.expectedBytes !== undefined && nextSize > entry.expectedBytes)) {
      this.active.delete(key);
      throw new Error(`upload exceeds ${entry.maxBytes} bytes`);
    }

    entry.chunks.push(Buffer.from(input.data));
    entry.receivedBytes = nextSize;
    entry.nextChunkIndex += 1;
    entry.updatedAt = Date.now();

    if (entry.nextChunkIndex < entry.totalChunks) {
      return { done: false, ackChunkIndex: input.chunkIndex };
    }

    this.active.delete(key);
    if (entry.expectedBytes !== undefined && entry.receivedBytes !== entry.expectedBytes) {
      throw new Error('incomplete chunked upload');
    }
    const merged = Buffer.concat(entry.chunks, entry.receivedBytes);
    const path = saveSessionUpload({
      sessionId: entry.sessionId,
      mime: entry.mime,
      fileName: entry.fileName,
      data: merged,
      root: input.root,
      maxBytes: entry.maxBytes,
    });
    return { done: true, path };
  }

  dropClient(clientId: number): void {
    for (const [key, entry] of this.active) {
      if (entry.clientId === clientId) this.active.delete(key);
    }
  }

  private sweepExpired(): void {
    const cutoff = Date.now() - ChunkedUploadAssembler.IDLE_TTL_MS;
    for (const [key, entry] of this.active) {
      if (entry.updatedAt < cutoff) this.active.delete(key);
    }
  }
}
