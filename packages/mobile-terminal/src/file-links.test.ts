import assert from 'node:assert/strict';
import test from 'node:test';
import {
  findFilePathLinks,
  looksLikeFilePath,
  safeSessionFilePath,
} from './external-links.js';
import { linkWrappedUnderlinedFilePaths } from './mobile-transcript.js';

test('safeSessionFilePath decodes file:// URIs and rejects unsafe schemes', () => {
  assert.equal(safeSessionFilePath('file:///Users/alice/repo/App.kt'), '/Users/alice/repo/App.kt');
  assert.equal(safeSessionFilePath('file:///Users/alice/my%20file.png#L10'), '/Users/alice/my file.png');
  assert.equal(safeSessionFilePath('~/artifacts/demo.png'), '~/artifacts/demo.png');
  assert.equal(safeSessionFilePath('apps/android-host/app/src/main/AndroidManifest.xml'), 'apps/android-host/app/src/main/AndroidManifest.xml');
  for (const rejected of [
    'javascript:alert(1)',
    'https://example.com/a.png',
    'data:text/plain,hi',
    'content://media/1',
    'intent://foo',
    '//evil.example/a',
    'file://remote.host/etc/passwd',
    'a\\b.kt',
  ]) {
    assert.equal(safeSessionFilePath(rejected), undefined, rejected);
  }
});

test('findFilePathLinks extracts bare workspace and home file paths without matching HTTP URLs', () => {
  const line = 'See https://example.com/apps/a.kt and ~/artifacts/08-demo.png, (apps/android-host/app/src/main/AndroidManifest.xml:12-24), timeline.css:42, App.kt#L10-L25.';
  const links = findFilePathLinks(line);
  assert.deepEqual(links.map((item) => item.file), [
    '~/artifacts/08-demo.png',
    'apps/android-host/app/src/main/AndroidManifest.xml:12-24',
    'timeline.css:42',
    'App.kt#L10-L25',
  ]);
  assert.equal(looksLikeFilePath('not-a-path'), false);
  assert.equal(looksLikeFilePath('timeline.css'), false);
  assert.equal(looksLikeFilePath('timeline.css:42-68'), true);
  assert.equal(looksLikeFilePath('apps/android-host/'), false);
});

test('linkWrappedUnderlinedFilePaths joins multi-line wrapped underlined file paths from Herdr', () => {
  const u = 'color:#79A8D8;text-decoration:underline';
  const lines = linkWrappedUnderlinedFilePaths([
    { spans: [{ text: '验收（见 ' }, { text: '~/canvas-private/artifacts/macos-', style: u }] },
    { spans: [{ text: 'showcase-cloud-sync-20261123/08-live-', style: u }] },
    { spans: [{ text: 'stream-dual-ingest.png', style: u }, { text: '），继续。' }] },
    { spans: [{ text: '权限 (' }, { text: 'apps/android-', style: u }] },
    { spans: [{ text: 'host/app/src/main/java/com/bytespost/canva', style: u }] },
    { spans: [{ text: 's/next/AndroidStreamManager.kt', style: u }, { text: ')' }] },
  ]);

  const expectedPng = '~/canvas-private/artifacts/macos-showcase-cloud-sync-20261123/08-live-stream-dual-ingest.png';
  assert.equal(lines[0].spans[1].file, expectedPng);
  assert.equal(lines[1].spans[0].file, expectedPng);
  assert.equal(lines[2].spans[0].file, expectedPng);
  assert.equal(lines[2].spans[1].file, undefined);

  const expectedKt = 'apps/android-host/app/src/main/java/com/bytespost/canvas/next/AndroidStreamManager.kt';
  assert.equal(lines[3].spans[1].file, expectedKt);
  assert.equal(lines[4].spans[0].file, expectedKt);
  assert.equal(lines[5].spans[0].file, expectedKt);
});

test('linkWrappedUnderlinedFilePaths joins Agy CLI hanging-indent wrapped paths and plain wrapped paths', () => {
  const u = 'color:#79A8D8;text-decoration:underline';
  const lines = linkWrappedUnderlinedFilePaths([
    { spans: [{ text: '  ' }, { text: '.gemini/antigravity-cli/brain/1a87b129-d00e-49d3-a928-6f392308f4a5/screenshots_v60/v60_01_look_arc', style: u }] },
    { spans: [{ text: '  ' }, { text: '_air_clear.png', style: u }, { text: ' 与' }] },
    { spans: [{ text: '  ' }, { text: '.gemini/antigravity-cli/brain/1a87b129-d00e-49d3-a928-6f392308f4a5/screenshots_v60/v60_02_look_arc', style: u }] },
    { spans: [{ text: '  ' }, { text: '_original.png', style: u }, { text: '。' }] },
    // Plain (non-underlined) wrapped path with hanging indent
    { spans: [{ text: '  详见 .gemini/antigravity-cli/brain/abc/screenshots/v60_03_look_' }] },
    { spans: [{ text: '  arc_plain.png，完成。' }] },
    // Wrapped underlined HTTPS URL with hanging indent
    { spans: [{ text: '  ' }, { text: 'https://example.com/docs/very-long-', style: u }] },
    { spans: [{ text: '  ' }, { text: 'guide/page.html', style: u }, { text: '。' }] },
  ]);

  const expected1 = '.gemini/antigravity-cli/brain/1a87b129-d00e-49d3-a928-6f392308f4a5/screenshots_v60/v60_01_look_arc_air_clear.png';
  const expected2 = '.gemini/antigravity-cli/brain/1a87b129-d00e-49d3-a928-6f392308f4a5/screenshots_v60/v60_02_look_arc_original.png';
  assert.equal(lines[0].spans[1].file, expected1);
  assert.equal(lines[1].spans[1].file, expected1);
  assert.equal(lines[1].spans[0].file, undefined);
  assert.equal(lines[1].spans[2].file, undefined);
  assert.equal(lines[2].spans[1].file, expected2);
  assert.equal(lines[3].spans[1].file, expected2);

  const expectedPlain = '.gemini/antigravity-cli/brain/abc/screenshots/v60_03_look_arc_plain.png';
  assert.equal(lines[4].spans.find((s) => s.file)?.file, expectedPlain);
  assert.equal(lines[5].spans.find((s) => s.file)?.file, expectedPlain);
  assert.equal(lines[5].spans.find((s) => s.file)?.text, 'arc_plain.png');

  assert.equal(lines[6].spans[1].href, 'https://example.com/docs/very-long-guide/page.html');
  assert.equal(lines[7].spans[1].href, 'https://example.com/docs/very-long-guide/page.html');
});
