import { onRequest } from '../../functions/download/[file].js';

const artifact = {
  file: 'test.apk', size: 6, type: 'application/vnd.android.package-archive',
  sha256: 'test-hash', parts: [{ file: 'a.part', size: 3 }, { file: 'b.part', size: 3 }],
};
const deltaArtifact = {
  file: 'TermBridge52-51.delta', size: 4, type: 'application/octet-stream',
  sha256: 'delta-hash', deltaFrom: '51', parts: [{ file: 'delta.part', size: 4 }],
};

function sliceBytesIfRange(text, req) {
  const range = req instanceof Request ? req.headers.get('Range') : null;
  if (!range) return new Response(text);
  const m = /^bytes=(\d+)-(\d+)$/.exec(range);
  if (!m) return new Response(text);
  const start = Number(m[1]);
  const end = Number(m[2]);
  const sliced = text.slice(start, end + 1);
  return new Response(sliced, {
    status: 206,
    headers: { 'Content-Length': String(sliced.length), 'Content-Range': `bytes ${start}-${end}/${text.length}` },
  });
}

export default {
  async fetch(request, _env, ctx) {
    const url = new URL(request.url);
    const mode = url.searchParams.get('mode');
    const country = url.searchParams.get('country');
    const mirrored = url.searchParams.get('mirror') === '1';
    const privateOSS = url.searchParams.get('mirror') === 'oss';
    const cnameMirror = url.searchParams.get('mirror') === 'cname';
    const upstreamNoRange = mode === 'upstream-no-range';
    let cancelled = false;
    let partsFetched = 0;
    let background;

    const proxiedRequest = country
      ? new Proxy(request, {
          get(target, prop) {
            if (prop === 'cf') return { country };
            const value = Reflect.get(target, prop);
            return typeof value === 'function' ? value.bind(target) : value;
          },
        })
      : request;

    const response = await onRequest({
      request: proxiedRequest,
      params: { file: decodeURIComponent(url.pathname.split('/').at(-1)) },
      waitUntil(promise) { background = promise; ctx.waitUntil(promise); },
      env: {
        ...(privateOSS ? { TB_OSS_ACCESS_KEY_ID: 'LTAI_TEST_KEY', TB_OSS_ACCESS_KEY_SECRET: 'test-secret-value' } : {}),
        ASSETS: {
          async fetch(assetReq) {
            const assetUrl = assetReq instanceof Request ? assetReq.url : assetReq;
            const name = new URL(assetUrl).pathname.split('/').at(-1);
            if (name === 'manifest.json') {
              if (mode === 'manifest-fail') return new Response('', { status: 404 });
              const androidMirrors = cnameMirror
                ? { cn: 'https://dl.example.com/releases/test-hash/test.apk' }
                : privateOSS
                  ? { oss: { bucket: 'termbridge-downloads-hz', region: 'cn-hangzhou', key: 'releases/test-hash/test.apk' } }
                  : mirrored
                    ? { cn: 'https://termbridge-downloads.oss-cn-hangzhou.aliyuncs.com/releases/test-hash/test.apk' }
                    : undefined;
              const macMirrors = privateOSS
                ? { oss: { bucket: 'termbridge-downloads-hz', region: 'cn-hangzhou', key: 'releases/test-hash/TermBridge.zip' } }
                : mirrored
                  ? { cn: 'https://termbridge-downloads.oss-cn-hangzhou.aliyuncs.com/releases/test-hash/TermBridge.zip' }
                  : undefined;
              const deltaMirrors = privateOSS
                ? { oss: { bucket: 'termbridge-downloads-hz', region: 'cn-hangzhou', key: 'releases/delta-hash/TermBridge52-51.delta' } }
                : mirrored
                  ? { cn: 'https://termbridge-downloads.oss-cn-hangzhou.aliyuncs.com/releases/delta-hash/TermBridge52-51.delta' }
                  : undefined;
              return Response.json({
                android: {
                  ...artifact,
                  size: mode === 'cancel' ? 1_000_000_000 : artifact.size,
                  ...(androidMirrors ? { mirrors: androidMirrors } : {}),
                },
                macos: {
                  ...artifact,
                  file: 'TermBridge.zip',
                  type: 'application/zip',
                  ...(macMirrors ? { mirrors: macMirrors } : {}),
                  deltas: [{ ...deltaArtifact, ...(deltaMirrors ? { mirrors: deltaMirrors } : {}) }],
                },
              });
            }
            partsFetched++;
            if (mode === 'cancel') {
              return new Response(new ReadableStream({
                pull(controller) { controller.enqueue(new Uint8Array(4096)); },
                cancel() { cancelled = true; },
              }));
            }
            if (name === 'delta.part') {
              return upstreamNoRange ? new Response('WXYZ') : sliceBytesIfRange('WXYZ', assetReq);
            }
            if (name === 'a.part') {
              return upstreamNoRange ? new Response('abc') : sliceBytesIfRange('abc', assetReq);
            }
            // First part succeeds: exercise failure after the HTTP response begins.
            if (mode === 'part-fail') return new Response('', { status: 404 });
            if (mode === 'short-part') return new Response('de');
            if (mode === 'long-part') return new Response('defg');
            return upstreamNoRange ? new Response('def') : sliceBytesIfRange('def', assetReq);
          },
        },
      },
    });
    if (mode === 'cancel') {
      const reader = response.body.getReader();
      await reader.read();
      await reader.cancel();
      await background;
      return Response.json({ cancelled, partsFetched });
    }
    if (mode === 'count-parts') {
      const body = await response.text();
      return Response.json({ status: response.status, contentRange: response.headers.get('content-range'), body, partsFetched });
    }
    return response;
  },
};
