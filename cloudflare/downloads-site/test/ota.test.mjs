import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest, signOtaPayload } from '../functions/ota/[action].js';

const SECRET = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const FAKE_IPA = Buffer.from('PK\x03\x04termbridge-ota-ipa-bytes');

function createMockBucket(objects) {
  return {
    async head(key) {
      const data = objects[key];
      if (!data) return null;
      return { size: data.length, httpEtag: '"etag-test"' };
    },
    async get(key, opts) {
      const data = objects[key];
      if (!data) return null;
      const slice = opts?.range
        ? data.subarray(opts.range.offset, opts.range.offset + opts.range.length)
        : data;
      return { size: data.length, httpEtag: '"etag-test"', body: slice };
    },
  };
}

const IPA_KEY = 'ota/com.termbridge.ios/0.1.0-b20-abcdef123456.ipa';
const ENV = {
  TB_OTA_SIGNING_SECRET: SECRET,
  TB_OTA_BUCKET: createMockBucket({ [IPA_KEY]: FAKE_IPA }),
};

function encodePayload(obj) {
  return Buffer.from(JSON.stringify(obj), 'utf8')
    .toString('base64')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
}

async function makeUrl(action, overrides = {}) {
  const payload = {
    k: IPA_KEY,
    id: 'com.termbridge.ios',
    v: '0.1.0',
    b: '20',
    t: 'Termbridge',
    sz: FAKE_IPA.length,
    notes: '外网 5G 秒更测试',
    exp: Math.floor(Date.now() / 1000) + 3600,
    ...overrides,
  };
  const p = encodePayload(payload);
  const s = await signOtaPayload(SECRET, p);
  return `https://termbridge-a0k.pages.dev/ota/${action}?p=${encodeURIComponent(p)}&s=${s}`;
}

test('OTA gateway rejects missing, tampered, expired, or traversal payloads', async () => {
  const missing = await onRequest({
    request: new Request('https://termbridge-a0k.pages.dev/ota/manifest'),
    env: ENV,
    params: { action: 'manifest' },
  });
  assert.equal(missing.status, 403);

  const validUrl = await makeUrl('manifest');
  const tampered = validUrl.slice(0, -1) + (validUrl.endsWith('0') ? '1' : '0');
  const badSig = await onRequest({
    request: new Request(tampered),
    env: ENV,
    params: { action: 'manifest' },
  });
  assert.equal(badSig.status, 403);

  const expiredUrl = await makeUrl('manifest', { exp: Math.floor(Date.now() / 1000) - 10 });
  const expired = await onRequest({
    request: new Request(expiredUrl),
    env: ENV,
    params: { action: 'manifest' },
  });
  assert.equal(expired.status, 403);

  const traversalUrl = await makeUrl('ipa', { k: 'ota/../secret.ipa' });
  const traversal = await onRequest({
    request: new Request(traversalUrl),
    env: ENV,
    params: { action: 'ipa' },
  });
  assert.equal(traversal.status, 403);
});

test('OTA manifest returns valid Apple plist for both GET and HEAD', async () => {
  const url = await makeUrl('manifest');
  const getRes = await onRequest({
    request: new Request(url, { method: 'GET' }),
    env: ENV,
    params: { action: 'manifest' },
  });
  assert.equal(getRes.status, 200);
  assert.match(getRes.headers.get('content-type') || '', /application\/xml/);
  const xml = await getRes.text();
  assert.match(xml, /<string>com\.termbridge\.ios<\/string>/);
  assert.match(xml, /<string>https:\/\/termbridge-a0k\.pages\.dev\/ota\/ipa\?p=[^&]+&amp;s=[a-f0-9]{64}<\/string>/);

  const headRes = await onRequest({
    request: new Request(url, { method: 'HEAD' }),
    env: ENV,
    params: { action: 'manifest' },
  });
  assert.equal(headRes.status, 200);
  assert.equal(Number(headRes.headers.get('content-length')), Buffer.byteLength(xml));
  assert.equal(await headRes.text(), '');
});

test('OTA ipa streams from private R2 with full HEAD, GET, and 206 Range support', async () => {
  const url = await makeUrl('ipa');
  const headRes = await onRequest({
    request: new Request(url, { method: 'HEAD' }),
    env: ENV,
    params: { action: 'ipa' },
  });
  assert.equal(headRes.status, 200);
  assert.equal(Number(headRes.headers.get('content-length')), FAKE_IPA.length);
  assert.equal(headRes.headers.get('accept-ranges'), 'bytes');

  const getRes = await onRequest({
    request: new Request(url, { method: 'GET' }),
    env: ENV,
    params: { action: 'ipa' },
  });
  assert.equal(getRes.status, 200);
  assert.deepEqual(Buffer.from(await getRes.arrayBuffer()), FAKE_IPA);

  const rangeRes = await onRequest({
    request: new Request(url, { method: 'GET', headers: { Range: 'bytes=4-13' } }),
    env: ENV,
    params: { action: 'ipa' },
  });
  assert.equal(rangeRes.status, 206);
  assert.equal(rangeRes.headers.get('content-range'), `bytes 4-13/${FAKE_IPA.length}`);
  assert.equal(await rangeRes.text(), 'termbridge');
});

test('OTA install page renders escaped metadata and valid itms-services link', async () => {
  const url = await makeUrl('install', { t: 'Termbridge <Beta>' });
  const res = await onRequest({
    request: new Request(url, { method: 'GET' }),
    env: ENV,
    params: { action: 'install' },
  });
  assert.equal(res.status, 200);
  const html = await res.text();
  assert.match(html, /Termbridge &lt;Beta&gt;/);
  assert.match(html, /itms-services:\/\/\?action=download-manifest&amp;url=https%3A%2F%2Ftermbridge-a0k\.pages\.dev%2Fota%2Fmanifest/);
});
