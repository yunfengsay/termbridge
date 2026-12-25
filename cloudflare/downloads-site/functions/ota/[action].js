// Private Ad-Hoc iOS OTA gateway backed by a private Cloudflare R2 bucket (`env.TB_OTA_BUCKET`).
// Every request (/ota/install, /ota/manifest, /ota/ipa) requires an unexpired
// HMAC-SHA256 signature computed with `env.TB_OTA_SIGNING_SECRET`.
// `/ota/ipa` natively supports `HEAD`, `GET`, and HTTP byte `Range` (206 Partial Content)
// so Apple's `itunesstored` installs reliably over 5G from anywhere without LAN or TestFlight wait.

const MAX_TTL_SECONDS = 30 * 24 * 3600;
const SAFE_OTA_KEY = /^(?:releases\/)?ota\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\.ipa$/;
const SAFE_BUNDLE_ID = /^[A-Za-z0-9][A-Za-z0-9.-]{1,127}$/;
const SAFE_VERSION = /^[0-9A-Za-z._-]{1,32}$/;
const HEX_64 = /^[a-f0-9]{64}$/;

const encoder = new TextEncoder();

function toHex(buffer) {
  const bytes = new Uint8Array(buffer);
  let out = '';
  for (let i = 0; i < bytes.length; i++) out += bytes[i].toString(16).padStart(2, '0');
  return out;
}

function timingSafeEqualHex(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function decodeBase64Url(input) {
  if (typeof input !== 'string' || !/^[A-Za-z0-9_-]{8,4096}$/.test(input)) return null;
  const padded = input.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (input.length % 4)) % 4);
  try {
    const bin = atob(padded);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new TextDecoder().decode(bytes);
  } catch {
    return null;
  }
}

export async function signOtaPayload(secret, encodedPayload) {
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  return toHex(await crypto.subtle.sign('HMAC', key, encoder.encode(encodedPayload)));
}

function escapeXml(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&apos;');
}

function formatSize(bytes) {
  if (typeof bytes !== 'number' || !Number.isFinite(bytes) || bytes <= 0) return '';
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${Math.max(1, Math.round(bytes / 1024))} KB`;
}

function validatePayload(raw, nowSec) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const k = typeof raw.k === 'string' ? raw.k : '';
  const id = typeof raw.id === 'string' ? raw.id : '';
  const v = typeof raw.v === 'string' ? raw.v : '';
  const b = typeof raw.b === 'string' ? raw.b : '';
  const t = typeof raw.t === 'string' ? raw.t.replace(/[\u0000-\u001f\u007f]+/g, ' ').trim().slice(0, 80) : '';
  const exp = typeof raw.exp === 'number' && Number.isFinite(raw.exp) ? Math.floor(raw.exp) : 0;
  const sz = typeof raw.sz === 'number' && Number.isFinite(raw.sz) && raw.sz > 0 ? Math.floor(raw.sz) : 0;
  const notes = typeof raw.notes === 'string' ? raw.notes.replace(/[\u0000-\u001f\u007f]+/g, ' ').trim().slice(0, 300) : '';

  if (
    !SAFE_OTA_KEY.test(k)
    || k.includes('..')
    || k.split('/').some((seg) => seg === '.' || seg === '..')
    || !SAFE_BUNDLE_ID.test(id)
    || !SAFE_VERSION.test(v)
    || !SAFE_VERSION.test(b)
    || !t
  ) {
    return null;
  }
  if (exp <= nowSec || exp - nowSec > MAX_TTL_SECONDS) return null;
  return { k, id, v, b, t, exp, sz, notes };
}

function parseSingleRange(header, totalSize) {
  if (!header || !header.startsWith('bytes=')) return null;
  const spec = header.slice('bytes='.length).trim();
  if (!spec || spec.includes(',')) return null;
  const match = /^(\d*)-(\d*)$/.exec(spec);
  if (!match) return { invalid: true };
  const [, rawStart, rawEnd] = match;
  if (rawStart === '' && rawEnd === '') return { invalid: true };
  if (totalSize <= 0) return { unsatisfiable: true };
  let start;
  let end;
  if (rawStart === '') {
    const suffix = Number(rawEnd);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return { unsatisfiable: true };
    start = Math.max(0, totalSize - suffix);
    end = totalSize - 1;
  } else {
    start = Number(rawStart);
    end = rawEnd === '' ? totalSize - 1 : Number(rawEnd);
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || start >= totalSize) {
      return { unsatisfiable: true };
    }
    end = Math.min(end, totalSize - 1);
  }
  return { start, end, length: end - start + 1 };
}

function buildManifestPlist(payload, ipaUrl) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key>
          <string>software-package</string>
          <key>url</key>
          <string>${escapeXml(ipaUrl)}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key>
        <string>${escapeXml(payload.id)}</string>
        <key>bundle-version</key>
        <string>${escapeXml(payload.v)}</string>
        <key>kind</key>
        <string>software</string>
        <key>title</key>
        <string>${escapeXml(payload.t)}</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
`;
}

function buildInstallHtml(payload, itmsUrl) {
  const title = escapeXml(payload.t);
  const metaParts = [`v${escapeXml(payload.v)}`, `Build ${escapeXml(payload.b)}`];
  const sizeText = formatSize(payload.sz);
  if (sizeText) metaParts.push(escapeXml(sizeText));
  const notesHtml = payload.notes
    ? `<p class="notes">${escapeXml(payload.notes)}</p>`
    : '';
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>${title} · OTA 安装</title>
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100svh; display: flex; align-items: center; justify-content: center;
    padding: 24px; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    background: #f5f5f7; color: #1d1d1f;
  }
  @media (prefers-color-scheme: dark) {
    body { background: #0b0b0d; color: #f5f5f7; }
    .card { background: #161619; border-color: rgba(255,255,255,0.10); }
    .btn { background: #f5f5f7; color: #111; }
  }
  .card {
    width: 100%; max-width: 380px; background: #fff; border: 1px solid rgba(0,0,0,0.08);
    border-radius: 22px; padding: 28px 24px; text-align: center;
    box-shadow: 0 10px 30px rgba(0,0,0,0.06);
  }
  h1 { margin: 0 0 8px; font-size: 22px; font-weight: 650; letter-spacing: -0.02em; }
  .meta { margin: 0 0 22px; font-size: 14px; color: #6e6e73; font-variant-numeric: tabular-nums; }
  .notes {
    margin: 0 0 22px; padding: 12px 14px; border-radius: 12px; text-align: left;
    font-size: 13.5px; line-height: 1.5; background: rgba(128,128,128,0.10);
  }
  .btn {
    display: block; width: 100%; padding: 14px 18px; border-radius: 999px;
    background: #111; color: #fff; text-decoration: none; font-size: 16px; font-weight: 600;
  }
  .hint { margin: 16px 0 0; font-size: 12.5px; line-height: 1.5; color: #86868b; }
</style>
</head>
<body>
  <main class="card">
    <h1>${title}</h1>
    <p class="meta">${metaParts.join(' · ')}</p>
    ${notesHtml}
    <a class="btn" href="${escapeXml(itmsUrl)}">安装更新</a>
    <p class="hint">请用 iPhone / iPad Safari 打开；点击后在系统弹窗确认，返回桌面即可自动下载安装。</p>
  </main>
</body>
</html>
`;
}

function noStoreError(status, text) {
  return new Response(text, {
    status,
    headers: { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' },
  });
}

export async function onRequest(context) {
  const { request, env, params } = context;
  if (!['GET', 'HEAD'].includes(request.method)) {
    return noStoreError(405, 'Method not allowed');
  }

  const action = String(params?.action || '');
  if (!['install', 'manifest', 'ipa'].includes(action)) {
    return noStoreError(404, 'Not found');
  }

  const secret = typeof env?.TB_OTA_SIGNING_SECRET === 'string' ? env.TB_OTA_SIGNING_SECRET.trim() : '';
  if (secret.length < 32) {
    return noStoreError(503, 'OTA signing is not configured');
  }

  const reqUrl = new URL(request.url);
  const encodedPayload = reqUrl.searchParams.get('p') || '';
  const sig = (reqUrl.searchParams.get('s') || '').toLowerCase();
  if (!encodedPayload || !HEX_64.test(sig)) {
    return noStoreError(403, 'Missing or invalid OTA signature');
  }

  const expectedSig = await signOtaPayload(secret, encodedPayload);
  if (!timingSafeEqualHex(sig, expectedSig)) {
    return noStoreError(403, 'Invalid OTA signature');
  }

  const decodedText = decodeBase64Url(encodedPayload);
  if (!decodedText) return noStoreError(400, 'Malformed OTA payload');
  let parsed;
  try {
    parsed = JSON.parse(decodedText);
  } catch {
    return noStoreError(400, 'Malformed OTA payload');
  }

  const nowSec = Math.floor(Date.now() / 1000);
  const payload = validatePayload(parsed, nowSec);
  if (!payload) {
    return noStoreError(403, 'OTA link expired or invalid');
  }

  const qs = `p=${encodeURIComponent(encodedPayload)}&s=${encodeURIComponent(sig)}`;

  if (action === 'manifest') {
    const ipaUrl = `${reqUrl.origin}/ota/ipa?${qs}`;
    const xml = buildManifestPlist(payload, ipaUrl);
    return new Response(request.method === 'HEAD' ? null : xml, {
      status: 200,
      headers: {
        'Content-Type': 'application/xml; charset=utf-8',
        'Content-Length': String(encoder.encode(xml).byteLength),
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow',
      },
    });
  }

  if (action === 'install') {
    const manifestUrl = `${reqUrl.origin}/ota/manifest?${qs}`;
    const itmsUrl = `itms-services://?action=download-manifest&url=${encodeURIComponent(manifestUrl)}`;
    const html = buildInstallHtml(payload, itmsUrl);
    return new Response(request.method === 'HEAD' ? null : html, {
      status: 200,
      headers: {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
        'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
        'X-Robots-Tag': 'noindex, nofollow',
      },
    });
  }

  // action === 'ipa' -> stream directly from private Cloudflare R2 binding with full HEAD + Range support.
  const bucket = env?.TB_OTA_BUCKET;
  if (!bucket || typeof bucket.head !== 'function' || typeof bucket.get !== 'function') {
    return noStoreError(503, 'OTA R2 storage binding is not configured');
  }

  const headObj = await bucket.head(payload.k);
  if (!headObj) {
    return noStoreError(404, 'OTA package not found');
  }

  const fileName = payload.k.split('/').pop() || 'app.ipa';
  const baseHeaders = {
    'Content-Type': 'application/octet-stream',
    'Content-Disposition': `attachment; filename="${fileName}"`,
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'private, max-age=3600',
    'X-Robots-Tag': 'noindex, nofollow',
  };
  if (headObj.httpEtag) baseHeaders.ETag = headObj.httpEtag;

  if (request.method === 'HEAD') {
    return new Response(null, {
      status: 200,
      headers: { ...baseHeaders, 'Content-Length': String(headObj.size) },
    });
  }

  const rangeHeader = request.headers.get('Range');
  const parsedRange = parseSingleRange(rangeHeader, headObj.size);
  if (parsedRange?.unsatisfiable) {
    return new Response(null, {
      status: 416,
      headers: { ...baseHeaders, 'Content-Range': `bytes */${headObj.size}` },
    });
  }

  if (parsedRange && !parsedRange.invalid) {
    const obj = await bucket.get(payload.k, {
      range: { offset: parsedRange.start, length: parsedRange.length },
    });
    if (!obj) return noStoreError(404, 'OTA package not found');
    return new Response(obj.body, {
      status: 206,
      headers: {
        ...baseHeaders,
        'Content-Length': String(parsedRange.length),
        'Content-Range': `bytes ${parsedRange.start}-${parsedRange.end}/${headObj.size}`,
      },
    });
  }

  const obj = await bucket.get(payload.k);
  if (!obj) return noStoreError(404, 'OTA package not found');
  return new Response(obj.body, {
    status: 200,
    headers: { ...baseHeaders, 'Content-Length': String(headObj.size) },
  });
}
