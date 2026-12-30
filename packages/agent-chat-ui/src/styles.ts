/**
 * The conversation surface's styles, inlined so the shell ships one file and no
 * request leaves the WebView. Follows Codex's restrained editorial aesthetic:
 * neutral surfaces, borderless inline tool traces, crisp typography, and zero boxitis.
 */
export const TRANSCRIPT_CSS = `
:root {
  color-scheme: light dark;
  --tb-bg: #ffffff;
  --tb-surface: #f7f7f8;
  --tb-surface-hover: rgba(0, 0, 0, 0.045);
  --tb-surface-subtle: #f7f7f8;
  --tb-border: rgba(0, 0, 0, 0.08);
  --tb-text: #171717;
  --tb-muted: rgba(23, 23, 23, 0.56);
  --tb-muted-soft: rgba(23, 23, 23, 0.40);
  --tb-user: #f3f3f3;
  --tb-code-bg: rgba(0, 0, 0, 0.05);
  --tb-code-block: #f7f7f8;
  --tb-accent: #171717;
  --tb-link: #1d5fd6;
  --tb-error: #c0392b;
  --tb-error-bg: rgba(192, 57, 43, 0.07);
  --tb-error-border: rgba(192, 57, 43, 0.22);
  --tb-top-inset: 0px;
  --tb-bottom-inset: 0px;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --tb-bg: #171718;
    --tb-surface: #202022;
    --tb-surface-hover: rgba(255, 255, 255, 0.055);
    --tb-surface-subtle: rgba(255, 255, 255, 0.032);
    --tb-border: rgba(255, 255, 255, 0.085);
    --tb-text: #ececef;
    --tb-muted: rgba(236, 236, 239, 0.52);
    --tb-muted-soft: rgba(236, 236, 239, 0.36);
    --tb-user: #262628;
    --tb-code-bg: rgba(255, 255, 255, 0.07);
    --tb-code-block: #1e1e20;
    --tb-accent: #ececef;
    --tb-link: #7ab3ff;
    --tb-error: #ff8a7a;
    --tb-error-bg: rgba(255, 110, 96, 0.10);
    --tb-error-border: rgba(255, 138, 122, 0.24);
  }
}
:root[data-theme="dark"] {
  color-scheme: dark;
  --tb-bg: #171718;
  --tb-surface: #202022;
  --tb-surface-hover: rgba(255, 255, 255, 0.055);
  --tb-surface-subtle: rgba(255, 255, 255, 0.032);
  --tb-border: rgba(255, 255, 255, 0.085);
  --tb-text: #ececef;
  --tb-muted: rgba(236, 236, 239, 0.52);
  --tb-muted-soft: rgba(236, 236, 239, 0.36);
  --tb-user: #262628;
  --tb-code-bg: rgba(255, 255, 255, 0.07);
  --tb-code-block: #1e1e20;
  --tb-accent: #ececef;
  --tb-link: #7ab3ff;
  --tb-error: #ff8a7a;
  --tb-error-bg: rgba(255, 110, 96, 0.10);
  --tb-error-border: rgba(255, 138, 122, 0.24);
}
:root[data-theme="light"] { color-scheme: light; }

* { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
html, body { height: 100%; margin: 0; }
body {
  background: var(--tb-bg);
  color: var(--tb-text);
  font: 13.5px/1.62 -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Segoe UI Variable Text", "Microsoft YaHei UI", system-ui, sans-serif;
  -webkit-font-smoothing: antialiased;
  text-rendering: optimizeLegibility;
}
@media (pointer: coarse) {
  body { font-size: 15px; line-height: 1.62; }
}
.tb-scroll {
  height: 100%;
  overflow-y: auto;
  overflow-x: hidden;
  overflow-anchor: none;
  overscroll-behavior-y: contain;
  -webkit-overflow-scrolling: touch;
  padding: calc(16px + var(--tb-top-inset)) 16px calc(22px + var(--tb-bottom-inset));
}
.tb-earlier {
  display: block;
  margin: 0 auto 14px;
  padding: 5px 12px;
  border: 0;
  border-radius: 999px;
  background: transparent;
  color: var(--tb-muted);
  font: inherit;
  font-size: 12.5px;
  font-weight: 500;
  cursor: pointer;
}
.tb-earlier:active { background: var(--tb-surface-hover); }
.tb-earlier[hidden] { display: none; }
.tb-row { margin: 0 0 14px; content-visibility: auto; contain: layout style; contain-intrinsic-size: auto 56px; }
.tb-prose { white-space: pre-wrap; overflow-wrap: anywhere; }
.tb-user { display: flex; flex-direction: column; align-items: flex-end; margin: 4px 0 16px; }
.tb-user .tb-prose {
  max-width: 86%;
  background: var(--tb-user);
  border: 0;
  border-radius: 18px;
  padding: 10px 14px;
  line-height: 1.56;
}
.tb-assistant .tb-prose { padding: 1px 0; }
.tb-status { color: var(--tb-muted); font-size: 12.5px; border-left: 2px solid var(--tb-border); padding-left: 10px; }

/* Codex-style borderless inline tool trace (zero outer card, shadow, or decorative dot). */
.tb-tool-group {
  margin: 0 0 8px;
  border: 0;
  border-radius: 0;
  background: transparent;
  overflow: visible;
  contain-intrinsic-size: auto 28px;
}
.tb-tool-group-summary {
  cursor: pointer;
  padding: 3px 4px 3px 0;
  display: inline-flex;
  align-items: center;
  gap: 6px;
  max-width: 100%;
  border-radius: 6px;
  list-style: none;
  user-select: none;
  -webkit-user-select: none;
}
.tb-tool-group-summary::-webkit-details-marker { display: none; }
.tb-tool-group-summary:active { background: var(--tb-surface-hover); }
.tb-tool-group-indicator {
  display: none;
  flex: none;
}
.tb-tool-group[data-state="running"] .tb-tool-group-indicator {
  display: inline-block;
  width: 11px;
  height: 11px;
  border-radius: 50%;
  background: transparent;
  border: 1.5px solid var(--tb-muted);
  border-top-color: transparent;
  animation: tb-spin .8s linear infinite;
}
.tb-tool-group[data-state="failed"] .tb-tool-group-indicator {
  display: inline-block;
  width: 6px;
  height: 6px;
  border-radius: 50%;
  background: var(--tb-error);
}
.tb-tool-group-title {
  color: var(--tb-muted);
  font-size: 13px;
  font-weight: 500;
  white-space: nowrap;
  font-variant-numeric: tabular-nums;
}
.tb-tool-group[data-state="running"] .tb-tool-group-title { color: var(--tb-text); }
.tb-tool-group[data-state="failed"] .tb-tool-group-title { color: var(--tb-error); }
.tb-tool-group-meta {
  color: var(--tb-muted-soft);
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: 12px;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  min-width: 0;
}
.tb-tool-group-chevron {
  width: 5px;
  height: 5px;
  flex: none;
  margin-left: 1px;
  border-right: 1.4px solid var(--tb-muted-soft);
  border-bottom: 1.4px solid var(--tb-muted-soft);
  transform: rotate(-45deg);
  transition: transform 0.16s cubic-bezier(0.16, 1, 0.3, 1);
}
.tb-tool-group[open] > .tb-tool-group-summary .tb-tool-group-chevron { transform: rotate(45deg); }
.tb-tool-group-list {
  margin: 4px 0 4px 5px;
  padding-left: 12px;
  border-left: 1px solid var(--tb-border);
}

/* Borderless single tool row & flat rail-indented nested tool rows. */
.tb-tool {
  margin: 0 0 8px;
  border: 0;
  border-radius: 0;
  background: transparent;
  overflow: visible;
  contain-intrinsic-size: auto 26px;
}
.tb-tool.tb-tool-nested {
  margin: 0 0 2px;
}
.tb-tool[data-state="running"] .tb-tool-state { color: var(--tb-text); }
.tb-tool[data-state="unknown"] .tb-tool-state { color: var(--tb-muted-soft); }
.tb-tool > summary {
  cursor: pointer;
  padding: 3px 4px 3px 0;
  display: flex;
  gap: 7px;
  align-items: baseline;
  border-radius: 6px;
  list-style: none;
  user-select: none;
  -webkit-user-select: none;
}
.tb-tool > summary::-webkit-details-marker { display: none; }
.tb-tool > summary:active { background: var(--tb-surface-hover); }
.tb-tool-name { color: var(--tb-muted); font-weight: 500; font-size: 12.5px; white-space: nowrap; }
.tb-tool[data-state="failed"] .tb-tool-name { color: var(--tb-error); }
.tb-tool-summary {
  color: var(--tb-muted-soft);
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: 12px;
  flex: 1;
  min-width: 0;
}
.tb-tool-state { margin-left: auto; color: var(--tb-muted-soft); font-size: 11px; white-space: nowrap; }
.tb-tool-body {
  margin: 4px 0 6px 4px;
  padding: 8px 10px;
  border-radius: 9px;
  background: var(--tb-code-block);
  border: 1px solid var(--tb-border);
}
.tb-pre {
  margin: 0 0 8px;
  max-height: 280px;
  overflow: auto;
  white-space: pre-wrap;
  overflow-wrap: anywhere;
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: 12px;
  line-height: 1.5;
  color: var(--tb-text);
}
.tb-pre:last-child { margin-bottom: 0; }
.tb-pre-label { color: var(--tb-muted); font-size: 11px; font-weight: 500; margin: 0 0 3px; }
.tb-json { white-space: pre; overflow-x: auto; }
.tb-json-key { color: var(--tb-link); }
.tb-json-string { color: #2f7d4f; }
.tb-json-number, .tb-json-boolean, .tb-json-null { color: #a25b1e; }
.tb-json-punct { color: var(--tb-muted); }
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) .tb-json-string { color: #8fd3a5; }
  :root:not([data-theme="light"]) .tb-json-number,
  :root:not([data-theme="light"]) .tb-json-boolean,
  :root:not([data-theme="light"]) .tb-json-null { color: #e0b06a; }
}
:root[data-theme="dark"] .tb-json-string { color: #8fd3a5; }
:root[data-theme="dark"] .tb-json-number,
:root[data-theme="dark"] .tb-json-boolean,
:root[data-theme="dark"] .tb-json-null { color: #e0b06a; }
.tb-image { display: inline-flex; align-items: center; gap: 6px; border: 1px solid var(--tb-border); border-radius: 10px; padding: 5px 9px; background: var(--tb-surface); color: var(--tb-muted); font-size: 12px; }
.tb-image img { max-width: 260px; max-height: 200px; border-radius: 8px; display: block; }
.tb-notice { margin: 0 0 12px; padding: 8px 11px; border: 1px solid var(--tb-error-border); border-radius: 10px; background: var(--tb-error-bg); color: var(--tb-error); font-size: 12.5px; }
.tb-notice[hidden] { display: none; }
.tb-empty { color: var(--tb-muted); text-align: center; padding: 36px 14px; font-size: 13.5px; }

/* Subtle Codex-style monochrome activity pulse. */
.tb-working { display: flex; gap: 5px; align-items: center; height: 18px; padding-left: 1px; }
.tb-working-dot { width: 4.5px; height: 4.5px; border-radius: 50%; background: var(--tb-muted); animation: tb-wave 1.15s ease-in-out infinite; }
.tb-working-dot[data-index="1"] { animation-delay: .16s; opacity: .7; }
.tb-working-dot[data-index="2"] { animation-delay: .32s; opacity: .45; }
@keyframes tb-wave { 0%, 60%, 100% { opacity: .3; transform: translateY(0); } 30% { opacity: .95; transform: translateY(-2px); } }
.tb-tool[data-state="running"] .tb-tool-state::after { content: ""; display: inline-block; width: 9px; height: 9px; vertical-align: -1px; margin-left: 4px; border-radius: 50%; border: 1.5px solid var(--tb-muted); border-top-color: transparent; animation: tb-spin .8s linear infinite; }
@keyframes tb-spin { to { transform: rotate(360deg); } }
:root[data-hidden="1"] .tb-working-dot,
:root[data-hidden="1"] .tb-tool .tb-tool-state::after,
:root[data-hidden="1"] .tb-tool-group-indicator { animation: none; }
@media (prefers-reduced-motion: reduce) {
  .tb-working-dot, .tb-tool .tb-tool-state::after, .tb-tool-group-indicator { animation: none; }
  .tb-working-dot { opacity: .55; }
  .tb-tool-group-chevron { transition: none; }
}

/* The receipt for one send, on that send. Quiet inline caption, zero noisy pills. */
.tb-pending .tb-prose { opacity: .78; }
.tb-receipt { display: flex; gap: 6px; align-items: baseline; justify-content: flex-end; margin: 4px 2px 0 32px; font-size: 11.5px; color: var(--tb-muted); }
.tb-receipt-chip { white-space: nowrap; font-weight: 500; }
.tb-pending[data-state="observed"] .tb-receipt-chip { color: var(--tb-muted); }
.tb-pending[data-state="failed"] .tb-receipt-chip,
.tb-pending[data-state="uncertain"] .tb-receipt-chip { color: var(--tb-error); }
.tb-receipt-detail { overflow: hidden; text-overflow: ellipsis; }

/* Markdown. Clean editorial hierarchy; wide code/tables scroll inside their own container. */
.tb-assistant .tb-prose { white-space: normal; }
.tb-md-p { margin: 0 0 10px; white-space: pre-wrap; overflow-wrap: anywhere; }
.tb-md-p:last-child { margin-bottom: 0; }
.tb-md-h { margin: 16px 0 6px; font-size: 1.05em; font-weight: 600; line-height: 1.38; letter-spacing: -0.01em; }
.tb-md-h:first-child { margin-top: 0; }
.tb-md-list { margin: 0 0 10px; padding-left: 20px; }
.tb-md-list .tb-md-list { margin-bottom: 0; }
.tb-md-list li { margin: 3px 0; }
.tb-md-task { list-style: none; margin-left: -16px; }
.tb-md-check { margin-right: 5px; color: var(--tb-muted); }
.tb-md-quote { margin: 0 0 10px; padding: 2px 0 2px 11px; border-left: 2px solid var(--tb-border); color: var(--tb-muted); }
.tb-md-rule { border: 0; border-top: 1px solid var(--tb-border); margin: 14px 0; }
.tb-md-codewrap {
  margin: 0 0 10px;
  border: 1px solid var(--tb-border);
  border-radius: 10px;
  background: var(--tb-code-block);
  overflow: hidden;
}
.tb-md-code { margin: 0; padding: 10px 12px; max-height: 320px; overflow: auto; }
.tb-md-code code { white-space: pre; font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace; font-size: 12px; line-height: 1.55; }
.tb-md-inline-code {
  padding: 1.5px 5px;
  border-radius: 5px;
  background: var(--tb-code-bg);
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: .89em;
  overflow-wrap: anywhere;
}
.tb-md-link { color: var(--tb-link); text-decoration: none; border-bottom: 1px solid color-mix(in srgb, var(--tb-link) 38%, transparent); overflow-wrap: anywhere; }
.tb-md-tablewrap {
  margin: 0 0 12px;
  overflow-x: auto;
  border: 1px solid var(--tb-border);
  border-radius: 10px;
  background: var(--tb-code-block);
}
.tb-md-table { border-collapse: collapse; min-width: 100%; font-size: 12.5px; font-variant-numeric: tabular-nums; }
.tb-md-table th, .tb-md-table td { border-bottom: 1px solid var(--tb-border); padding: 7px 11px; text-align: left; white-space: nowrap; }
.tb-md-table th { background: var(--tb-surface-subtle); font-weight: 600; color: var(--tb-text); }
.tb-md-table tr:last-child td { border-bottom: 0; }
`;
