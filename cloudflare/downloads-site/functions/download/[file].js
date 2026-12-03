// Serve only artifacts in the public release manifest, streaming Pages-sized parts
// with RFC 9110 byte-range resume (206 Partial Content) and optional CN/APAC mirror 302 routing
// (including dynamic 15-minute Aliyun OSS V4 presigned URLs for private buckets).

import { signAliyunOSSV4Url } from './oss-v4.js';

const DEFAULT_CN_MIRROR_COUNTRIES = new Set(['CN', 'HK', 'MO', 'TW', 'SG']);
const PRESIGN_EXPIRES_SECONDS = 900;

function assetUrl(request, file) {
  return new URL(`/downloads/${encodeURIComponent(file)}`, request.url);
}

export function parseByteRange(header, totalSize) {
  if (!header || !header.startsWith('bytes=')) return { kind: 'none' };
  const spec = header.slice('bytes='.length).trim();
  // Multi-range requests fall back to full 200 per RFC 9110; updaters/browsers use single ranges.
  if (!spec || spec.includes(',')) return { kind: 'none' };
  const match = /^(\d*)-(\d*)$/.exec(spec);
  if (!match) return { kind: 'none' };
  const [, rawStart, rawEnd] = match;
  if (rawStart === '' && rawEnd === '') return { kind: 'invalid' };
  if (totalSize <= 0) return { kind: 'unsatisfiable' };

  let start;
  let end;
  if (rawStart === '') {
    const suffix = Number(rawEnd);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return { kind: 'unsatisfiable' };
    start = Math.max(0, totalSize - suffix);
    end = totalSize - 1;
  } else {
    start = Number(rawStart);
    end = rawEnd === '' ? totalSize - 1 : Number(rawEnd);
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || start >= totalSize) {
      return { kind: 'unsatisfiable' };
    }
    end = Math.min(end, totalSize - 1);
  }
  return { kind: 'range', start, end, length: end - start + 1 };
}

function shouldHonorRange(request, etag) {
  const ifRange = request.headers.get('If-Range');
  if (!ifRange) return true;
  return ifRange.trim() === etag;
}

function isMirrorCountry(request, artifact) {
  const reqUrl = new URL(request.url);
  const forcedOrigin = reqUrl.searchParams.get('origin');
  if (forcedOrigin === 'pages') return false;
  if (forcedOrigin === 'oss') return true;
  const country = String(request.cf?.country || '').toUpperCase();
  if (!country) return false;
  const allowed = Array.isArray(artifact.mirrorCountries) && artifact.mirrorCountries.length > 0
    ? new Set(artifact.mirrorCountries.map(c => String(c).toUpperCase()))
    : DEFAULT_CN_MIRROR_COUNTRIES;
  return allowed.has(country);
}

function isAndroidApkArtifact(artifact) {
  return artifact?.type === 'application/vnd.android.package-archive' || /\.apk$/i.test(artifact?.file || '');
}

function isLegacyNonRedirectAndroidUpdater(request, artifact) {
  if (!isAndroidApkArtifact(artifact)) return false;
  const ua = request.headers.get('User-Agent') || '';
  if (!/^okhttp\//i.test(ua)) return false;
  return request.headers.get('X-TermBridge-Accept-Mirror') !== '1';
}

function isDefaultAliyunOssHost(urlString) {
  try {
    const host = new URL(urlString).hostname.toLowerCase();
    return /^[a-z0-9-]+\.oss-[a-z0-9-]+\.aliyuncs\.com$/.test(host);
  } catch {
    return false;
  }
}

async function resolveMirrorRedirect(request, env, artifact) {
  if (!isMirrorCountry(request, artifact)) return null;
  if (isLegacyNonRedirectAndroidUpdater(request, artifact)) return null;

  const isApk = isAndroidApkArtifact(artifact);

  // Option 2 (preferred): Private Aliyun OSS bucket with dynamic 15-minute V4 presigned GET/HEAD URL.
  // Aliyun OSS blocks `.apk` distribution over default `*.oss-*.aliyuncs.com` endpoints
  // (`400 ApkDownloadForbidden: please use CNAME instead`), so APKs stay on Cloudflare Pages
  // unless an explicit non-default CNAME HTTPS mirror is provided.
  const oss = artifact?.mirrors?.oss;
  if (
    !isApk &&
    oss &&
    typeof oss.bucket === 'string' &&
    typeof oss.region === 'string' &&
    typeof oss.key === 'string' &&
    typeof env?.TB_OSS_ACCESS_KEY_ID === 'string' &&
    env.TB_OSS_ACCESS_KEY_ID.length > 0 &&
    typeof env?.TB_OSS_ACCESS_KEY_SECRET === 'string' &&
    env.TB_OSS_ACCESS_KEY_SECRET.length > 0
  ) {
    return signAliyunOSSV4Url({
      method: request.method,
      bucket: oss.bucket,
      region: oss.region,
      key: oss.key,
      accessKeyId: env.TB_OSS_ACCESS_KEY_ID,
      accessKeySecret: env.TB_OSS_ACCESS_KEY_SECRET,
      expiresSeconds: PRESIGN_EXPIRES_SECONDS,
    });
  }

  // Option 1 fallback: static public HTTPS mirror URL if configured (custom CNAME for APKs).
  const mirrorUrl = artifact?.mirrors?.cn;
  if (typeof mirrorUrl === 'string' && mirrorUrl.startsWith('https://')) {
    if (isApk && isDefaultAliyunOssHost(mirrorUrl)) return null;
    return mirrorUrl;
  }
  return null;
}

function listArtifacts(manifest) {
  const items = [manifest.android, manifest.macos, manifest.windows];
  if (Array.isArray(manifest.macos?.deltas)) items.push(...manifest.macos.deltas);
  return items.filter(Boolean);
}

/**
 * Slices an upstream ReadableStream to [skip, skip + take) when the backing asset store
 * returned HTTP 200 instead of honoring an upstream Range request.
 */
async function pipeSlicedStream(readable, writable, skip, take) {
  const reader = readable.getReader();
  const writer = writable.getWriter();
  let remainingSkip = skip;
  let remainingTake = take;
  try {
    while (remainingTake > 0) {
      const { value, done } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      let slice = value;
      if (remainingSkip > 0) {
        if (slice.byteLength <= remainingSkip) {
          remainingSkip -= slice.byteLength;
          continue;
        }
        slice = slice.subarray(remainingSkip);
        remainingSkip = 0;
      }
      if (slice.byteLength > remainingTake) {
        slice = slice.subarray(0, remainingTake);
      }
      await writer.write(slice);
      remainingTake -= slice.byteLength;
    }
    if (remainingTake > 0) {
      throw new Error('Upstream part truncated before requested range completed');
    }
  } finally {
    writer.releaseLock();
    await reader.cancel().catch(() => {});
  }
}

async function streamParts(request, env, artifact, writable, range = null) {
  const rangeStart = range ? range.start : 0;
  const rangeEnd = range ? range.end : artifact.size - 1;
  try {
    let partOffset = 0;
    for (const part of artifact.parts) {
      const partStart = partOffset;
      const partEnd = partOffset + part.size - 1;
      partOffset += part.size;

      if (partEnd < rangeStart) continue;
      if (partStart > rangeEnd) break;

      const localStart = Math.max(0, rangeStart - partStart);
      const localEnd = Math.min(part.size - 1, rangeEnd - partStart);
      const expectedLen = localEnd - localStart + 1;
      const fullPart = localStart === 0 && localEnd === part.size - 1;

      const partReq = fullPart
        ? assetUrl(request, part.file)
        : new Request(assetUrl(request, part.file), {
            headers: { Range: `bytes=${localStart}-${localEnd}` },
          });

      const chunk = await env.ASSETS.fetch(partReq);
      if ((!chunk.ok && chunk.status !== 206) || !chunk.body) {
        await chunk.body?.cancel();
        throw new Error('Artifact part unavailable');
      }

      if (fullPart || chunk.status === 206) {
        await chunk.body.pipeTo(writable, { preventClose: true });
      } else {
        await pipeSlicedStream(chunk.body, writable, localStart, expectedLen);
      }
    }
    const writer = writable.getWriter();
    try { await writer.close(); } finally { writer.releaseLock(); }
  } catch (error) {
    await writable.abort(error).catch(() => {});
    throw error;
  }
}

export async function onRequest(context) {
  const { request, env, params } = context;
  if (!['GET', 'HEAD'].includes(request.method)) {
    return new Response('Method not allowed', { status: 405, headers: { Allow: 'GET, HEAD' } });
  }
  try {
    const response = await env.ASSETS.fetch(assetUrl(request, 'manifest.json'));
    if (!response.ok) throw new Error('Release manifest unavailable');
    const manifest = await response.json();
    const artifact = listArtifacts(manifest).find(item => item?.file === String(params.file));
    if (!artifact) return new Response('Not found', { status: 404 });

    // China / APAC geo-redirect to private Aliyun OSS (dynamic 15-min V4 presigned URL) or HTTPS mirror.
    // Sparkle still enforces Ed25519 signature verification against its pinned public key.
    const mirrorUrl = await resolveMirrorRedirect(request, env, artifact);
    if (mirrorUrl) {
      return new Response(null, {
        status: 302,
        headers: {
          Location: mirrorUrl,
          'Cache-Control': 'private, no-store',
          Vary: 'CF-IPCountry',
          'X-Content-Type-Options': 'nosniff',
        },
      });
    }

    const etag = `"${artifact.sha256}"`;
    const baseHeaders = {
      'Content-Type': artifact.type,
      'Content-Disposition': `attachment; filename="${artifact.file}"`,
      'Accept-Ranges': 'bytes',
      'Cache-Control': 'public, max-age=3600',
      ETag: etag,
      'X-Content-Type-Options': 'nosniff',
    };

    if (request.method === 'HEAD') {
      return new Response(null, { headers: { ...baseHeaders, 'Content-Length': String(artifact.size) } });
    }
    if (request.headers.get('If-None-Match') === etag) {
      return new Response(null, { status: 304, headers: baseHeaders });
    }

    const rangeHeader = request.headers.get('Range');
    const parsedRange = rangeHeader && shouldHonorRange(request, etag)
      ? parseByteRange(rangeHeader, artifact.size)
      : { kind: 'none' };

    if (parsedRange.kind === 'unsatisfiable' || parsedRange.kind === 'invalid') {
      return new Response('Range Not Satisfiable', {
        status: 416,
        headers: {
          'Content-Range': `bytes */${artifact.size}`,
          'Accept-Ranges': 'bytes',
          'Cache-Control': 'no-store',
        },
      });
    }

    const activeRange = parsedRange.kind === 'range' ? parsedRange : null;
    const responseLength = activeRange ? activeRange.length : artifact.size;
    const headers = activeRange
      ? {
          ...baseHeaders,
          'Content-Length': String(activeRange.length),
          'Content-Range': `bytes ${activeRange.start}-${activeRange.end}/${artifact.size}`,
        }
      : {
          ...baseHeaders,
          'Content-Length': String(artifact.size),
        };

    const { readable, writable } = new FixedLengthStream(responseLength);
    context.waitUntil(streamParts(request, env, artifact, writable, activeRange).catch(error => {
      console.error('Artifact download failed', artifact.file, error.message);
    }));
    return new Response(readable, { status: activeRange ? 206 : 200, headers });
  } catch {
    return new Response('Download temporarily unavailable', { status: 503, headers: { 'Cache-Control': 'no-store' } });
  }
}
