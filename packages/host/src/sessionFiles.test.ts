import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { test } from 'node:test';
import { mkdtemp, mkdir, writeFile, symlink, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { gunzipSync } from 'node:zlib';
import { GitReviewService } from '@termbridge/review';
import { readSessionFile, readSessionRevision, listSessionDirectory, stripFileLocationSuffix, FILE_CHUNK_BYTES, FILE_MAX_BYTES } from './sessionFiles.js';

test('file preview streams exact chunks and rejects changed files, escapes and credentials', async () => {
  const root = await mkdtemp(join(tmpdir(), 'tb-preview-'));
  try {
    const cwd = join(root, 'workspace'); await mkdir(cwd);
    const bytes = Buffer.alloc(FILE_CHUNK_BYTES + 17, 73); const path = join(cwd, '中文 image.png');
    await writeFile(path, bytes);
    const first = await readSessionFile(cwd, { path, offset: 0 }, []);
    const last = await readSessionFile(cwd, { path: '中文 image.png', offset: first.data.length, version: first.version }, []);
    assert.equal(first.eof, false); assert.equal(last.eof, true);
    assert.deepEqual(Buffer.concat([first.data, last.data]), bytes);
    await assert.rejects(readSessionFile(cwd, { path, offset: 1 }, []), /changed/);
    await writeFile(path, 'changed');
    await assert.rejects(readSessionFile(cwd, { path, offset: 0, version: first.version }, []), /changed/);
    await writeFile(join(root, 'outside.txt'), 'outside');
    await symlink(join(root, 'outside.txt'), join(cwd, 'escape.txt'));
    for (const path of ['../outside.txt', 'escape.txt']) await assert.rejects(readSessionFile(cwd, { path, offset: 0 }, []), /outside/);
    await writeFile(join(cwd, '.env'), 'secret');
    await symlink(join(cwd, '.env'), join(cwd, 'innocent.txt'));
    for (const path of ['.env', 'innocent.txt']) await assert.rejects(readSessionFile(cwd, { path, offset: 0 }, []), /Private/);
    await assert.rejects(readSessionFile(cwd, { path: '.', offset: 0 }, []), /regular/);
    await writeFile(join(cwd, 'huge.txt'), Buffer.alloc(FILE_MAX_BYTES + 1));
    await assert.rejects(readSessionFile(cwd, { path: 'huge.txt', offset: 0 }, []), /limit/);
    const hugeChunk = await readSessionFile(cwd, { path: 'huge.txt', offset: 0, download: true }, []);
    assert.equal(hugeChunk.size, FILE_MAX_BYTES + 1);
    assert.equal(hugeChunk.data.length, FILE_CHUNK_BYTES);
    assert.equal(hugeChunk.eof, false);
    const listing = await listSessionDirectory(cwd, '.', []);
    assert.equal(listing.entries.some(entry => entry.name === '.env' || entry.name === 'escape.txt'), false);
    assert.equal(listing.entries.some(entry => entry.name === '中文 image.png'), true);
    await assert.rejects(listSessionDirectory(cwd, '..', []), /outside/);
    await writeFile(join(cwd, 'empty.txt'), '');
    assert.equal((await readSessionFile(cwd, { path: 'empty.txt', offset: 0 }, [])).eof, true);
    assert.equal((await readSessionFile(cwd, { path: '../outside.txt', offset: 0 }, [root])).data.toString(), 'outside');
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('committed versions stream from HEAD, also for deleted files, and restart when HEAD moves', async () => {
  const root = await mkdtemp(join(tmpdir(), 'tb-preview-head-'));
  const git = (...args: string[]) => execFileSync('git', ['-C', cwd, ...args], { stdio: 'ignore' });
  const cwd = join(root, 'repo');
  try {
    await mkdir(join(cwd, 'art'), { recursive: true });
    git('init', '-b', 'main'); git('config', 'user.email', 't@t.local'); git('config', 'user.name', 'T');
    const original = Buffer.alloc(FILE_CHUNK_BYTES + 9, 7); original[0] = 0x89;
    await writeFile(join(cwd, 'art', 'logo.png'), original);
    await writeFile(join(cwd, 'gone.txt'), 'was here\n');
    git('add', '.'); git('commit', '-m', 'base');
    await writeFile(join(cwd, 'art', 'logo.png'), 'replaced');
    await rm(join(cwd, 'gone.txt'));

    const review = new GitReviewService();
    const first = await readSessionRevision(cwd, { path: 'art/logo.png', offset: 0 }, review, []);
    const last = await readSessionRevision(cwd, { path: join(cwd, 'art', 'logo.png'), offset: first.data.length, version: first.version }, review, []);
    assert.equal(first.eof, false); assert.equal(last.eof, true);
    assert.deepEqual(Buffer.concat([first.data, last.data]), original, 'the committed bytes, not the working copy');
    assert.match(first.version, /^HEAD:[0-9a-f]{40,64}$/);
    assert.equal((await readSessionRevision(cwd, { path: 'gone.txt', offset: 0 }, review, [])).data.toString(), 'was here\n');
    await writeFile(join(root, 'outside.txt'), 'x');
    await assert.rejects(readSessionRevision(cwd, { path: '../outside.txt', offset: 0 }, review, []), /not inside a Git repository|outside/);
    await assert.rejects(readSessionRevision(cwd, { path: '.env', offset: 0 }, review, []), /Private/);
    git('commit', '-am', 'moved on');
    await assert.rejects(readSessionRevision(cwd, { path: 'art/logo.png', offset: first.data.length, version: first.version }, review, []), /changed/);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('file preview strips line/range locators and resolves shortened relative paths inside workspace', async () => {
  assert.equal(stripFileLocationSuffix('timeline.css:42'), 'timeline.css');
  assert.equal(stripFileLocationSuffix('timeline.css:42:5-68:12'), 'timeline.css');
  assert.equal(stripFileLocationSuffix('/repo/a.ts:10-20'), '/repo/a.ts');
  assert.equal(stripFileLocationSuffix('design-system/timeline.css#L12-L34'), 'design-system/timeline.css');

  const root = await mkdtemp(join(tmpdir(), 'tb-preview-loc-'));
  try {
    const cwd = join(root, 'workspace');
    await mkdir(join(cwd, 'design-system', 'app', 'features', 'timeline'), { recursive: true });
    await writeFile(join(cwd, 'design-system', 'app', 'features', 'timeline', 'timeline.css'), '.timeline { color: red; }\n');
    await writeFile(join(cwd, '.env'), 'SECRET=1\n');

    const byRange = await readSessionFile(cwd, { path: 'design-system/app/features/timeline/timeline.css:1-10', offset: 0 }, []);
    assert.equal(byRange.name, 'timeline.css');
    assert.equal(byRange.data.toString(), '.timeline { color: red; }\n');

    const byBasename = await readSessionFile(cwd, { path: 'timeline.css:1:4', offset: 0 }, []);
    assert.equal(byBasename.name, 'timeline.css');
    assert.equal(byBasename.data.toString(), '.timeline { color: red; }\n');

    const byShortRel = await readSessionFile(cwd, { path: 'features/timeline/timeline.css#L1-L2', offset: 0 }, []);
    assert.equal(byShortRel.name, 'timeline.css');

    await assert.rejects(readSessionFile(cwd, { path: '.env:1', offset: 0 }, []), /Private/);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('safe home path preview allows explicit non-hidden home files while blocking dotfiles, Library, private files and escapes', async () => {
  const root = await mkdtemp(join(tmpdir(), 'tb-preview-home-'));
  try {
    const home = join(root, 'home');
    const cwd = join(home, 'code', 'app');
    await mkdir(cwd, { recursive: true });
    await mkdir(join(home, 'canvas-private', 'artifacts'), { recursive: true });
    await mkdir(join(home, '.gemini', 'antigravity-cli', 'brain', 'conv-1'), { recursive: true });
    await mkdir(join(home, '.ssh'), { recursive: true });
    await mkdir(join(home, '.config', 'app'), { recursive: true });
    await mkdir(join(home, 'Library', 'Keychains'), { recursive: true });

    const artifact = join(home, 'canvas-private', 'artifacts', 'tdesktop-phase2-qa.png');
    await writeFile(artifact, 'PNGDATA');
    const brainImg = join(home, '.gemini', 'antigravity-cli', 'brain', 'conv-1', 'preview.jpg');
    await writeFile(brainImg, 'JPGDATA');
    await writeFile(join(home, '.gemini', 'oauth_creds.json'), '{}');
    await writeFile(join(home, 'canvas-private', 'secrets.json'), '{}');
    await writeFile(join(home, 'canvas-private', 'dev.key'), 'KEY');
    await writeFile(join(home, '.ssh', 'id_rsa'), 'PRIVATE');
    await writeFile(join(home, '.config', 'app', 'token.json'), '{}');
    await writeFile(join(home, 'Library', 'Keychains', 'login.keychain'), 'KC');
    await writeFile(join(home, 'sibling.txt'), 'sibling');
    await writeFile(join(root, 'etc-like.txt'), 'outside-home');
    await symlink(join(home, 'sibling.txt'), join(cwd, 'escape.txt'));

    const opts = { allowSafeHomePaths: true, homeDir: home };
    const fromTilde = await readSessionFile(cwd, { path: '~/canvas-private/artifacts/tdesktop-phase2-qa.png', offset: 0 }, [], opts);
    assert.equal(fromTilde.name, 'tdesktop-phase2-qa.png');
    assert.equal(fromTilde.data.toString(), 'PNGDATA');

    const fromBrain = await readSessionFile(cwd, { path: '~/.gemini/antigravity-cli/brain/conv-1/preview.jpg', offset: 0 }, [], opts);
    assert.equal(fromBrain.name, 'preview.jpg');
    assert.equal(fromBrain.data.toString(), 'JPGDATA');

    const fromAbs = await readSessionFile(cwd, { path: artifact, offset: 0 }, [], opts);
    assert.equal(fromAbs.data.toString(), 'PNGDATA');

    // Relative traversal and symlink escapes must still be rejected.
    await assert.rejects(readSessionFile(cwd, { path: '../../sibling.txt', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: 'escape.txt', offset: 0 }, [], opts), /outside/);

    // Dotfiles outside allowlisted artifact dirs, Library, private files, and paths outside home must remain blocked.
    await assert.rejects(readSessionFile(cwd, { path: '~/.gemini/oauth_creds.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.ssh/id_rsa', offset: 0 }, [], opts), /Private|outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.config/app/token.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/Library/Keychains/login.keychain', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/canvas-private/secrets.json', offset: 0 }, [], opts), /Private/);
    await assert.rejects(readSessionFile(cwd, { path: '~/canvas-private/dev.key', offset: 0 }, [], opts), /Private/);
    await assert.rejects(readSessionFile(cwd, { path: join(root, 'etc-like.txt'), offset: 0 }, [], opts), /outside/);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('safe home path preview allows agent skills, rules, prompts and root guides while blocking credentials and dot-dir roots', async () => {
  const root = await mkdtemp(join(tmpdir(), 'tb-preview-skills-'));
  try {
    const home = join(root, 'home');
    const cwd = join(home, 'code', 'app');
    await mkdir(cwd, { recursive: true });
    await mkdir(join(home, '.agents', 'skills', 'setup-matt-pocock-skills'), { recursive: true });
    await mkdir(join(home, '.bailian', 'skills', 'bailian-cli'), { recursive: true });
    await mkdir(join(home, '.claude', 'skills', 'custom-skill'), { recursive: true });
    await mkdir(join(home, '.codex', 'skills', '.system', 'skill-creator'), { recursive: true });
    await mkdir(join(home, '.gemini', 'skills', 'anti-ai-design'), { recursive: true });
    await mkdir(join(home, '.gemini', 'antigravity-cli', 'builtin', 'skills', 'tdd'), { recursive: true });
    await mkdir(join(home, '.gemini', 'config', 'plugins', 'agy-fast', 'rules'), { recursive: true });

    await writeFile(join(home, '.agents', 'skills', 'setup-matt-pocock-skills', 'SKILL.md'), '# Setup Matt Pocock');
    await writeFile(join(home, '.agents', 'skills', 'setup-matt-pocock-skills', '.env'), 'SECRET=1');
    await writeFile(join(home, '.agents', '.skill-lock.json'), '{}');
    await writeFile(join(home, '.bailian', 'skills', 'bailian-cli', 'SKILL.md'), '# Bailian CLI');
    await writeFile(join(home, '.bailian', 'config.json'), '{"apiKey":"x"}');
    await symlink(join(home, '.bailian', 'skills', 'bailian-cli'), join(home, '.agents', 'skills', 'bailian-cli'));
    await writeFile(join(home, '.claude', 'skills', 'custom-skill', 'SKILL.md'), '# Claude Skill');
    await writeFile(join(home, '.claude', 'settings.json'), '{}');
    await writeFile(join(home, '.codex', 'skills', '.system', 'skill-creator', 'SKILL.md'), '# Codex System Skill');
    await writeFile(join(home, '.codex', 'AGENTS.md'), '# Codex Global Rules');
    await writeFile(join(home, '.codex', 'auth.json'), '{"token":"secret"}');
    await writeFile(join(home, '.codex', 'config.toml'), 'model = "gpt"');
    await writeFile(join(home, '.gemini', 'skills', 'anti-ai-design', 'SKILL.md'), '# Anti AI Design');
    await writeFile(join(home, '.gemini', 'GEMINI.md'), '# Gemini Global');
    await writeFile(join(home, '.gemini', 'oauth_creds.json'), '{}');
    await writeFile(join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token'), 'tok');
    await writeFile(join(home, '.gemini', 'antigravity-cli', 'builtin', 'skills', 'tdd', 'SKILL.md'), '# Builtin TDD');
    await writeFile(join(home, '.gemini', 'config', 'plugins', 'agy-fast', 'rules', 'AGENTS.md'), '# Plugin Rule');

    const opts = { allowSafeHomePaths: true, homeDir: home };

    const skillDoc = await readSessionFile(cwd, { path: '~/.agents/skills/setup-matt-pocock-skills/SKILL.md', offset: 0 }, [], opts);
    assert.equal(skillDoc.data.toString(), '# Setup Matt Pocock');
    assert.ok(skillDoc.rootPath.endsWith('/.agents/skills'));

    // Symlinked skill inside ~/.agents/skills resolving into ~/.bailian/skills
    const linkedSkill = await readSessionFile(cwd, { path: '~/.agents/skills/bailian-cli/SKILL.md', offset: 0 }, [], opts);
    assert.equal(linkedSkill.data.toString(), '# Bailian CLI');
    assert.ok(linkedSkill.rootPath.endsWith('/.bailian/skills'));

    // Claude, Codex (.system), Gemini, Antigravity builtin & plugin rules, and top-level agent guides
    assert.equal((await readSessionFile(cwd, { path: '~/.claude/skills/custom-skill/SKILL.md', offset: 0 }, [], opts)).data.toString(), '# Claude Skill');
    assert.equal((await readSessionFile(cwd, { path: '~/.codex/skills/.system/skill-creator/SKILL.md', offset: 0 }, [], opts)).data.toString(), '# Codex System Skill');
    assert.equal((await readSessionFile(cwd, { path: '~/.codex/AGENTS.md', offset: 0 }, [], opts)).data.toString(), '# Codex Global Rules');
    assert.equal((await readSessionFile(cwd, { path: '~/.gemini/skills/anti-ai-design/SKILL.md', offset: 0 }, [], opts)).data.toString(), '# Anti AI Design');
    assert.equal((await readSessionFile(cwd, { path: '~/.gemini/GEMINI.md', offset: 0 }, [], opts)).data.toString(), '# Gemini Global');
    assert.equal((await readSessionFile(cwd, { path: '~/.gemini/antigravity-cli/builtin/skills/tdd/SKILL.md', offset: 0 }, [], opts)).data.toString(), '# Builtin TDD');
    assert.equal((await readSessionFile(cwd, { path: '~/.gemini/config/plugins/agy-fast/rules/AGENTS.md', offset: 0 }, [], opts)).data.toString(), '# Plugin Rule');
    // Relative safe-home dot path emitted without leading `~/` (e.g. `.gemini/antigravity-cli/builtin/...`)
    assert.equal((await readSessionFile(cwd, { path: '.gemini/antigravity-cli/builtin/skills/tdd/SKILL.md', offset: 0 }, [], opts)).data.toString(), '# Builtin TDD');
    await assert.rejects(readSessionFile(cwd, { path: '.gemini/oauth_creds.json', offset: 0 }, [], opts), /ENOENT|outside/);

    // Directory listing works inside allowlisted skill roots (and surfaces .system under .codex/skills),
    // while hiding private files and rejecting sensitive root dot-directories and $HOME itself.
    const skillDir = await listSessionDirectory(cwd, skillDoc.rootPath, [], opts);
    assert.equal(skillDir.entries.some(e => e.name === 'setup-matt-pocock-skills' && e.directory), true);
    const skillEntries = await listSessionDirectory(cwd, '~/.agents/skills/setup-matt-pocock-skills', [], opts);
    assert.deepEqual(skillEntries.entries.map(e => e.name), ['SKILL.md']);
    const codexSkills = await listSessionDirectory(cwd, '~/.codex/skills', [], opts);
    assert.equal(codexSkills.entries.some(e => e.name === '.system' && e.directory), true);
    await assert.rejects(listSessionDirectory(cwd, home, [], opts), /outside/);
    await assert.rejects(listSessionDirectory(cwd, '~/.codex', [], opts), /outside/);
    await assert.rejects(listSessionDirectory(cwd, '~/.gemini', [], opts), /outside/);

    // Credentials, configs, tokens, and private files inside agent directories must remain strictly blocked.
    await assert.rejects(readSessionFile(cwd, { path: '~/.agents/skills/setup-matt-pocock-skills/.env', offset: 0 }, [], opts), /Private/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.agents/.skill-lock.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.bailian/config.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.claude/settings.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.codex/auth.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.codex/config.toml', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.gemini/oauth_creds.json', offset: 0 }, [], opts), /outside/);
    await assert.rejects(readSessionFile(cwd, { path: '~/.gemini/antigravity-cli/antigravity-oauth-token', offset: 0 }, [], opts), /outside/);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('readSessionFile supports 512 KiB chunks, lossless gzip compression, and ifNoneMatchVersion revalidation', async () => {
  const root = await mkdtemp(join(tmpdir(), 'termbridge-file-gzip-'));
  try {
    const bigText = Buffer.from('export const demo = "compressible text line";\n'.repeat(8000)); // ~368 KiB
    await writeFile(join(root, 'big.ts'), bigText);
    const randomBin = randomBytes(200 * 1024); // incompressible
    await writeFile(join(root, 'random.bin'), randomBin);

    // 512 KiB chunk + gzip shrinks highly compressible text into a single tiny gzip chunk.
    const gzipped = await readSessionFile(root, {
      path: 'big.ts',
      offset: 0,
      chunkSize: 512 * 1024,
      acceptEncoding: 'gzip',
    });
    assert.equal(gzipped.eof, true);
    assert.equal(gzipped.encoding, 'gzip');
    assert.equal(gzipped.rawLength, bigText.length);
    assert.ok(gzipped.data.length < bigText.length * 0.1, `expected strong gzip compression, got ${gzipped.data.length}/${bigText.length}`);
    assert.deepEqual(gunzipSync(gzipped.data), bigText);

    // Conditional revalidation returns 0 bytes + notModified=true when unchanged.
    const cached = await readSessionFile(root, {
      path: 'big.ts',
      offset: 0,
      ifNoneMatchVersion: gzipped.version,
      acceptEncoding: 'gzip',
    });
    assert.equal(cached.notModified, true);
    assert.equal(cached.eof, true);
    assert.equal(cached.data.length, 0);
    assert.equal(cached.version, gzipped.version);

    // Mismatched ifNoneMatchVersion falls through and delivers fresh chunk 0 immediately.
    const stale = await readSessionFile(root, {
      path: 'big.ts',
      offset: 0,
      ifNoneMatchVersion: 'stale-version',
      chunkSize: 512 * 1024,
      acceptEncoding: 'gzip',
    });
    assert.equal(stale.notModified, undefined);
    assert.equal(stale.encoding, 'gzip');
    assert.deepEqual(gunzipSync(stale.data), bigText);

    // Incompressible binary payloads skip gzip automatically (zero bloat) while still honoring 512 KiB chunks.
    const rawBin = await readSessionFile(root, {
      path: 'random.bin',
      offset: 0,
      chunkSize: 512 * 1024,
      acceptEncoding: 'gzip',
    });
    assert.equal(rawBin.eof, true);
    assert.equal(rawBin.encoding, undefined);
    assert.deepEqual(rawBin.data, randomBin);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('readSessionFile serves bounded resized JPEG previews when previewMaxDimension is requested for large images', async () => {
  const root = await mkdtemp(join(tmpdir(), 'termbridge-file-img-preview-'));
  try {
    const { default: sharp } = await import('sharp');
    // Build a realistic noisy 2400x1600 PNG (> 1 MiB) so preview resizing produces a huge byte reduction.
    const width = 2400;
    const height = 1600;
    const raw = Buffer.alloc(width * height * 3);
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        const idx = (y * width + x) * 3;
        raw[idx] = (x * 7 + y * 3 + ((x ^ y) & 0x3f)) & 0xff;
        raw[idx + 1] = (x * 5 + y * 11) & 0xff;
        raw[idx + 2] = ((x * y) >> 4) & 0xff;
      }
    }
    const pngBytes = await sharp(raw, { raw: { width, height, channels: 3 } }).png({ compressionLevel: 1 }).toBuffer();
    assert.ok(pngBytes.length > 512 * 1024, `expected large PNG fixture, got ${pngBytes.length}`);
    await writeFile(join(root, 'launch-live-late.png'), pngBytes);

    // 1. Preview request shrinks dramatically and returns isPreview=true + originalSize.
    const previewChunk = await readSessionFile(root, {
      path: 'launch-live-late.png',
      offset: 0,
      chunkSize: 256 * 1024,
      previewMaxDimension: 1200,
    });
    assert.equal(previewChunk.isPreview, true);
    assert.equal(previewChunk.originalSize, pngBytes.length);
    assert.ok(previewChunk.size < pngBytes.length * 0.5, `expected preview < 50% of original, got ${previewChunk.size}/${pngBytes.length}`);
    let assembled = previewChunk.data;
    let offset = previewChunk.data.length;
    while (offset < previewChunk.size) {
      const next = await readSessionFile(root, {
        path: 'launch-live-late.png',
        offset,
        version: previewChunk.version,
        chunkSize: 256 * 1024,
        previewMaxDimension: 1200,
      });
      assert.equal(next.isPreview, true);
      assembled = Buffer.concat([assembled, next.data]);
      offset += next.data.length;
    }
    assert.equal(assembled.length, previewChunk.size);
    const meta = await sharp(assembled).metadata();
    assert.equal(meta.format, 'jpeg');
    assert.ok((meta.width ?? 9999) <= 1200 && (meta.height ?? 9999) <= 1200);

    // 2. Conditional revalidation on preview version returns 304 notModified=true + isPreview=true.
    const revalidated = await readSessionFile(root, {
      path: 'launch-live-late.png',
      offset: 0,
      ifNoneMatchVersion: previewChunk.version,
      previewMaxDimension: 1200,
    });
    assert.equal(revalidated.notModified, true);
    assert.equal(revalidated.isPreview, true);
    assert.equal(revalidated.originalSize, pngBytes.length);
    assert.equal(revalidated.data.length, 0);

    // 3. Explicit original request (omitting previewMaxDimension) or download=true returns exact lossless bytes.
    const fullFirst = await readSessionFile(root, {
      path: 'launch-live-late.png',
      offset: 0,
      chunkSize: 512 * 1024,
    });
    assert.equal(fullFirst.isPreview, undefined);
    assert.equal(fullFirst.size, pngBytes.length);
    assert.deepEqual(fullFirst.data, pngBytes.subarray(0, fullFirst.data.length));

    const downloadFirst = await readSessionFile(root, {
      path: 'launch-live-late.png',
      offset: 0,
      chunkSize: 512 * 1024,
      download: true,
      previewMaxDimension: 1200,
    });
    assert.equal(downloadFirst.isPreview, undefined);
    assert.equal(downloadFirst.size, pngBytes.length);
  } finally { await rm(root, { recursive: true, force: true }); }
});
