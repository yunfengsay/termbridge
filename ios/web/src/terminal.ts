import { FitAddon } from '@xterm/addon-fit';
import { Terminal, type ITheme } from '@xterm/xterm';
import '@xterm/xterm/css/xterm.css';
import { createMobileTranscriptController } from '../../../packages/mobile-terminal/src/mobile-transcript';
import {
  createKineticScroller,
  dispatchWheelDelta,
} from '../../../packages/mobile-terminal/src/touch-scroll';
import { installBareHttpLinkProvider, openSafeExternalLink } from '../../../packages/mobile-terminal/src/terminal-links';

interface TerminalThemeConfig {
  isDark: boolean;
  background: string;
  foreground: string;
  scrollbar: string;
  selection: string;
  surfaceTint: string;
  mutedInk: string;
  xterm: ITheme;
}

declare global {
  interface Window {
    TermbridgeNative?: {
      onReady(cols: number, rows: number): void;
      onData(data: string): void;
      onBinary(base64: string): void;
      onResize(cols: number, rows: number): void;
      onTitle(title: string): void;
      onCopy(text: string): void;
      onBell(): void;
      onTranscriptResync(revision: number, lines?: number): void;
      onOpenLink(url: string): void;
      onOpenFile(path: string): void;
      onInputMode(bracketedPaste: boolean): void;
    };
    Termbridge?: {
      writeBase64(base64: string): void;
      applyMobileSnapshot(revision: number, payloadBase64: string, hasMore?: boolean): void;
      applyMobilePatch(baseRevision: number, revision: number, payloadBase64: string): void;
      setTheme(theme: TerminalThemeConfig): void;
      focus(): void;
      fit(): void;
      reset(): void;
      copySelection(): void;
      paste(text: string): void;
      beginScroll(clientX: number, clientY: number): void;
      scrollByPixels(deltaY: number, clientX: number, clientY: number): void;
      endScroll(velocityY: number): void;
      cancelScroll(): void;
    };
  }
}

const openExternalLink = (href: string): void => window.TermbridgeNative?.onOpenLink(href);
const openFileLink = (path: string): void => window.TermbridgeNative?.onOpenFile(path);

const terminal = new Terminal({
  allowProposedApi: false,
  convertEol: false,
  cursorBlink: true,
  cursorStyle: 'block',
  drawBoldTextInBrightColors: true,
  fontFamily: "'Roboto Mono', 'Noto Sans Mono CJK SC', monospace",
  fontSize: 14,
  fontWeight: '400',
  fontWeightBold: '700',
  letterSpacing: 0,
  lineHeight: 1.08,
  linkHandler: {
    activate: (_event, href) => openSafeExternalLink(href, openExternalLink, openFileLink),
  },
  minimumContrastRatio: 2.5,
  rightClickSelectsWord: true,
  scrollback: 10_000,
  // Touch momentum is driven by the shared kinetic scroller one frame at a time.
  smoothScrollDuration: 0,
  theme: {
    background: '#0D100E',
    foreground: '#DDE5DB',
    cursor: '#91C39A',
    cursorAccent: '#0D100E',
    selectionBackground: '#45624B99',
    selectionInactiveBackground: '#34473A88',
    black: '#151A16',
    red: '#E06C65',
    green: '#91C39A',
    yellow: '#D8B26E',
    blue: '#79A8D8',
    magenta: '#C792C7',
    cyan: '#76C7C0',
    white: '#DDE5DB',
    brightBlack: '#657066',
    brightRed: '#F08A82',
    brightGreen: '#B0D9B6',
    brightYellow: '#E8CA8C',
    brightBlue: '#9ABFE4',
    brightMagenta: '#D9A8D8',
    brightCyan: '#9BDCD5',
    brightWhite: '#F6FAF5',
  },
});

const fitAddon = new FitAddon();
terminal.onWriteParsed(() => window.TermbridgeNative?.onInputMode(terminal.modes.bracketedPasteMode));
terminal.loadAddon(fitAddon);
installBareHttpLinkProvider(terminal, openExternalLink, openFileLink);

const host = document.getElementById('terminal');
if (!host) throw new Error('terminal mount is missing');
const transcript = document.getElementById('mobile-transcript');
if (!transcript) throw new Error('mobile transcript mount is missing');
terminal.open(host);
const wheelTarget = terminal.element?.querySelector<HTMLElement>('.xterm-screen');
if (!wheelTarget) throw new Error('terminal wheel target is missing');
let scrollCoordinates = { clientX: 0, clientY: 0 };
const structuredTranscript = createMobileTranscriptController(host, transcript, (revision) => {
  window.TermbridgeNative?.onTranscriptResync(revision ?? -1);
}, openExternalLink, openFileLink, (targetLines) => {
  window.TermbridgeNative?.onTranscriptResync(-1, targetLines);
});
const kineticScroller = createKineticScroller((deltaY) => {
  if (structuredTranscript.active) {
    const prevTop = transcript.scrollTop;
    transcript.scrollTop += deltaY;
    if (deltaY < 0 && (transcript.scrollTop <= 64 || prevTop <= 4)) {
      structuredTranscript.maybeLoadEarlier(prevTop <= 4 && deltaY < -2);
    }
  } else {
    dispatchWheelDelta(wheelTarget, { ...scrollCoordinates, deltaY });
  }
});

terminal.onData((data) => window.TermbridgeNative?.onData(data));
terminal.onBinary((data) => {
  const bytes = Uint8Array.from(data, (char) => char.charCodeAt(0) & 0xff);
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  window.TermbridgeNative?.onBinary(btoa(binary));
});
terminal.onResize(({ cols, rows }) => window.TermbridgeNative?.onResize(cols, rows));
terminal.onTitleChange((title) => window.TermbridgeNative?.onTitle(title));
terminal.onBell(() => window.TermbridgeNative?.onBell());

let resizeTimer: number | undefined;
function fit(): void {
  window.clearTimeout(resizeTimer);
  resizeTimer = window.setTimeout(() => {
    try {
      fitAddon.fit();
    } catch {
      // A transient zero-sized viewport while the mobile keyboard animates.
    }
  }, 40);
}

new ResizeObserver(fit).observe(host);
window.visualViewport?.addEventListener('resize', fit);
window.addEventListener('resize', fit);

let activeTheme: TerminalThemeConfig = {
  isDark: true,
  background: '#1E222A',
  foreground: '#E8EDF5',
  scrollbar: '#525C6E',
  selection: 'rgba(110, 180, 255, 0.30)',
  surfaceTint: 'rgba(255, 255, 255, 0.08)',
  mutedInk: '#6B7280',
  xterm: {
    background: '#1E222A',
    foreground: '#E8EDF5',
    cursor: '#6EB4FF',
    cursorAccent: '#1E222A',
    selectionBackground: '#6EB4FF4D',
    selectionInactiveBackground: '#6EB4FF2E',
  },
};

function parseCssColor(raw: string): [number, number, number] | null {
  const trimmed = raw.trim();
  const hex = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(trimmed);
  if (hex) {
    const h = hex[1];
    if (h.length === 3) {
      return [parseInt(h[0] + h[0], 16), parseInt(h[1] + h[1], 16), parseInt(h[2] + h[2], 16)];
    }
    return [parseInt(h.slice(0, 2), 16), parseInt(h.slice(2, 4), 16), parseInt(h.slice(4, 6), 16)];
  }
  const rgb = /^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/i.exec(trimmed);
  if (rgb) return [Number(rgb[1]), Number(rgb[2]), Number(rgb[3])];
  return null;
}

function relativeLuminance(r: number, g: number, b: number): number {
  const lin = (c: number) => {
    const s = c / 255;
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
}

function harmonizeLightForeground(raw: string, bgLum: number, fallbackInk: string, mutedInk: string): string {
  const rgb = parseCssColor(raw);
  if (!rgb) return raw;
  let [r, g, b] = rgb;
  const maxC = Math.max(r, g, b);
  const minC = Math.min(r, g, b);
  const chroma = maxC - minC;
  const lum = relativeLuminance(r, g, b);
  const contrast = (Math.max(bgLum, lum) + 0.05) / (Math.min(bgLum, lum) + 0.05);
  if (contrast >= 5.2 && lum < bgLum) return raw;
  // Near-neutral pale grays/whites (e.g. ANSI white/brightWhite on dark) map cleanly to crisp dark/muted ink.
  if (chroma < 22) {
    return lum >= 0.45 ? fallbackInk : mutedInk;
  }
  // Saturated pastel ANSI hues (green/yellow/cyan/blue/magenta/red) get deepened while keeping hue crisp.
  const mean = (r + g + b) / 3;
  r = Math.min(255, Math.max(0, mean + (r - mean) * 1.25));
  g = Math.min(255, Math.max(0, mean + (g - mean) * 1.25));
  b = Math.min(255, Math.max(0, mean + (b - mean) * 1.25));
  let scale = 0.85;
  for (let step = 0; step < 12; step += 1) {
    const sr = Math.round(r * scale);
    const sg = Math.round(g * scale);
    const sb = Math.round(b * scale);
    const sLum = relativeLuminance(sr, sg, sb);
    const sContrast = (bgLum + 0.05) / (sLum + 0.05);
    if (sContrast >= 5.5) {
      return `rgb(${sr},${sg},${sb})`;
    }
    scale *= 0.82;
  }
  return fallbackInk;
}

function harmonizeLightStyle(origStyle: string, theme: TerminalThemeConfig): string {
  const bgRgb = parseCssColor(theme.background) ?? [247, 249, 252];
  const bgLum = relativeLuminance(bgRgb[0], bgRgb[1], bgRgb[2]);
  const parts = origStyle.split(';').map((s) => s.trim()).filter(Boolean);
  const updated: string[] = [];
  for (const part of parts) {
    const colon = part.indexOf(':');
    if (colon <= 0) { updated.push(part); continue; }
    const prop = part.slice(0, colon).trim().toLowerCase();
    const val = part.slice(colon + 1).trim();
    if (prop === 'color') {
      updated.push(`color:${harmonizeLightForeground(val, bgLum, theme.foreground, theme.mutedInk)}`);
    } else if (prop === 'background' || prop === 'background-color') {
      const rgb = parseCssColor(val);
      if (rgb) {
        const lum = relativeLuminance(rgb[0], rgb[1], rgb[2]);
        const chroma = Math.max(rgb[0], rgb[1], rgb[2]) - Math.min(rgb[0], rgb[1], rgb[2]);
        if (lum < 0.22 && chroma < 32) {
          updated.push(`${prop}:${theme.surfaceTint}`);
        } else if (lum < 0.20) {
          updated.push(`${prop}:rgba(${rgb[0]},${rgb[1]},${rgb[2]},0.16)`);
        } else {
          updated.push(part);
        }
      } else {
        updated.push(part);
      }
    } else {
      updated.push(part);
    }
  }
  return updated.join(';');
}

function harmonizeTranscriptColors(): void {
  const styled = transcript.querySelectorAll<HTMLElement>('[style], [data-tb-orig-style]');
  for (const el of styled) {
    if (el.dataset.tbOrigStyle === undefined) {
      el.dataset.tbOrigStyle = el.getAttribute('style') ?? '';
    }
    const orig = el.dataset.tbOrigStyle;
    if (!orig) continue;
    if (activeTheme.isDark) {
      if (el.getAttribute('style') !== orig) el.setAttribute('style', orig);
    } else {
      const next = harmonizeLightStyle(orig, activeTheme);
      if (el.getAttribute('style') !== next) el.setAttribute('style', next);
    }
  }
}

function applyTheme(theme: TerminalThemeConfig): void {
  activeTheme = theme;
  const root = document.documentElement;
  root.dataset.theme = theme.isDark ? 'dark' : 'light';
  root.style.setProperty('--tb-bg', theme.background);
  root.style.setProperty('--tb-fg', theme.foreground);
  root.style.setProperty('--tb-scrollbar', theme.scrollbar);
  root.style.setProperty('--tb-selection', theme.selection);
  terminal.options.minimumContrastRatio = theme.isDark ? 2.5 : 4.5;
  terminal.options.theme = theme.xterm;
  harmonizeTranscriptColors();
}

window.Termbridge = {
  writeBase64(base64: string): void {
    const binary = atob(base64);
    if (structuredTranscript.active && binary.startsWith('\x1b[3J\x1b[2J\x1b[H')) {
      structuredTranscript.reset();
    }
    const bytes = new Uint8Array(binary.length);
    for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
    terminal.write(bytes);
  },
  applyMobileSnapshot(revision, payloadBase64, hasMore): void {
    structuredTranscript.applySnapshot(revision, payloadBase64, hasMore);
    if (!activeTheme.isDark) harmonizeTranscriptColors();
  },
  applyMobilePatch(baseRevision, revision, payloadBase64): void {
    structuredTranscript.applyPatch(baseRevision, revision, payloadBase64);
    if (!activeTheme.isDark) harmonizeTranscriptColors();
  },
  setTheme(theme: TerminalThemeConfig): void {
    applyTheme(theme);
  },
  focus(): void {
    terminal.focus();
  },
  fit,
  reset(): void {
    kineticScroller.cancel();
    structuredTranscript.reset();
    terminal.reset();
    terminal.clear();
  },
  copySelection(): void {
    const selection = structuredTranscript.active ? window.getSelection()?.toString() : terminal.getSelection();
    if (selection) window.TermbridgeNative?.onCopy(selection);
  },
  paste(text: string): void {
    terminal.paste(text);
    terminal.focus();
  },
  beginScroll(clientX: number, clientY: number): void {
    scrollCoordinates = { clientX, clientY };
    kineticScroller.begin();
  },
  scrollByPixels(deltaY: number, clientX: number, clientY: number): void {
    scrollCoordinates = { clientX, clientY };
    kineticScroller.move(deltaY);
  },
  endScroll(velocityY: number): void {
    kineticScroller.fling(velocityY);
  },
  cancelScroll(): void {
    kineticScroller.cancel();
  },
};

requestAnimationFrame(() => {
  fitAddon.fit();
  terminal.focus();
  window.TermbridgeNative?.onReady(terminal.cols, terminal.rows);
});
