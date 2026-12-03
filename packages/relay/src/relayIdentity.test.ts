import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { resolveRelayDisplayName } from './relayIdentity.js';

describe('resolveRelayDisplayName', () => {
  it('prefers explicit TB_RELAY_NAME when provided', () => {
    assert.equal(resolveRelayDisplayName('  HK Production Relay  ', 'linux', 'ecs-01'), 'HK Production Relay');
  });

  it('formats Linux server nodes as Linux · hostname', () => {
    assert.equal(resolveRelayDisplayName('', 'linux', 'ubuntu-hk-01'), 'Linux · ubuntu-hk-01');
  });

  it('formats macOS nodes and strips trailing .local', () => {
    assert.equal(resolveRelayDisplayName(undefined, 'darwin', 'studio-mac-mini.local'), 'macOS · studio-mac-mini');
  });

  it('formats Windows nodes and falls back when hostname is empty', () => {
    assert.equal(resolveRelayDisplayName(undefined, 'win32', 'WORKSTATION-01'), 'Windows · WORKSTATION-01');
    assert.equal(resolveRelayDisplayName(undefined, 'linux', '   '), 'Linux Relay');
  });
});
