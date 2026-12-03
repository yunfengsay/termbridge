import { hostname, platform } from 'node:os';

/**
 * Resolves the human-readable node label broadcast by Node Relay in `relay_topology`.
 * Explicit `TB_RELAY_NAME` always wins; otherwise reports `<OS> · <hostname>` (e.g. `Linux · ecs-hk-01`)
 * so desktop/mobile topology views can identify the relay machine without changing the wire schema.
 */
export function resolveRelayDisplayName(
  envName: string | undefined = process.env.TB_RELAY_NAME,
  osPlatform: string = platform(),
  host: string = hostname(),
): string {
  const explicit = envName?.trim();
  if (explicit) return explicit;
  const osLabel =
    osPlatform === 'linux' ? 'Linux' :
    osPlatform === 'darwin' ? 'macOS' :
    osPlatform === 'win32' ? 'Windows' :
    osPlatform;
  const cleanHost = host.trim().replace(/\.local$/i, '');
  return cleanHost ? `${osLabel} · ${cleanHost}` : `${osLabel} Relay`;
}
