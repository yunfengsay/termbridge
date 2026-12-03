import { test } from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign } from 'node:crypto';
import { verifyAppcast } from '../scripts/verify-appcast.mjs';
import { ensureAliyunOSSBucket, resolveAliyunOSSConfig, uploadArtifactToAliyunOSS } from '../scripts/aliyun-oss.mjs';

function fixture({ expanded = false, withDelta = false } = {}) {
  const { privateKey, publicKey } = generateKeyPairSync('ed25519');
  const publicRaw = publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64');
  const archive = Buffer.from('signed fixture archive');
  const deltaBytes = Buffer.from('signed delta payload');
  const signature = data => sign(null, data, privateKey).toString('base64');

  const deltas = withDelta
    ? [{ file: 'TermBridge13-12.delta', url: '/download/TermBridge13-12.delta?v=abc123def456', deltaFrom: '12', size: deltaBytes.length }]
    : [];
  const release = { version: '0.3.9', build: '13', file: 'TermBridge.zip', size: archive.length, ...(withDelta ? { deltas } : {}) };
  const deltasXML = withDelta
    ? `<sparkle:deltas><enclosure url="https://termbridge-a0k.pages.dev${deltas[0].url}" sparkle:version="13" sparkle:shortVersionString="0.3.9" sparkle:deltaFrom="12" length="${deltaBytes.length}" type="application/octet-stream" sparkle:edSignature="${signature(deltaBytes)}"/></sparkle:deltas>`
    : '';
  const xml = Buffer.from(`<rss><channel><item><sparkle:version>13</sparkle:version><sparkle:shortVersionString>0.3.9</sparkle:shortVersionString><description sparkle:format="markdown"><![CDATA[Supports \`<sparkle:deltas>\` and \`<enclosure>\` tags]]></description>${deltasXML}<enclosure url="https://termbridge-a0k.pages.dev/download/TermBridge.zip" length="${archive.length}" sparkle:edSignature="${signature(archive)}"${expanded ? '></enclosure>' : '/>'}</item></channel></rss>\n`);
  const feed = Buffer.concat([xml, Buffer.from(`<!-- sparkle-signatures:\nedSignature: ${signature(xml)}\nlength: ${xml.length}\n-->\n`)]);
  return { feed, archive, release, publicRaw, deltaBuffers: withDelta ? { 'TermBridge13-12.delta': deltaBytes } : {} };
}

test('accepts a signed feed whose archive matches the release', () => {
  const f = fixture();
  verifyAppcast(f.feed, f.archive, f.release, f.publicRaw);
});
test('rejects changed feed, wrong key and changed archive independently', () => {
  const f = fixture();
  assert.throws(() => verifyAppcast(Buffer.from(f.feed.toString().replace('0.3.9', '9.9.9')), f.archive, f.release, f.publicRaw), /feed signature/);
  assert.throws(() => verifyAppcast(f.feed, f.archive, f.release, fixture().publicRaw), /feed signature/);
  const changed = Buffer.from(f.archive); changed[0] ^= 1;
  assert.throws(() => verifyAppcast(f.feed, changed, f.release, f.publicRaw), /archive signature/);
});
test('rejects a validly signed feed that points at a different published release', () => {
  const f = fixture();
  for (const update of [{ build: '14' }, { version: '0.4.0' }, { file: 'other.zip' }, { size: 1 }]) {
    assert.throws(() => verifyAppcast(f.feed, f.archive, { ...f.release, ...update }, f.publicRaw));
  }
});
test('accepts the expanded enclosure produced by generate_appcast', () => {
  const f = fixture({ expanded: true });
  verifyAppcast(f.feed, f.archive, f.release, f.publicRaw);
});
test('verifies Sparkle delta enclosures and rejects tampered delta payloads', () => {
  const f = fixture({ withDelta: true });
  verifyAppcast(f.feed, f.archive, f.release, f.publicRaw, f.deltaBuffers);

  const tampered = Buffer.from(f.deltaBuffers['TermBridge13-12.delta']);
  tampered[0] ^= 1;
  assert.throws(
    () => verifyAppcast(f.feed, f.archive, f.release, f.publicRaw, { 'TermBridge13-12.delta': tampered }),
    /delta archive signature/,
  );
  assert.throws(
    () => verifyAppcast(f.feed, f.archive, { ...f.release, deltas: [] }, f.publicRaw, {}),
    /Delta enclosure count/,
  );
});

test('Aliyun OSS helper resolves config, auto-creates private bucket, and verifies uploaded stat', async () => {
  assert.equal(resolveAliyunOSSConfig({}), null);
  const cfg = resolveAliyunOSSConfig({ TB_ALIYUN_OSS_BUCKET: 'tb-downloads', TB_ALIYUN_OSS_REGION: 'cn-hangzhou' });
  assert.equal(cfg.endpoint, 'oss-cn-hangzhou.aliyuncs.com');

  const calls = [];
  const fakeExec = (cmd, args) => {
    calls.push([cmd, args]);
    if (args.includes('stat') && args.some(a => a === 'oss://tb-downloads')) {
      const err = new Error('Error: NoSuchBucket');
      err.stderr = 'Error: Code=NoSuchBucket';
      throw err;
    }
    if (args.includes('stat')) {
      return 'Content-Length : 1234\nETag : "abc"\n';
    }
    return '';
  };
  assert.deepEqual(ensureAliyunOSSBucket(cfg, fakeExec), { created: true });
  assert.ok(calls.some(([, args]) => args.includes('mb') && args.includes('private')));

  const mirror = await uploadArtifactToAliyunOSS(
    cfg,
    '/tmp/TermBridge.zip',
    { file: 'TermBridge.zip', sha256: '0123456789abcdef0123', size: 1234, type: 'application/zip' },
    { exec: fakeExec },
  );
  assert.deepEqual(mirror, {
    bucket: 'tb-downloads',
    region: 'cn-hangzhou',
    key: 'releases/0123456789ab/TermBridge.zip',
  });
});
