import { randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const MAX_SESSION_UPLOAD_BYTES = 4 * 1024 * 1024;
export const MAX_SESSION_VIDEO_UPLOAD_BYTES = 24 * 1024 * 1024;

interface SaveSessionUploadOptions {
  sessionId: string;
  mime: string;
  fileName?: string;
  data: Uint8Array;
  root?: string;
  maxBytes?: number;
}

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
