import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { createAndroidArtifactTestReceiver } from '@termbridge/settings';
import { DEFAULT_VISION_MODEL, inspectAttachedImages, createImageDescriber, stageAttachedImagesForSession } from './imageInspection.js';

const bytes = Buffer.from('synthetic image fixture');
const attachment = { actionId: 'selected-1', deviceId: 'phone-1', assets: [{
  assetId: 'image-1', name: 'fixture.png', mime: 'image/png', size: bytes.length,
  sha256: createHash('sha256').update(bytes).digest('hex'),
}] };

function setup() {
  let current = true;
  let reads = 0;
  let inferences = 0;
  return {
    counters: () => ({ reads, inferences }),
    revoke: () => { current = false; },
    options: {
      attachment, question: '这是什么？', isCurrent: () => current,
      async readAsset(args: Record<string, unknown>) {
        reads++;
        assert.equal(args.actionId, attachment.actionId);
        assert.equal(args.deviceId, attachment.deviceId);
        assert.equal(args.assetId, 'image-1');
        const crypto = createAndroidArtifactTestReceiver(String(args.clientPublicKey), String(args.salt));
        return { ok: true, data: { encrypted: true, phonePublicKey: crypto.receiverPublicKey,
          ...crypto.encrypt('image-1', 0, bytes), nextOffset: BigInt(bytes.length), size: BigInt(bytes.length),
          sha256: attachment.assets[0].sha256, eof: true } };
      },
      async describe(images: Array<{ url: string }>, question: string) {
        inferences++;
        assert.equal(question, '这是什么？');
        assert.equal(images[0].url, `data:image/png;base64,${bytes.toString('base64')}`);
        return { text: '测试图片', model: 'vision-test' };
      },
    },
  };
}

test('selected encrypted photo reaches vision and returns a JSON-safe result without pixels', async () => {
  const s = setup();
  const result = await inspectAttachedImages(s.options);
  assert.equal(result.text, '测试图片');
  assert.equal(result.status, 'completed');
  assert.deepEqual(s.counters(), { reads: 1, inferences: 1 });
  assert.doesNotThrow(() => JSON.stringify(result));
  assert.ok(!JSON.stringify(result).includes('base64'));
});

test('no attachment, stale selection and unselected IDs cannot reach phone or cloud', async () => {
  const s = setup();
  await assert.rejects(inspectAttachedImages({ ...s.options, attachment: undefined }), /attach/i);
  await assert.rejects(inspectAttachedImages({ ...s.options, assetIds: ['other'] }), /selected/i);
  s.revoke();
  await assert.rejects(inspectAttachedImages(s.options), /changed/i);
  assert.deepEqual(s.counters(), { reads: 0, inferences: 0 });
});

test('tampered hash, oversize and discontinuous chunks never reach inference', async () => {
  const s = setup();
  await assert.rejects(inspectAttachedImages({ ...s.options, attachment: { ...attachment,
    assets: [{ ...attachment.assets[0], sha256: 'b'.repeat(64) }] } }), /integrity/i);
  await assert.rejects(inspectAttachedImages({ ...s.options, attachment: { ...attachment,
    assets: [{ ...attachment.assets[0], size: 40 * 1024 * 1024 }] } }), /size/i);
  await assert.rejects(inspectAttachedImages({ ...s.options, readAsset: async args => {
    const response = await s.options.readAsset(args);
    return { ...response, data: { ...response.data, nextOffset: 9007199254740993n } };
  } }), /integer/i);
  assert.equal(s.counters().inferences, 0);
});

test('revocation during inference discards the obsolete answer', async () => {
  const s = setup();
  await assert.rejects(inspectAttachedImages({ ...s.options, describe: async () => {
    s.revoke(); return { text: 'obsolete', model: 'test' };
  } }), /changed/i);
});

test('vision request uses real image_url content and keeps credentials and pixels out of the result', async () => {
  const describe = createImageDescriber({ DASHSCOPE_API_KEY: 'test-secret' }, async (_url, options) => {
    const body = JSON.parse(String(options?.body));
    assert.equal(body.model, DEFAULT_VISION_MODEL);
    assert.equal(body.enable_thinking, false);
    assert.equal(body.messages[1].content[2].image_url.url, 'data:image/png;base64,AAAA');
    assert.equal(body.messages[1].content[0].text, 'what is this');
    assert.equal((options?.headers as Record<string, string>).Authorization, 'Bearer test-secret');
    return Response.json({ choices: [{ message: { content: 'a picture' } }] });
  });
  assert.deepEqual(await describe([{ assetId: 'test', url: 'data:image/png;base64,AAAA' }], 'what is this', AbortSignal.timeout(1000)),
    { text: 'a picture', model: DEFAULT_VISION_MODEL });
});

test('vision request honors TB_VISION_MODEL and TB_VISION_THINKING overrides', async () => {
  const describe = createImageDescriber(
    { DASHSCOPE_API_KEY: 'test-secret', TB_VISION_MODEL: 'qwen3-vl-plus', TB_VISION_THINKING: 'true' },
    async (_url, options) => {
      const body = JSON.parse(String(options?.body));
      assert.equal(body.model, 'qwen3-vl-plus');
      assert.equal(body.enable_thinking, true);
      return Response.json({ choices: [{ message: { content: 'custom model' } }] });
    },
  );
  assert.deepEqual(
    await describe([{ assetId: 'test', url: 'data:image/png;base64,AAAA' }], 'inspect', AbortSignal.timeout(1000)),
    { text: 'custom model', model: 'qwen3-vl-plus' },
  );
});

test('provider errors never return raw response payloads or claim success', async () => {
  const describe = createImageDescriber({ DASHSCOPE_API_KEY: 'test-secret' }, async () =>
    new Response('private echoed image bytes', { status: 403 }));
  await assert.rejects(describe([], 'what is this', AbortSignal.timeout(1000)), /^Error: Image understanding service returned HTTP 403$/);
});

test('stageAttachedImagesForSession stages verified encrypted images to private uploads and falls back gracefully', async () => {
  const { mkdtempSync, readFileSync, rmSync, statSync } = await import('node:fs');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const { saveSessionUpload } = await import('./uploads.js');
  const root = mkdtempSync(join(tmpdir(), 'tb-stage-img-'));
  try {
    const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9]);
    const sha256 = createHash('sha256').update(jpeg).digest('hex');
    const batch = {
      actionId: 'brain-image-stage',
      deviceId: 'phone-1',
      assets: [
        { assetId: 'ok-1', name: 'shot.jpg', mime: 'image/jpg', size: jpeg.length, sha256 },
        { assetId: 'missing-2', name: 'missing.jpg', mime: 'image/jpeg', size: jpeg.length, sha256 },
      ],
    };
    const result = await stageAttachedImagesForSession({
      sessionId: 'herdr:w2S:p1',
      attachment: batch,
      isCurrent: () => true,
      saveUpload: (opts) => saveSessionUpload({ ...opts, root }),
      async readAsset(args) {
        if (args.assetId !== 'ok-1') return { ok: false, error: 'offline' };
        const crypto = createAndroidArtifactTestReceiver(String(args.clientPublicKey), String(args.salt));
        return {
          ok: true,
          data: {
            encrypted: true,
            phonePublicKey: crypto.receiverPublicKey,
            ...crypto.encrypt('ok-1', 0, jpeg),
            nextOffset: BigInt(jpeg.length),
            size: BigInt(jpeg.length),
            sha256,
            eof: true,
          },
        };
      },
    });
    assert.equal(result.staged.length, 1);
    assert.equal(result.staged[0]?.assetId, 'ok-1');
    assert.match(result.staged[0]?.path ?? '', /herdr-w2S-p1[/\\][0-9a-f-]+\.jpg$/);
    assert.deepEqual(readFileSync(result.staged[0]!.path), jpeg);
    assert.equal(statSync(result.staged[0]!.path).mode & 0o777, 0o600);
    assert.equal(result.unstaged.length, 1);
    assert.equal(result.unstaged[0]?.assetId, 'missing-2');
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
