import assert from 'node:assert/strict';
import { afterEach, describe, it } from 'node:test';
import { mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { ChunkedUploadAssembler, saveSessionUpload } from './uploads.js';

describe('saveSessionUpload', () => {
  const directories: string[] = [];

  afterEach(() => {
    for (const directory of directories.splice(0)) rmSync(directory, { recursive: true, force: true });
  });

  it('stores a validated JPEG under a private host-owned path', () => {
    const root = mkdtempSync(join(tmpdir(), 'termbridge-upload-test-'));
    directories.push(root);
    const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0xff, 0xd9]);

    const path = saveSessionUpload({ sessionId: 'herdr:w3:p1', mime: 'image/jpeg', data: jpeg, root });

    assert.match(path, /herdr-w3-p1[/\\][0-9a-f-]+\.jpg$/);
    assert.deepEqual(readFileSync(path), jpeg);
    assert.equal(statSync(path).mode & 0o777, 0o600);
  });

  it('rejects content whose bytes do not match the declared image type', () => {
    const root = mkdtempSync(join(tmpdir(), 'termbridge-upload-test-'));
    directories.push(root);

    assert.throws(
      () => saveSessionUpload({ sessionId: 'session-1', mime: 'image/jpeg', data: Buffer.from('not an image'), root }),
      /invalid JPEG/i,
    );
  });

  it('preserves selected file bytes and extension without trusting its name as a path', () => {
    const root = mkdtempSync(join(tmpdir(), 'termbridge-upload-test-'));
    directories.push(root);
    const data = Buffer.from('selected document\n');
    const path = saveSessionUpload({ sessionId: 's', mime: 'application/octet-stream',
      fileName: '../../$(touch bad)/report.md', data, root });
    assert.equal(readFileSync(path, 'utf8'), data.toString());
    assert.match(path, /[/\\][0-9a-f-]+\.md$/);
    assert.equal(statSync(path).mode & 0o777, 0o600);
    assert.throws(() => saveSessionUpload({ sessionId: 's', mime: 'application/octet-stream',
      data: Buffer.alloc(4 * 1024 * 1024 + 1), root }), /exceeds/);
  });

  it('stores validated MP4/MOV/WebM videos up to the video byte cap and rejects spoofed bytes', () => {
    const root = mkdtempSync(join(tmpdir(), 'termbridge-upload-test-'));
    directories.push(root);
    const mp4 = Buffer.from([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6d, 0x70, 0x34, 0x32]);
    const mov = Buffer.from([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74, 0x20, 0x20]);
    const webm = Buffer.from([0x1a, 0x45, 0xdf, 0xa3, 0x9f, 0x42, 0x86, 0x81]);

    const mp4Path = saveSessionUpload({ sessionId: 'herdr:w3:p1', mime: 'video/mp4', fileName: 'screen.mp4', data: mp4, root });
    const movPath = saveSessionUpload({ sessionId: 'herdr:w3:p1', mime: 'video/quicktime', fileName: 'clip.mov', data: mov, root });
    const webmPath = saveSessionUpload({ sessionId: 'herdr:w3:p1', mime: 'video/webm', fileName: 'demo.webm', data: webm, root });

    assert.match(mp4Path, /\.mp4$/);
    assert.match(movPath, /\.mov$/);
    assert.match(webmPath, /\.webm$/);
    assert.deepEqual(readFileSync(mp4Path), mp4);
    assert.throws(
      () => saveSessionUpload({ sessionId: 's', mime: 'video/mp4', data: Buffer.from('not a video file'), root }),
      /invalid MP4/i,
    );
    assert.throws(
      () => saveSessionUpload({ sessionId: 's', mime: 'video/webm', data: Buffer.from('not webm'), root }),
      /invalid WebM/i,
    );
  });

  it('reassembles sequential chunked video uploads and enforces ordering and client cleanup', () => {
    const root = mkdtempSync(join(tmpdir(), 'termbridge-upload-test-'));
    directories.push(root);
    const assembler = new ChunkedUploadAssembler();
    const mp4 = Buffer.concat([
      Buffer.from([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6d, 0x70, 0x34, 0x32]),
      Buffer.alloc(1024, 0x55),
    ]);
    const c0 = assembler.receive({
      clientId: 7,
      id: 'up-1',
      sessionId: 'herdr:w1:p1',
      mime: 'video/mp4',
      fileName: 'rec.mp4',
      data: mp4.subarray(0, 512),
      chunkIndex: 0,
      totalChunks: 2,
      totalBytes: mp4.length,
      root,
    });
    assert.deepEqual(c0, { done: false, ackChunkIndex: 0 });
    const c1 = assembler.receive({
      clientId: 7,
      id: 'up-1',
      sessionId: 'herdr:w1:p1',
      mime: 'video/mp4',
      fileName: 'rec.mp4',
      data: mp4.subarray(512),
      chunkIndex: 1,
      totalChunks: 2,
      totalBytes: mp4.length,
      root,
    });
    assert.equal(c1.done, true);
    if (c1.done) {
      assert.match(c1.path, /\.mp4$/);
      assert.deepEqual(readFileSync(c1.path), mp4);
    }

    assembler.receive({
      clientId: 8,
      id: 'up-2',
      sessionId: 'herdr:w1:p1',
      mime: 'video/mp4',
      data: mp4.subarray(0, 128),
      chunkIndex: 0,
      totalChunks: 2,
      totalBytes: mp4.length,
      root,
    });
    assembler.dropClient(8);
    assert.throws(
      () => assembler.receive({
        clientId: 8,
        id: 'up-2',
        sessionId: 'herdr:w1:p1',
        mime: 'video/mp4',
        data: mp4.subarray(128),
        chunkIndex: 1,
        totalChunks: 2,
        totalBytes: mp4.length,
        root,
      }),
      /missing initial upload chunk/i,
    );
  });
});
