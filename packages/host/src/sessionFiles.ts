import { execFile } from 'node:child_process';
import { constants } from 'node:fs';
import { open, opendir, realpath, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, delimiter, isAbsolute, join, normalize, posix, relative, resolve, sep } from 'node:path';
import { promisify } from 'node:util';
import { gzipSync } from 'node:zlib';
import { isPrivateName, isPrivatePath } from '@termbridge/review';

const execFileAsync = promisify(execFile);
const FILE_LOCATION_SUFFIX = /(?::\d+(?::\d+)?(?:-\d+(?::\d+)?)?|#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?)$/i;
const SKIP_SEARCH_DIRS = new Set([
  '.git', 'node_modules', 'dist', 'build', '.build', '.next', 'target', 'DerivedData', '.gradle', 'Pods', '.turbo', '.cache',
]);
const MAX_WALK_DEPTH = 12;
const MAX_WALK_ENTRIES = 15_000;

/** Strip trailing `:line[:col][-endLine[:endCol]]` or `#Lline[Ccol][-LendLine[CendCol]]` locators. */
export function stripFileLocationSuffix(rawPath: string): string {
  const stripped = rawPath.replace(FILE_LOCATION_SUFFIX, '');
  return stripped || rawPath;
}

export const FILE_CHUNK_BYTES = 128 * 1024;
export const FILE_MIN_CHUNK_BYTES = 4 * 1024;
export const FILE_MAX_CHUNK_BYTES = 512 * 1024;
export const FILE_MAX_BYTES = 20 * 1024 * 1024;
export const FILE_DOWNLOAD_MAX_BYTES = 200 * 1024 * 1024;
const IMAGE_PREVIEW_EXT = /\.(?:png|jpe?g|webp|heic|heif|tiff?|bmp|avif)$/i;
const IMAGE_PREVIEW_MIN_BYTES = 192 * 1024;
const IMAGE_PREVIEW_MIN_DIMENSION = 256;
const IMAGE_PREVIEW_MAX_DIMENSION = 4096;
const IMAGE_PREVIEW_CACHE_MAX_ENTRIES = 12;
const IMAGE_PREVIEW_CACHE_MAX_BYTES = 8 * 1024 * 1024;
const IMAGE_PREVIEW_MAX_PIXELS = 64_000_000;

interface CachedImagePreview {
  data: Buffer | null;
  version: string;
}

const imagePreviewCache = new Map<string, CachedImagePreview>();
let imagePreviewCacheBytes = 0;

function getCachedImagePreview(key: string): CachedImagePreview | undefined {
  const hit = imagePreviewCache.get(key);
  if (!hit) return undefined;
  imagePreviewCache.delete(key);
  imagePreviewCache.set(key, hit);
  return hit;
}

function setCachedImagePreview(key: string, entry: CachedImagePreview): void {
  const existing = imagePreviewCache.get(key);
  if (existing) {
    imagePreviewCacheBytes -= existing.data?.length ?? 0;
    imagePreviewCache.delete(key);
  }
  imagePreviewCache.set(key, entry);
  imagePreviewCacheBytes += entry.data?.length ?? 0;
  while (imagePreviewCache.size > IMAGE_PREVIEW_CACHE_MAX_ENTRIES || imagePreviewCacheBytes > IMAGE_PREVIEW_CACHE_MAX_BYTES) {
    const oldest = imagePreviewCache.entries().next().value;
    if (!oldest) break;
    imagePreviewCache.delete(oldest[0]);
    imagePreviewCacheBytes -= oldest[1].data?.length ?? 0;
  }
}

function resolvePreviewMaxDimension(requested?: number): number | undefined {
  if (typeof requested !== 'number' || !Number.isSafeInteger(requested)) return undefined;
  return Math.max(IMAGE_PREVIEW_MIN_DIMENSION, Math.min(IMAGE_PREVIEW_MAX_DIMENSION, requested));
}

async function renderImagePreview(target: string, rawVersion: string, originalSize: number, maxDim: number): Promise<CachedImagePreview> {
  const cacheKey = `${rawVersion}:preview:${maxDim}`;
  const cached = getCachedImagePreview(cacheKey);
  if (cached) return cached;
  try {
    const { default: sharp } = await import('sharp');
    const preview = await sharp(target, { limitInputPixels: IMAGE_PREVIEW_MAX_PIXELS })
      .rotate()
      .resize({ width: maxDim, height: maxDim, fit: 'inside', withoutEnlargement: true })
      .jpeg({ quality: 82 })
      .toBuffer();
    if (preview.length > 0 && preview.length < Math.floor(originalSize * 0.75)) {
      const entry: CachedImagePreview = { data: preview, version: cacheKey };
      setCachedImagePreview(cacheKey, entry);
      return entry;
    }
  } catch {
    // Fall back transparently to the original lossless bytes if sharp cannot decode this image.
  }
  const fallback: CachedImagePreview = { data: null, version: rawVersion };
  setCachedImagePreview(cacheKey, fallback);
  return fallback;
}

export interface SessionFileRequest {
  path: string;
  offset: number;
  version?: string;
  download?: boolean;
  chunkSize?: number;
  acceptEncoding?: 'gzip';
  ifNoneMatchVersion?: string;
  previewMaxDimension?: number;
}

export interface SessionFileChunkResult {
  name: string;
  path: string;
  rootPath: string;
  size: number;
  version: string;
  offset: number;
  data: Buffer;
  eof: boolean;
  encoding?: 'gzip';
  rawLength?: number;
  notModified?: boolean;
  isPreview?: boolean;
  originalSize?: number;
}

function resolveChunkBytes(requested?: number): number {
  if (typeof requested !== 'number' || !Number.isSafeInteger(requested)) return FILE_CHUNK_BYTES;
  return Math.max(FILE_MIN_CHUNK_BYTES, Math.min(FILE_MAX_CHUNK_BYTES, requested));
}

function maybeGzipChunk(
  data: Buffer,
  acceptEncoding?: 'gzip',
): { data: Buffer; encoding?: 'gzip'; rawLength?: number } {
  if (acceptEncoding !== 'gzip' || data.length < 256) return { data };
  const compressed = gzipSync(data, { level: 1 });
  // Only use gzip when it meaningfully shrinks the chunk (avoids bloating PNG/JPEG/HEIC/MP4).
  if (compressed.length < Math.floor(data.length * 0.92)) {
    return { data: compressed, encoding: 'gzip', rawLength: data.length };
  }
  return { data };
}

/** The two Git operations a committed read needs, supplied by the review service. */
export interface CommittedFiles {
  locate(path: string): Promise<{ root: string; relativePath: string } | undefined>;
  committedFile(root: string, relativePath: string): Promise<{ id: string; data: Buffer }>;
}

export interface SessionFileOptions {
  /** Permit explicit non-private `~/` or absolute paths inside safe home/artifact locations (still blocking credentials, dotfiles, `Library`, and system paths). */
  allowSafeHomePaths?: boolean;
  /** Overridable home directory for tests. */
  homeDir?: string;
}

const BLOCKED_HOME_TOP_DIRS = new Set(['library', 'applications']);
/** Well-known non-secret agent skill, rule, plan and artifact directories under `$HOME` whose non-private files may be previewed directly. */
const SAFE_HOME_DOT_PREFIXES: readonly (readonly string[])[] = [
  ['.agents', 'skills'],
  ['.agents', 'skill-backups'],
  ['.bailian', 'skills'],
  ['.cua-driver', 'skills'],
  ['.claude', 'plans'],
  ['.claude', 'skills'],
  ['.claude', 'commands'],
  ['.claude', 'agents'],
  ['.claude', 'hooks'],
  ['.claude', 'plugins'],
  ['.claude', 'rules'],
  ['.codex', 'skills', '.system'],
  ['.codex', 'skills'],
  ['.codex', 'prompts'],
  ['.codex', 'rules'],
  ['.codex', 'plugins'],
  ['.codex', 'memories'],
  ['.codex', 'memories_v2'],
  ['.codex', 'generated_images'],
  ['.codex', 'attachments'],
  ['.gemini', 'skills'],
  ['.gemini', 'antigravity', 'skills'],
  ['.gemini', 'antigravity-cli', 'brain'],
  ['.gemini', 'antigravity-cli', 'skills'],
  ['.gemini', 'antigravity-cli', 'builtin', 'skills'],
  ['.gemini', 'antigravity-cli', 'builtin', 'plugins'],
  ['.gemini', 'antigravity-cli', 'annotations'],
  ['.gemini', 'config', 'skills'],
  ['.gemini', 'config', 'plugins'],
  ['.gemini', 'config', 'hooks'],
  ['.cursor', 'skills'],
  ['.cursor', 'rules'],
  ['.opencode', 'skills'],
  ['.windsurf', 'skills'],
  ['.meta-canvas'],
];
/** Agent root dot-directories whose top-level non-private Markdown/text guides (e.g. `GEMINI.md`, `AGENTS.md`, `CLAUDE.md`) may be previewed directly. */
const SAFE_HOME_DOT_MARKDOWN_DIRS = new Set(['.agents', '.claude', '.codex', '.cursor', '.gemini']);
const SAFE_ROOT_DOC_EXT = /\.(?:md|markdown|txt)$/i;

/** Explicit file clicks: bounded reads rooted in this session, never arbitrary shell/HTTP. */
export async function readSessionFile(cwd: string, request: SessionFileRequest,
  extraRoots = (process.env.TB_FILE_PREVIEW_ROOTS || '').split(delimiter).filter(Boolean),
  options: SessionFileOptions = {}): Promise<SessionFileChunkResult> {
  const { path, offset, download } = request;
  const maxBytes = download === true ? FILE_DOWNLOAD_MAX_BYTES : FILE_MAX_BYTES;
  const limitMessage = download === true ? 'File exceeds the 200 MiB download limit' : 'File exceeds the 20 MiB preview limit';
  if (typeof path !== 'string' || !path || path.length > 4096 || /[\x00-\x1f\x7f]/.test(path) ||
      !Number.isSafeInteger(offset) || offset < 0 || offset > maxBytes) throw new Error('Invalid file request');
  if (isPrivatePath(path)) throw new Error('Private configuration cannot be previewed');
  const { target, rootPath } = await resolveSessionPath(cwd, path, extraRoots, options);
  const before = await stat(target);
  if (!before.isFile()) throw new Error('Only regular files can be previewed');
  if (before.size > maxBytes) throw new Error(limitMessage);
  const file = await open(target, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const metadata = await file.stat({ bigint: true });
    if (!metadata.isFile() || metadata.ino !== BigInt(before.ino) || metadata.dev !== BigInt(before.dev)) throw new Error('File changed; reopen its preview');
    const size = Number(metadata.size);
    const rawVersion = `${metadata.dev}:${metadata.ino}:${metadata.size}:${metadata.mtimeNs}:${metadata.ctimeNs}`;
    if (size > maxBytes) throw new Error('File changed; reopen its preview');

    const previewMaxDim = download === true ? undefined : resolvePreviewMaxDimension(request.previewMaxDimension);
    const wantsImagePreview = previewMaxDim !== undefined && size > IMAGE_PREVIEW_MIN_BYTES && IMAGE_PREVIEW_EXT.test(target);

    if (wantsImagePreview && previewMaxDim !== undefined) {
      const expectedPreviewVersion = `${rawVersion}:preview:${previewMaxDim}`;
      if (offset === 0 && request.ifNoneMatchVersion === expectedPreviewVersion) {
        const cached = getCachedImagePreview(expectedPreviewVersion);
        return {
          name: basename(target), path: target, rootPath,
          size: cached?.data?.length ?? size,
          version: expectedPreviewVersion,
          offset: 0, data: Buffer.alloc(0), eof: true, notModified: true,
          isPreview: true, originalSize: size,
        };
      }
      const preview = await renderImagePreview(target, rawVersion, size, previewMaxDim);
      if (preview.data) {
        const previewSize = preview.data.length;
        const previewVersion = preview.version;
        if (offset > previewSize || (offset > 0 && !request.version) ||
            (request.version !== undefined && request.version !== previewVersion)) throw new Error('File changed; reopen its preview');
        const after = await file.stat({ bigint: true });
        if (after.size !== metadata.size || after.mtimeNs !== metadata.mtimeNs || after.ctimeNs !== metadata.ctimeNs) throw new Error('File changed; reopen its preview');
        const chunkBytes = resolveChunkBytes(request.chunkSize);
        const slice = Buffer.from(preview.data.subarray(offset, Math.min(previewSize, offset + chunkBytes)));
        const encoded = maybeGzipChunk(slice, request.acceptEncoding);
        return {
          name: basename(target), path: target, rootPath,
          size: previewSize, version: previewVersion, offset,
          ...encoded, eof: offset + slice.length === previewSize,
          isPreview: true, originalSize: size,
        };
      }
    }

    const version = rawVersion;
    if (offset > size || (offset > 0 && !request.version) ||
        (request.version !== undefined && request.version !== version)) throw new Error('File changed; reopen its preview');
    if (offset === 0 && request.ifNoneMatchVersion && request.ifNoneMatchVersion === version) {
      return {
        name: basename(target), path: target, rootPath, size, version,
        offset: 0, data: Buffer.alloc(0), eof: true, notModified: true,
      };
    }
    const chunkBytes = resolveChunkBytes(request.chunkSize);
    const data = Buffer.alloc(Math.min(chunkBytes, size - offset));
    const { bytesRead } = await file.read(data, 0, data.length, offset);
    const after = await file.stat({ bigint: true });
    if (bytesRead !== data.length || after.size !== metadata.size || after.mtimeNs !== metadata.mtimeNs || after.ctimeNs !== metadata.ctimeNs) throw new Error('File changed; reopen its preview');
    const encoded = maybeGzipChunk(data, request.acceptEncoding);
    return {
      name: basename(target), path: target, rootPath, size, version, offset,
      ...encoded, eof: offset + bytesRead === size,
    };
  } finally { await file.close(); }
}

/**
 * The committed version of a file inside one of this session's roots, so a
 * changed or deleted file can be compared with what it was. The version names
 * the blob: if HEAD moves between chunks, the read restarts instead of mixing.
 */
export async function readSessionRevision(cwd: string, request: SessionFileRequest, git: CommittedFiles,
  extraRoots = (process.env.TB_FILE_PREVIEW_ROOTS || '').split(delimiter).filter(Boolean)): Promise<SessionFileChunkResult> {
  const { path: rawPath, offset } = request;
  if (typeof rawPath !== 'string' || !rawPath || rawPath.length > 4096 || /[\x00-\x1f\x7f]/.test(rawPath) ||
      !Number.isSafeInteger(offset) || offset < 0 || offset > FILE_MAX_BYTES) throw new Error('Invalid file request');
  const path = stripFileLocationSuffix(rawPath);
  if (isPrivatePath(rawPath) || isPrivatePath(path)) throw new Error('Private configuration cannot be previewed');
  const roots = await Promise.all([cwd, ...extraRoots].map(root => realpath(root)));
  // A deleted file has no real path of its own; the repository lookup resolves its parents.
  const absolute = normalize(path.startsWith('~/') ? resolve(homedir(), path.slice(2)) : resolve(roots[0], path));
  const location = await git.locate(absolute);
  if (!location) throw new Error('File is not inside a Git repository');
  const target = join(location.root, ...location.relativePath.split('/'));
  const rootPath = roots.find(root => {
    const local = relative(root, target);
    return local !== '..' && !local.startsWith(`..${sep}`) && !isAbsolute(local);
  });
  if (!rootPath) throw new Error('File is outside this session workspace');
  if (isPrivatePath(location.relativePath)) throw new Error('Private configuration cannot be previewed');
  const blob = await git.committedFile(location.root, location.relativePath);
  const size = blob.data.length;
  const version = `HEAD:${blob.id}`;
  if (size > FILE_MAX_BYTES) throw new Error('File exceeds the 20 MiB preview limit');
  if (offset > size || (offset > 0 && !request.version) ||
      (request.version !== undefined && request.version !== version)) throw new Error('File changed; reopen its preview');
  if (offset === 0 && request.ifNoneMatchVersion && request.ifNoneMatchVersion === version) {
    return {
      name: basename(target), path: target, rootPath, size, version,
      offset: 0, data: Buffer.alloc(0), eof: true, notModified: true,
    };
  }
  const chunkBytes = resolveChunkBytes(request.chunkSize);
  const raw = Buffer.from(blob.data.subarray(offset, Math.min(size, offset + chunkBytes)));
  const encoded = maybeGzipChunk(raw, request.acceptEncoding);
  return {
    name: basename(target), path: target, rootPath, size, version, offset,
    ...encoded, eof: offset + raw.length === size,
  };
}

function expandHome(value: string, homeDir = homedir()): string {
  if (value === '~') return homeDir;
  if (value.startsWith('~/')) return resolve(homeDir, value.slice(2));
  return value;
}

async function resolveSessionPath(
  cwd: string,
  rawPath: string,
  extraRoots: string[],
  options: SessionFileOptions & { forDirectory?: boolean } = {},
) {
  if (typeof rawPath !== 'string' || !rawPath || rawPath.length > 4096 || /[\x00-\x1f\x7f]/.test(rawPath)) throw new Error('Invalid file path');
  const cleanPath = stripFileLocationSuffix(rawPath);
  if (isPrivatePath(rawPath) || isPrivatePath(cleanPath)) throw new Error('Private configuration cannot be previewed');
  const homeDir = options.homeDir ?? homedir();
  const primaryRoot = await realpath(expandHome(cwd, homeDir));
  const resolvedExtras = (await Promise.all(
    extraRoots.map(async root => {
      try { return await realpath(expandHome(root, homeDir)); } catch { return undefined; }
    }),
  )).filter((root): root is string => Boolean(root));
  const roots = [primaryRoot, ...resolvedExtras];

  const candidatePaths = cleanPath === rawPath ? [rawPath] : [rawPath, cleanPath];
  let target: string | undefined;
  let lastError: unknown;

  for (const candidate of candidatePaths) {
    if (candidate.startsWith('~/') || isAbsolute(candidate)) {
      const resolved = candidate.startsWith('~/') ? resolve(homeDir, candidate.slice(2)) : resolve(candidate);
      try {
        target = await realpath(resolved);
        break;
      } catch (error) {
        lastError = error;
      }
      continue;
    }
    for (const root of roots) {
      try {
        target = await realpath(resolve(root, candidate));
        break;
      } catch (error) {
        lastError = error;
      }
    }
    if (target) break;
  }

  // Fallback for safe home dot-directories emitted without a leading `~/` (e.g. `.gemini/antigravity-cli/brain/...`).
  let resolvedFromSafeHomeRelative = false;
  if (!target && isNotFoundError(lastError) && options.allowSafeHomePaths && isSafeHomeDotRelative(cleanPath)) {
    const normalized = posix.normalize(cleanPath.replace(/^\.\//, ''));
    try {
      target = await realpath(resolve(homeDir, normalized));
      resolvedFromSafeHomeRelative = true;
    } catch (error) {
      lastError = error;
    }
  }

  // Fallback for shortened relative links emitted by Agents (e.g. `timeline.css:42` or `features/timeline/timeline.css`).
  if (!target && isNotFoundError(lastError) && isSafeRelativeSuffixQuery(cleanPath)) {
    const matched = await findByRelativeSuffix(roots, cleanPath);
    if (matched) target = matched;
  }

  if (!target) throw lastError ?? new Error('File cannot be read');

  let rootPath = roots.find(root => {
    const local = relative(root, target);
    return local !== '..' && !local.startsWith(`..${sep}`) && !isAbsolute(local);
  });
  let fromSafeHome = false;
  if (!rootPath && options.allowSafeHomePaths && (cleanPath.startsWith('~/') || isAbsolute(cleanPath) || resolvedFromSafeHomeRelative)) {
    const homeReal = await realpath(homeDir).catch(() => undefined);
    const safeRoot = homeReal ? resolveSafeHomeRoot(homeReal, target, options.forDirectory === true) : undefined;
    if (safeRoot) {
      rootPath = safeRoot;
      fromSafeHome = true;
    }
  }
  if (!rootPath) throw new Error('File is outside this session workspace');
  if (target.split(sep).some(isPrivateName)) throw new Error('Private configuration cannot be previewed');
  return { target, rootPath, fromSafeHome };
}

function resolveSafeHomeRoot(homeReal: string, targetReal: string, forDirectory = false): string | undefined {
  const local = relative(homeReal, targetReal);
  if (!local || local === '..' || local.startsWith(`..${sep}`) || isAbsolute(local)) return undefined;
  const segments = local.split(sep).filter(Boolean);
  if (segments.length === 0) return undefined;
  if (BLOCKED_HOME_TOP_DIRS.has(segments[0]!.toLowerCase())) return undefined;
  for (const segment of segments) {
    if (isPrivateName(segment)) return undefined;
  }
  let matchedPrefix: readonly string[] | undefined;
  for (const prefix of SAFE_HOME_DOT_PREFIXES) {
    const lengthOk = forDirectory ? segments.length >= prefix.length : segments.length > prefix.length;
    if (lengthOk && prefix.every((part, i) => segments[i] === part)) {
      if (!matchedPrefix || prefix.length > matchedPrefix.length) matchedPrefix = prefix;
    }
  }
  if (matchedPrefix) {
    for (const segment of segments.slice(matchedPrefix.length)) {
      if (segment.startsWith('.')) return undefined;
    }
    return join(homeReal, ...matchedPrefix);
  }
  if (!forDirectory && segments.length === 2 && SAFE_HOME_DOT_MARKDOWN_DIRS.has(segments[0]!)) {
    const fileName = segments[1]!;
    if (!fileName.startsWith('.') && SAFE_ROOT_DOC_EXT.test(fileName)) {
      return join(homeReal, segments[0]!);
    }
    return undefined;
  }
  for (const segment of segments) {
    if (segment.startsWith('.')) return undefined;
  }
  return segments.length > 1 || forDirectory ? join(homeReal, segments[0]!) : homeReal;
}

function isNotFoundError(error: unknown): boolean {
  return Boolean(error && typeof error === 'object' && 'code' in error && (error as { code?: string }).code === 'ENOENT');
}

function isSafeHomeDotRelative(value: string): boolean {
  if (!value || isAbsolute(value) || value.startsWith('~/')) return false;
  const normalized = posix.normalize(value.replace(/^\.\//, ''));
  if (!normalized || normalized === '.' || normalized === '..' || normalized.startsWith('../') || normalized.includes('/../')) {
    return false;
  }
  const segments = normalized.split('/').filter(Boolean);
  return SAFE_HOME_DOT_PREFIXES.some((prefix) =>
    segments.length > prefix.length && prefix.every((part, idx) => segments[idx] === part),
  );
}

function isSafeRelativeSuffixQuery(value: string): boolean {
  if (!value || isAbsolute(value) || value.startsWith('~/')) return false;
  const normalized = posix.normalize(value.replace(/^\.\//, ''));
  if (!normalized || normalized === '.' || normalized === '..' || normalized.startsWith('../') || normalized.includes('/../')) {
    return false;
  }
  return true;
}

async function findByRelativeSuffix(roots: string[], query: string): Promise<string | undefined> {
  const normalizedQuery = posix.normalize(query.replace(/^\.\//, ''));
  const suffix = `/${normalizedQuery}`;

  for (const root of roots) {
    const candidates = await collectRelativeFilesInRoot(root, normalizedQuery, suffix);
    if (candidates.length === 0) continue;
    candidates.sort((a, b) => a.split('/').length - b.split('/').length || a.localeCompare(b));
    for (const rel of candidates) {
      if (isPrivatePath(rel)) continue;
      try {
        const real = await realpath(join(root, ...rel.split('/')));
        const local = relative(root, real);
        if (local === '..' || local.startsWith(`..${sep}`) || isAbsolute(local)) continue;
        if (real.split(sep).some(isPrivateName)) continue;
        if ((await stat(real)).isFile()) return real;
      } catch {
        // Skip unreadable or vanished candidates.
      }
    }
  }
  return undefined;
}

async function collectRelativeFilesInRoot(root: string, normalizedQuery: string, suffix: string): Promise<string[]> {
  try {
    const { stdout } = await execFileAsync(
      'git',
      ['-C', root, 'ls-files', '--cached', '--others', '--exclude-standard', '-z'],
      { timeout: 1500, maxBuffer: 8 * 1024 * 1024 },
    );
    const matches: string[] = [];
    for (const entry of stdout.split('\0')) {
      if (!entry) continue;
      if (entry === normalizedQuery || entry.endsWith(suffix)) {
        matches.push(entry);
      }
    }
    return matches;
  } catch {
    return walkRelativeFilesInRoot(root, normalizedQuery, suffix);
  }
}

async function walkRelativeFilesInRoot(root: string, normalizedQuery: string, suffix: string): Promise<string[]> {
  const matches: string[] = [];
  let visited = 0;

  async function walk(dir: string, relDir: string, depth: number): Promise<void> {
    if (depth > MAX_WALK_DEPTH || visited >= MAX_WALK_ENTRIES) return;
    let handle;
    try {
      handle = await opendir(dir);
    } catch {
      return;
    }
    for await (const entry of handle) {
      if (++visited > MAX_WALK_ENTRIES) break;
      if (entry.isSymbolicLink() || isPrivateName(entry.name)) continue;
      const rel = relDir ? `${relDir}/${entry.name}` : entry.name;
      if (entry.isDirectory()) {
        if (SKIP_SEARCH_DIRS.has(entry.name)) continue;
        await walk(join(dir, entry.name), rel, depth + 1);
      } else if (entry.isFile()) {
        if (rel === normalizedQuery || rel.endsWith(suffix)) {
          matches.push(rel);
        }
      }
    }
  }

  await walk(root, '', 0);
  return matches;
}

export async function listSessionDirectory(cwd: string, path: string,
  extraRoots = (process.env.TB_FILE_PREVIEW_ROOTS || '').split(delimiter).filter(Boolean),
  options: SessionFileOptions = {}) {
  const { target, rootPath, fromSafeHome } = await resolveSessionPath(cwd, path, extraRoots, { ...options, forDirectory: true });
  if (!(await stat(target)).isDirectory()) throw new Error('Not a directory');
  const homeReal = fromSafeHome ? await realpath(options.homeDir ?? homedir()).catch(() => undefined) : undefined;
  const entries: { name: string; directory: boolean }[] = [];
  // Do not materialize an unbounded directory just to return its first page.
  for await (const entry of await opendir(target)) {
    if (isPrivateName(entry.name) || entry.name === '.git' || entry.isSymbolicLink() ||
        (!entry.isFile() && !entry.isDirectory())) continue;
    if (fromSafeHome && entry.name.startsWith('.')) {
      const childPath = join(target, entry.name);
      if (!homeReal || !resolveSafeHomeRoot(homeReal, childPath, entry.isDirectory())) continue;
    }
    entries.push({ name: entry.name, directory: entry.isDirectory() });
    if (entries.length > 1000) break;
  }
  entries.sort((a, b) => Number(b.directory) - Number(a.directory) || a.name.localeCompare(b.name));
  return { path: target, rootPath, truncated: entries.length > 1000,
    entries: entries.slice(0, 1000) };
}
