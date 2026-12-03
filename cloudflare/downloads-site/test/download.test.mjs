import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { createTestHarness } from 'wrangler';

// Node's Response preserves a manually set Content-Length on any stream.
// Test over HTTP in workerd, which drops it unless the stream has a fixed length.
const server = createTestHarness({ workers: [{ config: {
  name: 'download-test',
  main: fileURLToPath(new URL('./fixtures/download-worker.js', import.meta.url)),
  compatibility_date: '2026-09-04',
} }] });
let origin;
before(async () => { origin = (await server.listen()).url; }, { timeout: 15_000 });
after(async () => { await server.close(); });
function request({ method = 'GET', file = 'test.apk', mode = '', headers = {}, query = {}, redirect = 'manual' } = {}) {
  const url = new URL(`/download/${encodeURIComponent(file)}`, origin);
  url.searchParams.set('mode', mode);
  for (const [k, v] of Object.entries(query)) url.searchParams.set(k, v);
  return fetch(url, { method, headers, redirect, signal: AbortSignal.timeout(10_000) });
}

test('HTTP download reports total size, Accept-Ranges, and streams parts in order', async () => {
  const response = await request();
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-type'), 'application/vnd.android.package-archive');
  assert.equal(response.headers.get('content-length'), '6');
  assert.equal(response.headers.get('accept-ranges'), 'bytes');
  assert.equal(response.headers.get('content-disposition'), 'attachment; filename="test.apk"');
  assert.equal(await response.text(), 'abcdef');
});
test('HEAD reports size and Accept-Ranges without opening a part', async () => {
  const response = await request({ method: 'HEAD', mode: 'part-fail' });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-length'), '6');
  assert.equal(response.headers.get('accept-ranges'), 'bytes');
  assert.equal(await response.text(), '');
});
test('unknown files and arbitrary paths are rejected', async () => {
  assert.equal((await request({ file: 'unknown.apk' })).status, 404);
  assert.equal((await request({ file: '../secret' })).status, 404);
});
test('unsupported methods and unavailable manifests fail explicitly', async () => {
  assert.equal((await request({ method: 'POST' })).status, 405);
  assert.equal((await request({ mode: 'manifest-fail' })).status, 503);
});
for (const mode of ['part-fail', 'short-part', 'long-part']) {
  test(`${mode} terminates the download instead of returning partial success`, async () => {
    await assert.rejects(async () => {
      const response = await request({ mode });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      await response.arrayBuffer();
    });
  });
}
test('matching ETag returns not modified', async () => {
  assert.equal((await request({ headers: { 'If-None-Match': '"test-hash"' } })).status, 304);
});
test('client cancellation stops the active part and does not fetch later parts', async () => {
  const response = await request({ mode: 'cancel' });
  assert.deepEqual(await response.json(), { cancelled: true, partsFetched: 1 });
});
test('Mac artifacts use the same stream with their own filename and MIME', async () => {
  const response = await request({ file: 'TermBridge.zip' });
  assert.equal(response.headers.get('content-type'), 'application/zip');
  assert.equal(response.headers.get('content-disposition'), 'attachment; filename="TermBridge.zip"');
  assert.equal(response.headers.get('content-length'), '6');
  assert.equal(await response.text(), 'abcdef');
});

// HTTP Range / 206 Partial Content tests
test('Range within a single part returns 206 and skips untouched parts', async () => {
  const response = await request({ mode: 'count-parts', headers: { Range: 'bytes=3-5' } });
  assert.deepEqual(await response.json(), {
    status: 206,
    contentRange: 'bytes 3-5/6',
    body: 'def',
    partsFetched: 1,
  });
});
test('Range across part boundary returns exact 206 byte slice (both upstream 206 and 200 fallback)', async () => {
  for (const mode of ['', 'upstream-no-range']) {
    const response = await request({ mode, headers: { Range: 'bytes=2-4' } });
    assert.equal(response.status, 206);
    assert.equal(response.headers.get('accept-ranges'), 'bytes');
    assert.equal(response.headers.get('content-length'), '3');
    assert.equal(response.headers.get('content-range'), 'bytes 2-4/6');
    assert.equal(await response.text(), 'cde');
  }
});
test('Open-ended and suffix Range requests resume cleanly', async () => {
  const open = await request({ headers: { Range: 'bytes=4-' } });
  assert.equal(open.status, 206);
  assert.equal(open.headers.get('content-range'), 'bytes 4-5/6');
  assert.equal(await open.text(), 'ef');

  const suffix = await request({ headers: { Range: 'bytes=-2' } });
  assert.equal(suffix.status, 206);
  assert.equal(suffix.headers.get('content-range'), 'bytes 4-5/6');
  assert.equal(await suffix.text(), 'ef');
});
test('Unsatisfiable Range returns 416 with total size', async () => {
  const response = await request({ headers: { Range: 'bytes=99-120' } });
  assert.equal(response.status, 416);
  assert.equal(response.headers.get('content-range'), 'bytes */6');
});
test('If-Range honors matching ETag and falls back to 200 on ETag mismatch', async () => {
  const matched = await request({ headers: { Range: 'bytes=1-3', 'If-Range': '"test-hash"' } });
  assert.equal(matched.status, 206);
  assert.equal(await matched.text(), 'bcd');

  const mismatched = await request({ headers: { Range: 'bytes=1-3', 'If-Range': '"stale-hash"' } });
  assert.equal(mismatched.status, 200);
  assert.equal(mismatched.headers.get('content-length'), '6');
  assert.equal(await mismatched.text(), 'abcdef');
});

// Sparkle delta artifact + CN/APAC Aliyun OSS mirror 302 routing tests
test('Sparkle delta artifacts are served with full 200 and 206 Range support', async () => {
  const full = await request({ file: 'TermBridge52-51.delta' });
  assert.equal(full.status, 200);
  assert.equal(full.headers.get('content-length'), '4');
  assert.equal(await full.text(), 'WXYZ');

  const partial = await request({ file: 'TermBridge52-51.delta', headers: { Range: 'bytes=1-2' } });
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get('content-range'), 'bytes 1-2/4');
  assert.equal(await partial.text(), 'XY');
});
test('CN and HK visitors redirect 302 to configured Aliyun OSS mirror while US and origin=pages stay on Pages', async () => {
  for (const country of ['CN', 'HK']) {
    const res = await request({ file: 'TermBridge.zip', query: { country, mirror: '1' } });
    assert.equal(res.status, 302);
    assert.equal(
      res.headers.get('location'),
      'https://termbridge-downloads.oss-cn-hangzhou.aliyuncs.com/releases/test-hash/TermBridge.zip',
    );
    assert.equal(res.headers.get('vary'), 'CF-IPCountry');
  }

  const deltaCN = await request({ file: 'TermBridge52-51.delta', query: { country: 'CN', mirror: '1' } });
  assert.equal(deltaCN.status, 302);
  assert.equal(
    deltaCN.headers.get('location'),
    'https://termbridge-downloads.oss-cn-hangzhou.aliyuncs.com/releases/delta-hash/TermBridge52-51.delta',
  );

  const us = await request({ file: 'TermBridge.zip', query: { country: 'US', mirror: '1' } });
  assert.equal(us.status, 200);
  assert.equal(await us.text(), 'abcdef');

  const bypass = await request({ file: 'TermBridge.zip', query: { country: 'CN', mirror: '1', origin: 'pages' } });
  assert.equal(bypass.status, 200);
  assert.equal(await bypass.text(), 'abcdef');
});
test('CN visitors with private Aliyun OSS mirror receive dynamic 15-min V4 presigned redirect', async () => {
  const res = await request({ file: 'TermBridge.zip', query: { country: 'CN', mirror: 'oss' } });
  assert.equal(res.status, 302);
  const loc = new URL(res.headers.get('location'));
  assert.equal(loc.origin, 'https://termbridge-downloads-hz.oss-cn-hangzhou.aliyuncs.com');
  assert.equal(loc.pathname, '/releases/test-hash/TermBridge.zip');
  assert.equal(loc.searchParams.get('x-oss-signature-version'), 'OSS4-HMAC-SHA256');
  assert.equal(loc.searchParams.get('x-oss-expires'), '900');
  assert.match(loc.searchParams.get('x-oss-credential') || '', /^LTAI_TEST_KEY\/\d{8}\/cn-hangzhou\/oss\/aliyun_v4_request$/);
  assert.match(loc.searchParams.get('x-oss-signature') || '', /^[a-f0-9]{64}$/);
  assert.equal(res.headers.get('vary'), 'CF-IPCountry');

  const deltaRes = await request({ file: 'TermBridge52-51.delta', query: { country: 'HK', mirror: 'oss' } });
  assert.equal(deltaRes.status, 302);
  assert.equal(new URL(deltaRes.headers.get('location')).pathname, '/releases/delta-hash/TermBridge52-51.delta');

  const usRes = await request({ file: 'TermBridge.zip', query: { country: 'US', mirror: 'oss' } });
  assert.equal(usRes.status, 200);
  assert.equal(await usRes.text(), 'abcdef');

  const forcedOSS = await request({ file: 'TermBridge.zip', query: { country: 'US', mirror: 'oss', origin: 'oss' } });
  assert.equal(forcedOSS.status, 302);
  assert.equal(new URL(forcedOSS.headers.get('location')).origin, 'https://termbridge-downloads-hz.oss-cn-hangzhou.aliyuncs.com');

  // Aliyun OSS forbids `.apk` downloads on default `*.oss-*.aliyuncs.com` endpoints
  // (`400 ApkDownloadForbidden`), so APK requests stay on Pages (200) for both legacy
  // and upgraded clients when only a default OSS endpoint is configured.
  const legacyApk = await request({
    file: 'test.apk',
    query: { country: 'CN', mirror: 'oss' },
    headers: { 'User-Agent': 'okhttp/5.4.0' },
  });
  assert.equal(legacyApk.status, 200);
  assert.equal(await legacyApk.text(), 'abcdef');

  const modernApkDefaultOss = await request({
    file: 'test.apk',
    query: { country: 'CN', mirror: 'oss' },
    headers: { 'User-Agent': 'okhttp/5.4.0', 'X-TermBridge-Accept-Mirror': '1' },
  });
  assert.equal(modernApkDefaultOss.status, 200);
  assert.equal(await modernApkDefaultOss.text(), 'abcdef');

  // Static custom-CNAME HTTPS mirrors (non-default OSS hosts) still honor legacy 200 vs modern 302.
  const legacyCname = await request({
    file: 'test.apk',
    query: { country: 'CN', mirror: 'cname' },
    headers: { 'User-Agent': 'okhttp/5.4.0' },
  });
  assert.equal(legacyCname.status, 200);
  assert.equal(await legacyCname.text(), 'abcdef');

  const modernCname = await request({
    file: 'test.apk',
    query: { country: 'CN', mirror: 'cname' },
    headers: { 'User-Agent': 'okhttp/5.4.0', 'X-TermBridge-Accept-Mirror': '1' },
  });
  assert.equal(modernCname.status, 302);
  assert.equal(modernCname.headers.get('location'), 'https://dl.example.com/releases/test-hash/test.apk');
});
