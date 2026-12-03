import assert from 'node:assert/strict';
import { createPublicKey, verify } from 'node:crypto';

function parseAttributes(attrText) {
  return Object.fromEntries([...attrText.matchAll(/([\w:]+)="([^"]*)"/g)].map(m => [m[1], m[2]]));
}

// Verify both feed and binary signatures independently of the publishing tool. The pinned key
// must come from the app being shipped, not from an untrusted network response.
export function verifyAppcast(feed, archive, release, publicKey, deltaBuffers = {}) {
  const rawKey = Buffer.from(publicKey, 'base64');
  assert.equal(rawKey.length, 32, 'Invalid update public key');
  const key = createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), rawKey]), format: 'der', type: 'spki' });
  const text = feed.toString('utf8');
  const block = text.match(/<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/=]+)\nlength: (\d+)\n-->\n$/);
  assert.ok(block, 'Missing signed feed trailer');
  const length = Number(block[2]);
  assert.equal(feed.length - Buffer.byteLength(block[0]), length, 'Incorrect signed feed length');
  assert.ok(verify(null, feed.subarray(0, length), key, Buffer.from(block[1], 'base64')), 'Invalid feed signature');

  const items = [...text.matchAll(/<item>([\s\S]*?)<\/item>/g)];
  assert.equal(items.length, 1, 'Release feed must describe exactly the shipped release');
  const item = items[0][1];
  // Strip embedded HTML/Markdown release notes before scanning XML tags so prose mentioning
  // `<sparkle:deltas>` or `<enclosure>` can never hijack tag matching.
  const itemXML = item.replace(/<description\b[^>]*>[\s\S]*?<\/description>/g, '');
  assert.ok(itemXML.includes(`<sparkle:version>${release.build}</sparkle:version>`), 'Incorrect build number');
  assert.ok(itemXML.includes(`<sparkle:shortVersionString>${release.version}</sparkle:shortVersionString>`), 'Incorrect display version');

  const deltasBlock = itemXML.match(/<sparkle:deltas>([\s\S]*?)<\/sparkle:deltas>/);
  const itemWithoutDeltas = deltasBlock ? itemXML.replace(deltasBlock[0], '') : itemXML;

  const enclosure = itemWithoutDeltas.match(/<enclosure\s+([^>]+)>/);
  assert.ok(enclosure, 'Missing update archive');
  const attrs = parseAttributes(enclosure[1]);
  const expectedURL = new URL(release.url ?? `/download/${release.file}`, 'https://termbridge-a0k.pages.dev');
  assert.equal(expectedURL.origin, 'https://termbridge-a0k.pages.dev');
  assert.equal(expectedURL.pathname, `/download/${release.file}`);
  assert.equal(attrs.url, expectedURL.href, 'Update URL does not match release');
  assert.equal(Number(attrs.length), archive.length, 'Incorrect update archive length');
  assert.equal(archive.length, release.size, 'Archive differs from manifest');
  assert.ok(verify(null, archive, key, Buffer.from(attrs['sparkle:edSignature'] ?? '', 'base64')), 'Invalid update archive signature');

  const expectedDeltas = Array.isArray(release.deltas) ? release.deltas : [];
  const deltaTags = deltasBlock ? [...deltasBlock[1].matchAll(/<enclosure\s+([^>]+)>/g)] : [];
  assert.equal(deltaTags.length, expectedDeltas.length, 'Delta enclosure count does not match manifest');

  for (const tag of deltaTags) {
    const deltaAttrs = parseAttributes(tag[1]);
    const deltaFrom = deltaAttrs['sparkle:deltaFrom'];
    assert.ok(deltaFrom, 'Delta enclosure missing sparkle:deltaFrom');
    const matched = expectedDeltas.find(item => item.deltaFrom === deltaFrom);
    assert.ok(matched, `Unexpected deltaFrom ${deltaFrom} in appcast`);
    const expectedDeltaURL = new URL(matched.url ?? `/download/${matched.file}`, 'https://termbridge-a0k.pages.dev');
    assert.equal(expectedDeltaURL.origin, 'https://termbridge-a0k.pages.dev');
    assert.equal(expectedDeltaURL.pathname, `/download/${matched.file}`);
    assert.equal(deltaAttrs.url, expectedDeltaURL.href, `Delta URL does not match manifest for ${matched.file}`);
    const deltaBytes = deltaBuffers[matched.file];
    assert.ok(Buffer.isBuffer(deltaBytes), `Missing delta archive bytes for ${matched.file}`);
    assert.equal(Number(deltaAttrs.length), deltaBytes.length, `Incorrect delta length for ${matched.file}`);
    assert.equal(deltaBytes.length, matched.size, `Delta size differs from manifest for ${matched.file}`);
    assert.ok(
      verify(null, deltaBytes, key, Buffer.from(deltaAttrs['sparkle:edSignature'] ?? '', 'base64')),
      `Invalid delta archive signature for ${matched.file}`,
    );
  }
}
