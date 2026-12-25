import { verifyAppcast } from './verify-appcast.mjs';
import { renderSite } from './render-site.mjs';
import { ensureAliyunOSSBucket, resolveAliyunOSSConfig, uploadArtifactToAliyunOSS } from './aliyun-oss.mjs';
import { readFile, writeFile, mkdir, cp, rm, readdir, mkdtemp, symlink, stat } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { homedir, tmpdir } from 'node:os';

const site = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const repo = resolve(site, '../..');
const dist = join(site, 'dist');
const staging = await mkdtemp(join(site, '.release-'));
const scratch = await mkdtemp(join(tmpdir(), 'termbridge-downloads-'));
const hash = (buffer, algorithm = 'sha256') => createHash(algorithm).update(buffer).digest('hex');
const sizeLabel = bytes => `${(bytes / 1024 / 1024).toFixed(1)} MB`;
const safeVersion = version => { if (!/^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/.test(version)) throw new Error('Invalid artifact version'); return version; };

async function packageAsset(platform, version, extension, bytes, type, extra = {}) {
  const sha256 = hash(bytes);
  const { fileName, ...metadata } = extra;
  const file = fileName || `termbridge-${platform}-${version}-${sha256.slice(0, 12)}.${extension}`;
  if (!/^[A-Za-z0-9._-]+$/.test(file)) throw new Error('Invalid download filename');
  const parts = [];
  for (let offset = 0; offset < bytes.length; offset += 20 * 1024 * 1024) {
    const chunk = bytes.subarray(offset, offset + 20 * 1024 * 1024);
    const part = `${file}${fileName ? `.${sha256.slice(0, 12)}` : ''}.part${parts.length}`;
    await writeFile(join(staging, 'downloads', part), chunk);
    parts.push({ file: part, size: chunk.length, sha256: hash(chunk) });
  }
  return { version, file, url: `/download/${file}${fileName ? `?v=${sha256.slice(0, 12)}` : ''}`, size: bytes.length, sha256, type, parts, ...metadata };
}

function retainSingleReleaseItem(feedXML, targetBuild) {
  const items = [...feedXML.matchAll(/<item>[\s\S]*?<\/item>/g)];
  const current = items.find(match => match[0].includes(`<sparkle:version>${targetBuild}</sparkle:version>`));
  if (!current) throw new Error(`Generated appcast missing build ${targetBuild}`);
  if (items.length === 1) return feedXML;
  let kept = false;
  return feedXML.replace(/[ \t]*<item>[\s\S]*?<\/item>\s*/g, match => {
    if (!kept && match.includes(`<sparkle:version>${targetBuild}</sparkle:version>`)) {
      kept = true;
      return match;
    }
    return '';
  });
}

async function listCachedArchives(archiveDir, currentFile, maxCount) {
  if (maxCount <= 0) return [];
  try {
    const entries = await readdir(archiveDir);
    const candidates = [];
    for (const name of entries) {
      if (name === currentFile) continue;
      if (!/^TermBridge-\d+\.\d+\.\d+-macOS-AppleSilicon\.zip$/.test(name)) continue;
      const fullPath = join(archiveDir, name);
      const info = await stat(fullPath);
      if (info.isFile() && info.size > 0) candidates.push({ name, fullPath, mtimeMs: info.mtimeMs });
    }
    candidates.sort((a, b) => b.mtimeMs - a.mtimeMs);
    return candidates.slice(0, maxCount);
  } catch {
    return [];
  }
}

async function saveArchiveToCache(archiveDir, sourceZip, fileName, maxRetained) {
  await mkdir(archiveDir, { recursive: true, mode: 0o700 });
  await cp(sourceZip, join(archiveDir, fileName));
  const entries = await readdir(archiveDir);
  const archives = [];
  for (const name of entries) {
    if (!/^TermBridge-\d+\.\d+\.\d+-macOS-AppleSilicon\.zip$/.test(name)) continue;
    const fullPath = join(archiveDir, name);
    const info = await stat(fullPath);
    if (info.isFile()) archives.push({ name, fullPath, mtimeMs: info.mtimeMs });
  }
  archives.sort((a, b) => b.mtimeMs - a.mtimeMs);
  for (const stale of archives.slice(maxRetained)) {
    await rm(stale.fullPath, { force: true });
  }
}

try {
  await cp(join(site, 'public'), staging, { recursive: true });
  await mkdir(join(staging, 'downloads'));
  const ossConfig = resolveAliyunOSSConfig();
  if (ossConfig) {
    const bucketState = ensureAliyunOSSBucket(ossConfig);
    console.error(`[aliyun-oss] bucket oss://${ossConfig.bucket} (${ossConfig.region}) ${bucketState.created ? 'created (private)' : 'ready (private)'}`);
  }

  const requestedCLI = process.env.TB_CLI_VERSION ? safeVersion(process.env.TB_CLI_VERSION) : 'latest';
  const npmResponse = await fetch(`https://registry.npmjs.org/agent-termbridge/${requestedCLI}`);
  if (!npmResponse.ok) throw new Error(`npm metadata: ${npmResponse.status}`);
  const npm = await npmResponse.json();
  const cliVersion = safeVersion(npm.version);
  if (requestedCLI !== 'latest' && cliVersion !== requestedCLI) throw new Error('Unexpected npm version');
  const cliUrl = `https://registry.npmjs.org/agent-termbridge/-/agent-termbridge-${cliVersion}.tgz`;
  if (npm.name !== 'agent-termbridge' || npm.version !== cliVersion || npm.dist.tarball !== cliUrl) throw new Error('Unexpected npm artifact');
  const cliResponse = await fetch(cliUrl);
  if (!cliResponse.ok) throw new Error(`npm tarball: ${cliResponse.status}`);
  const cliBytes = Buffer.from(await cliResponse.arrayBuffer());
  const integrity = `sha512-${createHash('sha512').update(cliBytes).digest('base64')}`;
  if (npm.dist.integrity !== integrity) throw new Error('npm integrity mismatch');
  const cli = { version: cliVersion, file: `agent-termbridge-${cliVersion}.tgz`, url: cliUrl, size: cliBytes.length, sha256: hash(cliBytes), integrity };

  const apkPath = resolve(process.env.TB_ANDROID_APK || join(repo, 'android/app/build/outputs/apk/debug/app-debug.apk'));
  // Snapshot the build output before inspecting it; another agent may be rebuilding Android.
  const apk = await readFile(apkPath);
  const snapshot = join(scratch, 'android.apk');
  await writeFile(snapshot, apk);
  const sdk = process.env.ANDROID_HOME || process.env.ANDROID_SDK_ROOT || join(homedir(), 'Library/Android/sdk');
  const buildTools = (await readdir(join(sdk, 'build-tools'))).filter(v => /^\d+\.\d+\.\d+$/.test(v)).sort((a, b) => a.localeCompare(b, undefined, { numeric: true })).at(-1);
  const badging = execFileSync(join(sdk, 'build-tools', buildTools, 'aapt'), ['dump', 'badging', snapshot], { encoding: 'utf8' });
  const info = badging.match(/^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'/m);
  if (!info || info[1] !== 'com.termbridge.android') throw new Error('Unexpected Android package');
  execFileSync(join(sdk, 'build-tools', buildTools, 'apksigner'), ['verify', snapshot], { stdio: 'pipe' });
  const android = await packageAsset('android', safeVersion(info[3]), 'apk', apk, 'application/vnd.android.package-archive', { channel: 'debug', versionCode: Number(info[2]), minSdk: Number(badging.match(/^sdkVersion:'(\d+)'/m)?.[1]) });
  if (android.minSdk !== 24 || !badging.includes('application-debuggable')) throw new Error('Update page requirements/channel to match this APK');
  // Aliyun OSS rejects public `.apk` downloads over default `*.oss-*.aliyuncs.com`
  // endpoints (`400 ApkDownloadForbidden: please use CNAME instead`), so Android APKs
  // stay served directly from Cloudflare Pages unless a CNAME mirror is configured.

  const app = resolve(process.env.TB_MACOS_APP || join(repo, 'macos/TermBridgeControlCenter/dist/TermBridge.app'));
  const appSnapshot = join(scratch, 'TermBridge.app');
  execFileSync('/usr/bin/ditto', [app, appSnapshot]);
  execFileSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', appSnapshot], { stdio: 'pipe' });
  const plist = JSON.parse(execFileSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', join(appSnapshot, 'Contents/Info.plist')], { encoding: 'utf8' }));
  const arch = execFileSync('/usr/bin/lipo', ['-archs', join(appSnapshot, 'Contents/MacOS', plist.CFBundleExecutable)], { encoding: 'utf8' }).trim();
  if (plist.CFBundleIdentifier !== 'dev.termbridge.controlcenter' || arch !== 'arm64' || plist.LSMinimumSystemVersion !== '13.0') throw new Error('Update Mac page requirements for this artifact');
  if (plist.CFBundleName !== 'TermBridge' || plist.CFBundleDisplayName !== 'TermBridge' || plist.CFBundleIconFile !== 'AppIcon.icns') throw new Error('Mac bundle branding is incomplete');
  const icon = await readFile(join(appSnapshot, 'Contents/Resources/AppIcon.icns'));
  if (icon.subarray(0, 4).toString() !== 'icns') throw new Error('Missing Mac app icon');
  const macFormat = process.env.TB_MACOS_FORMAT || 'dmg';
  if (!['dmg', 'zip'].includes(macFormat)) throw new Error('TB_MACOS_FORMAT must be dmg or zip');
  let notarized = false;
  let macArtifact;
  if (macFormat === 'zip') {
    // Xcode cloud signing keeps the private key at Apple. Distribute its exported,
    // stapled app directly; ZIP containers themselves do not carry code signatures.
    execFileSync('/usr/bin/xcrun', ['stapler', 'validate', appSnapshot], { stdio: 'pipe' });
    execFileSync('/usr/sbin/spctl', ['--assess', '--type', 'execute', appSnapshot], { stdio: 'pipe' });
    macArtifact = join(scratch, 'TermBridge.zip');
    execFileSync('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', appSnapshot, macArtifact]);
    notarized = true;
  } else {
    const diskRoot = join(scratch, 'disk');
    await mkdir(diskRoot);
    execFileSync('/usr/bin/ditto', [appSnapshot, join(diskRoot, 'TermBridge.app')]);
    await symlink('/Applications', join(diskRoot, 'Applications'));
    await writeFile(join(diskRoot, '.VolumeIcon.icns'), icon);
    const dmg = join(scratch, 'TermBridge.dmg');
    const writableDisk = join(scratch, 'writable.dmg');
    const mountPoint = join(scratch, 'mounted');
    execFileSync('/usr/bin/hdiutil', ['create', '-volname', 'TermBridge', '-srcfolder', diskRoot, '-fs', 'HFS+', '-format', 'UDRW', writableDisk], { stdio: 'pipe' });
    execFileSync('/usr/bin/hdiutil', ['attach', '-nobrowse', '-mountpoint', mountPoint, writableDisk], { stdio: 'pipe' });
    try {
      execFileSync('/usr/bin/xcrun', ['SetFile', '-a', 'C', mountPoint]);
    } finally {
      execFileSync('/usr/bin/hdiutil', ['detach', mountPoint], { stdio: 'pipe' });
    }
    execFileSync('/usr/bin/hdiutil', ['convert', writableDisk, '-format', 'UDZO', '-o', dmg], { stdio: 'pipe' });
    if (process.env.TB_MACOS_NOTARY_PROFILE) {
      const identity = process.env.TB_MACOS_SIGN_IDENTITY;
      if (!identity?.startsWith('Developer ID Application: ')) throw new Error('Developer ID Application identity is required for notarized downloads');
      execFileSync('/usr/bin/xcrun', ['stapler', 'validate', appSnapshot], { stdio: 'pipe' });
      execFileSync('/usr/sbin/spctl', ['--assess', '--type', 'execute', appSnapshot], { stdio: 'pipe' });
      const keychainArgs = process.env.TB_MACOS_SIGNING_KEYCHAIN ? ['--keychain', process.env.TB_MACOS_SIGNING_KEYCHAIN] : [];
      execFileSync('/usr/bin/codesign', ['--force', '--timestamp', '--sign', identity, ...keychainArgs, dmg], { stdio: 'pipe' });
      execFileSync(join(repo, 'macos/TermBridgeControlCenter/scripts/notarize-artifact.sh'), [dmg], { stdio: 'inherit' });
      notarized = true;
    }
    macArtifact = dmg;
  }

  const macVersion = safeVersion(plist.CFBundleShortVersionString);
  const macBytes = await readFile(macArtifact);
  const macos = await packageAsset(
    'macos-arm64',
    macVersion,
    macFormat,
    macBytes,
    macFormat === 'zip' ? 'application/zip' : 'application/x-apple-diskimage',
    {
      fileName: `TermBridge-${macVersion}-macOS-AppleSilicon.${macFormat}`,
      channel: notarized ? 'release' : 'preview',
      format: macFormat,
      arch,
      minOS: plist.LSMinimumSystemVersion,
      notarized,
    },
  );
  if (ossConfig) {
    macos.mirrors = { oss: await uploadArtifactToAliyunOSS(ossConfig, macArtifact, macos) };
  }

  if (plist.SUFeedURL) {
    if (!notarized || macFormat !== 'zip') throw new Error('App updates require a notarized ZIP release');
    if (plist.SUFeedURL !== 'https://termbridge-a0k.pages.dev/appcast.xml' || !plist.SUPublicEDKey) throw new Error('Unexpected update feed or missing signing key');

    const maxDeltas = Number(process.env.TB_SPARKLE_MAX_DELTAS ?? 5);
    const archiveDir = resolve(process.env.TB_SPARKLE_ARCHIVE_DIR || join(homedir(), '.termbridge/macos-release/archive-cache'));
    const priorArchives = await listCachedArchives(archiveDir, macos.file, maxDeltas);

    const updates = join(scratch, 'updates');
    await mkdir(updates);
    for (const prior of priorArchives) {
      await cp(prior.fullPath, join(updates, prior.name));
    }
    await cp(macArtifact, join(updates, macos.file));
    await cp(join(repo, 'macos/TermBridgeControlCenter/Resources/ReleaseNotes.md'), join(updates, macos.file.replace(/\.zip$/, '.md')));

    const sparkleBin = process.env.TB_SPARKLE_BIN || join(repo, 'macos/TermBridgeControlCenter/.build/artifacts/sparkle/Sparkle/bin');
    let signingArgs = ['--account', 'dev.termbridge.controlcenter'];
    if (process.env.TB_SPARKLE_KEY_FILE) {
      const keyFile = resolve(process.env.TB_SPARKLE_KEY_FILE);
      const keyInfo = await stat(keyFile);
      if (!keyInfo.isFile() || keyInfo.uid !== process.getuid() || (keyInfo.mode & 0o077) !== 0) {
        throw new Error('Sparkle key file must be owned by this user and mode 0600');
      }
      signingArgs = ['--ed-key-file', keyFile];
    }

    execFileSync(join(sparkleBin, 'generate_appcast'), [
      ...signingArgs,
      '--download-url-prefix', 'https://termbridge-a0k.pages.dev/download/',
      '--link', 'https://termbridge-a0k.pages.dev/',
      '--embed-release-notes',
      '--maximum-deltas', String(maxDeltas),
      updates,
    ], { stdio: 'pipe' });

    const appcastPath = join(updates, 'appcast.xml');
    let feed = retainSingleReleaseItem(await readFile(appcastPath, 'utf8'), plist.CFBundleVersion);

    // Content-address the main archive URL so a repeated marketing version with a
    // higher build number cannot fetch an older CDN-cached archive.
    const plainURL = `https://termbridge-a0k.pages.dev/download/${macos.file}`;
    if (!feed.includes(`url="${plainURL}"`)) throw new Error('Generated appcast has an unexpected download URL');
    feed = feed.replace(`url="${plainURL}"`, `url="https://termbridge-a0k.pages.dev${macos.url}"`);

    // Package and content-address any Sparkle binary deltas referenced by this release.
    // Strip <description> first so release notes mentioning `<sparkle:deltas>` cannot interfere.
    const feedWithoutDescription = feed.replace(/<description\b[^>]*>[\s\S]*?<\/description>/g, '');
    const deltasBlock = feedWithoutDescription.match(/<sparkle:deltas>([\s\S]*?)<\/sparkle:deltas>/);
    const packagedDeltas = [];
    const deltaBuffers = {};
    if (deltasBlock) {
      for (const match of deltasBlock[1].matchAll(/<enclosure\s+([^>]+)>/g)) {
        const attrs = Object.fromEntries([...match[1].matchAll(/([\w:]+)="([^"]*)"/g)].map(m => [m[1], m[2]]));
        const deltaUrl = attrs.url;
        const deltaFrom = attrs['sparkle:deltaFrom'];
        const prefix = 'https://termbridge-a0k.pages.dev/download/';
        if (!deltaUrl?.startsWith(prefix) || !deltaFrom) continue;
        const deltaFile = decodeURIComponent(deltaUrl.slice(prefix.length));
        const deltaLocalPath = join(updates, deltaFile);
        const deltaBytes = await readFile(deltaLocalPath);
        const deltaAsset = await packageAsset(
          'macos-delta',
          macVersion,
          'delta',
          deltaBytes,
          'application/octet-stream',
          { fileName: deltaFile, deltaFrom, targetBuild: plist.CFBundleVersion },
        );
        if (ossConfig) {
          deltaAsset.mirrors = { oss: await uploadArtifactToAliyunOSS(ossConfig, deltaLocalPath, deltaAsset) };
        }
        packagedDeltas.push(deltaAsset);
        deltaBuffers[deltaFile] = deltaBytes;
        feed = feed.replace(`url="${deltaUrl}"`, `url="https://termbridge-a0k.pages.dev${deltaAsset.url}"`);
      }
    }

    await writeFile(appcastPath, feed);
    execFileSync(join(sparkleBin, 'sign_update'), [...signingArgs, appcastPath], { stdio: 'pipe' });
    await cp(appcastPath, join(staging, 'appcast.xml'));

    macos.build = plist.CFBundleVersion;
    macos.updateFeed = plist.SUFeedURL;
    macos.updatePublicKey = plist.SUPublicEDKey;
    if (packagedDeltas.length > 0) {
      macos.deltas = packagedDeltas;
    }

    verifyAppcast(await readFile(join(staging, 'appcast.xml')), macBytes, macos, plist.SUPublicEDKey, deltaBuffers);
    if (maxDeltas > 0 && process.env.TB_SPARKLE_SKIP_CACHE_SAVE !== '1') {
      await saveArchiveToCache(archiveDir, macArtifact, macos.file, maxDeltas + 1);
    }
  }

  // Windows is optional: the site keeps its previous state unless an installer is
  // supplied, so a release without a fresh Windows build cannot silently ship a
  // stale one under a new version number.
  let windows = { available: false };
  if (process.env.TB_WINDOWS_SETUP) {
    const setupPath = resolve(process.env.TB_WINDOWS_SETUP);
    const setupBytes = await readFile(setupPath);
    const named = setupPath.match(/TermBridge-Setup-(\d+\.\d+\.\d+)-x64\.exe$/);
    if (!named) throw new Error('Windows installer must be named TermBridge-Setup-<version>-x64.exe');
    if (setupBytes.subarray(0, 2).toString('latin1') !== 'MZ') throw new Error('Windows installer is not a PE image');
    const winVersion = safeVersion(named[1]);
    const bundledCLI = process.env.TB_WINDOWS_CLI_VERSION ? safeVersion(process.env.TB_WINDOWS_CLI_VERSION) : undefined;
    windows = await packageAsset(
      'windows-x64',
      winVersion,
      'exe',
      setupBytes,
      'application/vnd.microsoft.portable-executable',
      {
        fileName: `TermBridge-Setup-${winVersion}-x64.exe`,
        channel: 'preview',
        arch: 'x64',
        installScope: 'user',
        ...(bundledCLI ? { bundledCLI } : {}),
      },
    );
    if (ossConfig) {
      windows.mirrors = { oss: await uploadArtifactToAliyunOSS(ossConfig, setupPath, windows) };
    }
  }

  const manifest = { schema: 1, builtAt: new Date().toISOString(), cli, android, macos, windows, ios: { available: false } };
  await writeFile(join(staging, 'downloads/manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
  const checksumTargets = [cli, android, macos, ...(macos.deltas ?? []), ...(windows.file ? [windows] : [])];
  await writeFile(join(staging, 'downloads/checksums.txt'), checksumTargets.map(a => `${a.sha256}  ${a.file}`).join('\n') + '\n');
  await renderSite(staging, manifest);
  // Functions run for downloads and signed private iOS OTA links; the landing page stays static.
  await writeFile(join(staging, '_routes.json'), JSON.stringify({ version: 1, include: ['/download/*', '/ota/*'], exclude: [] }));
  await rm(dist, { recursive: true, force: true });
  await cp(staging, dist, { recursive: true });
  console.log(JSON.stringify({
    cli: cli.version,
    android: { version: android.version, size: sizeLabel(android.size), parts: android.parts.length, ossMirror: Boolean(android.mirrors?.oss) },
    macos: {
      version: macos.version,
      size: sizeLabel(macos.size),
      arch,
      deltas: (macos.deltas ?? []).map(d => ({ from: d.deltaFrom, file: d.file, size: sizeLabel(d.size) })),
      ossMirror: Boolean(macos.mirrors?.oss),
    },
    windows: windows.file ? { version: windows.version, size: sizeLabel(windows.size), parts: windows.parts.length } : 'not supplied',
  }, null, 2));
} finally {
  await rm(staging, { recursive: true, force: true });
  await rm(scratch, { recursive: true, force: true });
}
