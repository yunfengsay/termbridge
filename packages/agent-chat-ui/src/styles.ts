/**
 * The conversation surface's styles, inlined so the shell ships one file and no
 * request leaves the WebView. Spacing stays compact to match TermBridge, and
 * every colour is a token that follows the system theme.
 */
export const TRANSCRIPT_CSS = `
:root {
  color-scheme: light dark;
  --tb-bg: #fbfbfd;
  --tb-surface: rgba(255, 255, 255, 0.78);
  --tb-surface-hover: rgba(255, 255, 255, 0.92);
  --tb-surface-subtle: rgba(15, 23, 42, 0.032);
  --tb-border: rgba(15, 23, 42, 0.09);
  --tb-border-top: rgba(255, 255, 255, 0.92);
  --tb-text: #15161b;
  --tb-muted: rgba(21, 22, 27, 0.56);
  --tb-user: rgba(37, 99, 235, 0.11);
  --tb-user-border: rgba(37, 99, 235, 0.17);
  --tb-code-bg: rgba(15, 23, 42, 0.055);
  --tb-accent: #2563eb;
  --tb-error: #c0392b;
  --tb-error-bg: rgba(192, 57, 43, 0.08);
  --tb-error-border: rgba(192, 57, 43, 0.24);
  --tb-glass-shadow: 0 1px 2px rgba(15, 23, 42, 0.04), 0 6px 18px rgba(15, 23, 42, 0.045);
  --tb-top-inset: 0px;
  --tb-bottom-inset: 0px;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --tb-bg: #161618;
    --tb-surface: rgba(255, 255, 255, 0.055);
    --tb-surface-hover: rgba(255, 255, 255, 0.085);
    --tb-surface-subtle: rgba(255, 255, 255, 0.03);
    --tb-border: rgba(255, 255, 255, 0.095);
    --tb-border-top: rgba(255, 255, 255, 0.15);
    --tb-text: #f2f2f7;
    --tb-muted: rgba(235, 235, 245, 0.55);
    --tb-user: rgba(74, 134, 255, 0.20);
    --tb-user-border: rgba(126, 174, 255, 0.24);
    --tb-code-bg: rgba(255, 255, 255, 0.075);
    --tb-accent: #6ea8ff;
    --tb-error: #ff8a7a;
    --tb-error-bg: rgba(255, 110, 96, 0.12);
    --tb-error-border: rgba(255, 138, 122, 0.28);
    --tb-glass-shadow: 0 1px 2px rgba(0, 0, 0, 0.28), 0 8px 20px rgba(0, 0, 0, 0.22);
  }
}
:root[data-theme="dark"] {
  color-scheme: dark;
  --tb-bg: #161618;
  --tb-surface: rgba(255, 255, 255, 0.055);
  --tb-surface-hover: rgba(255, 255, 255, 0.085);
  --tb-surface-subtle: rgba(255, 255, 255, 0.03);
  --tb-border: rgba(255, 255, 255, 0.095);
  --tb-border-top: rgba(255, 255, 255, 0.15);
  --tb-text: #f2f2f7;
  --tb-muted: rgba(235, 235, 245, 0.55);
  --tb-user: rgba(74, 134, 255, 0.20);
  --tb-user-border: rgba(126, 174, 255, 0.24);
  --tb-code-bg: rgba(255, 255, 255, 0.075);
  --tb-accent: #6ea8ff;
  --tb-error: #ff8a7a;
  --tb-error-bg: rgba(255, 110, 96, 0.12);
  --tb-error-border: rgba(255, 138, 122, 0.28);
  --tb-glass-shadow: 0 1px 2px rgba(0, 0, 0, 0.28), 0 8px 20px rgba(0, 0, 0, 0.22);
}
:root[data-theme="light"] { color-scheme: light; }

* { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
html, body { height: 100%; margin: 0; }
body {
  background: var(--tb-bg);
  color: var(--tb-text);
  font: 13.5px/1.6 -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Segoe UI Variable Text", "Microsoft YaHei UI", system-ui, sans-serif;
  -webkit-font-smoothing: antialiased;
  text-rendering: optimizeLegibility;
}
@media (pointer: coarse) {
  body { font-size: 14.5px; line-height: 1.62; }
}
.tb-scroll {
  height: 100%;
  overflow-y: auto;
  overflow-x: hidden;
  overflow-anchor: none;
  overscroll-behavior-y: contain;
  -webkit-overflow-scrolling: touch;
  padding: calc(12px + var(--tb-top-inset)) 15px calc(18px + var(--tb-bottom-inset));
}
.tb-earlier {
  display: block;
  margin: 0 auto 12px;
  padding: 5px 14px;
  border: 1px solid var(--tb-border);
  border-radius: 999px;
  background: var(--tb-surface);
  -webkit-backdrop-filter: saturate(160%) blur(16px);
  backdrop-filter: saturate(160%) blur(16px);
  box-shadow: inset 0 0.5px 0 var(--tb-border-top);
  color: var(--tb-muted);
  font: inherit;
  font-size: 12px;
  font-weight: 500;
  cursor: pointer;
}
.tb-earlier[hidden] { display: none; }
.tb-row { margin: 0 0 11px; content-visibility: auto; contain: layout style; contain-intrinsic-size: auto 64px; }
.tb-prose { white-space: pre-wrap; overflow-wrap: anywhere; }
.tb-user { display: flex; flex-direction: column; align-items: flex-end; }
.tb-user .tb-prose {
  max-width: 86%;
  background: var(--tb-user);
  border: 1px solid var(--tb-user-border);
  border-radius: 17px 17px 5px 17px;
  box-shadow: inset 0 0.5px 0 var(--tb-border-top);
  padding: 9px 13px;
}
.tb-assistant .tb-prose { padding: 2px 1px; }
.tb-status { color: var(--tb-muted); font-size: 12px; border-left: 2px solid var(--tb-border); padding-left: 10px; }

/* Frosted batch tool group (2+ consecutive tool calls folded into one clean glass bar). */
.tb-tool-group {
  border: 1px solid var(--tb-border);
  border-radius: 13px;
  background: var(--tb-surface);
  -webkit-backdrop-filter: saturate(165%) blur(18px);
  backdrop-filter: saturate(165%) blur(18px);
  box-shadow: inset 0 0.5px 0 var(--tb-border-top), var(--tb-glass-shadow);
  overflow: hidden;
  contain-intrinsic-size: auto 42px;
}
.tb-tool-group[data-state="failed"] { border-color: var(--tb-error-border); background: var(--tb-error-bg); }
.tb-tool-group-summary {
  cursor: pointer;
  padding: 9px 12px;
  display: flex;
  align-items: center;
  gap: 8px;
  list-style: none;
  user-select: none;
  -webkit-user-select: none;
}
.tb-tool-group-summary::-webkit-details-marker { display: none; }
.tb-tool-group-summary:active { background: var(--tb-surface-hover); }
.tb-tool-group-indicator {
  width: 7px;
  height: 7px;
  border-radius: 50%;
  flex: none;
  background: var(--tb-muted);
  opacity: 0.65;
}
.tb-tool-group[data-state="running"] .tb-tool-group-indicator {
  width: 11px;
  height: 11px;
  background: transparent;
  opacity: 1;
  border: 1.5px solid var(--tb-accent);
  border-top-color: transparent;
  animation: tb-spin .8s linear infinite;
}
.tb-tool-group[data-state="failed"] .tb-tool-group-indicator { background: var(--tb-error); opacity: 1; }
.tb-tool-group-title {
  color: var(--tb-text);
  font-size: 13px;
  font-weight: 500;
  white-space: nowrap;
  font-variant-numeric: tabular-nums;
}
.tb-tool-group[data-state="failed"] .tb-tool-group-title { color: var(--tb-error); }
.tb-tool-group-meta {
  color: var(--tb-muted);
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: 11.5px;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  min-width: 0;
  flex: 1;
}
.tb-tool-group-chevron {
  width: 6px;
  height: 6px;
  flex: none;
  margin-left: 2px;
  border-right: 1.5px solid var(--tb-muted);
  border-bottom: 1.5px solid var(--tb-muted);
  transform: rotate(-45deg);
  transition: transform 0.18s cubic-bezier(0.16, 1, 0.3, 1);
}
.tb-tool-group[open] > .tb-tool-group-summary .tb-tool-group-chevron { transform: rotate(45deg); }
.tb-tool-group-list { border-top: 1px solid var(--tb-border); }

/* Standalone single tool card & flat hairline-separated nested tool rows (no boxitis). */
.tb-tool {
  border: 1px solid var(--tb-border);
  border-radius: 12px;
  background: var(--tb-surface);
  -webkit-backdrop-filter: saturate(165%) blur(18px);
  backdrop-filter: saturate(165%) blur(18px);
  box-shadow: inset 0 0.5px 0 var(--tb-border-top), var(--tb-glass-shadow);
  overflow: hidden;
  contain-intrinsic-size: auto 38px;
}
.tb-tool.tb-tool-nested {
  margin: 0;
  border: 0;
  border-top: 1px solid var(--tb-border);
  border-radius: 0;
  background: transparent;
  -webkit-backdrop-filter: none;
  backdrop-filter: none;
  box-shadow: none;
}
.tb-tool.tb-tool-nested:first-child { border-top: 0; }
.tb-tool[data-state="failed"] { border-color: var(--tb-error-border); background: var(--tb-error-bg); }
.tb-tool[data-state="running"] .tb-tool-state { color: var(--tb-accent); }
.tb-tool[data-state="unknown"] .tb-tool-state { color: var(--tb-muted); font-style: italic; }
.tb-tool > summary {
  cursor: pointer;
  padding: 7.5px 12px;
  display: flex;
  gap: 8px;
  align-items: baseline;
  list-style: none;
  user-select: none;
  -webkit-user-select: none;
}
.tb-tool > summary::-webkit-details-marker { display: none; }
.tb-tool > summary:active { background: var(--tb-surface-hover); }
.tb-tool-name { color: var(--tb-accent); font-weight: 600; font-size: 12.5px; white-space: nowrap; }
.tb-tool[data-state="failed"] .tb-tool-name { color: var(--tb-error); }
.tb-tool-summary {
  color: var(--tb-muted);
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: 12px;
  flex: 1;
  min-width: 0;
}
.tb-tool-state { margin-left: auto; color: var(--tb-muted); font-size: 11px; white-space: nowrap; }
.tb-tool-body { border-top: 1px solid var(--tb-border); padding: 9px 12px; background: var(--tb-surface-subtle); }
.tb-pre {
  margin: 0 0 8px;
  max-height: 300px;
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
.tb-json-key { color: var(--tb-accent); }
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
.tb-notice { margin: 0 0 10px; padding: 8px 11px; border: 1px solid var(--tb-error-border); border-radius: 10px; background: var(--tb-error-bg); color: var(--tb-error); font-size: 12px; }
.tb-notice[hidden] { display: none; }
.tb-empty { color: var(--tb-muted); text-align: center; padding: 36px 14px; font-size: 13.5px; }

/* The Agent is working. No text, ~18dp tall, and it stops the moment the
   status says so — it never stands in for a connection or a send receipt. */
.tb-working { display: flex; gap: 5px; align-items: center; height: 20px; padding-left: 2px; }
.tb-working-dot { width: 5px; height: 5px; border-radius: 50%; background: var(--tb-accent); animation: tb-wave 1.1s ease-in-out infinite; }
.tb-working-dot[data-index="1"] { animation-delay: .15s; background: color-mix(in srgb, var(--tb-accent) 68%, var(--tb-muted)); }
.tb-working-dot[data-index="2"] { animation-delay: .3s; background: color-mix(in srgb, var(--tb-accent) 36%, var(--tb-muted)); }
@keyframes tb-wave { 0%, 60%, 100% { opacity: .35; transform: translateY(0); } 30% { opacity: 1; transform: translateY(-3px); } }
.tb-tool[data-state="running"] .tb-tool-state::after { content: ""; display: inline-block; width: 10px; height: 10px; vertical-align: -1px; border-radius: 50%; border: 1.5px solid var(--tb-accent); border-top-color: transparent; animation: tb-spin .8s linear infinite; }
@keyframes tb-spin { to { transform: rotate(360deg); } }
:root[data-hidden="1"] .tb-working-dot,
:root[data-hidden="1"] .tb-tool .tb-tool-state::after,
:root[data-hidden="1"] .tb-tool-group-indicator { animation: none; }
@media (prefers-reduced-motion: reduce) {
  .tb-working-dot, .tb-tool .tb-tool-state::after, .tb-tool-group-indicator { animation: none; }
  .tb-working-dot { opacity: .6; }
  .tb-tool-group-chevron { transition: none; }
}

/* The receipt for one send, on that send. Never in the shared status strip. */
.tb-pending .tb-prose { opacity: .78; }
.tb-receipt { display: flex; gap: 6px; align-items: baseline; justify-content: flex-end; margin: 4px 0 0 32px; font-size: 11px; color: var(--tb-muted); }
.tb-receipt-chip { border: 1px solid var(--tb-border); border-radius: 999px; padding: 1px 7px; white-space: nowrap; }
.tb-pending[data-state="observed"] .tb-receipt-chip { border-color: var(--tb-accent); color: var(--tb-accent); }
.tb-pending[data-state="failed"] .tb-receipt-chip,
.tb-pending[data-state="uncertain"] .tb-receipt-chip { border-color: var(--tb-error); color: var(--tb-error); }
.tb-receipt-detail { overflow: hidden; text-overflow: ellipsis; }

/* Markdown. Long lines and wide tables scroll inside their own box: the
   conversation column never widens, so the page has no horizontal scroll. */
.tb-assistant .tb-prose { white-space: normal; }
.tb-md-p { margin: 0 0 8px; white-space: pre-wrap; overflow-wrap: anywhere; }
.tb-md-p:last-child { margin-bottom: 0; }
.tb-md-h { margin: 14px 0 6px; font-size: 1.06em; font-weight: 600; line-height: 1.38; letter-spacing: -0.01em; }
.tb-md-h:first-child { margin-top: 0; }
.tb-md-list { margin: 0 0 8px; padding-left: 20px; }
.tb-md-list .tb-md-list { margin-bottom: 0; }
.tb-md-list li { margin: 2px 0; }
.tb-md-task { list-style: none; margin-left: -16px; }
.tb-md-check { margin-right: 5px; color: var(--tb-muted); }
.tb-md-quote { margin: 0 0 8px; padding: 2px 0 2px 10px; border-left: 2px solid var(--tb-border); color: var(--tb-muted); }
.tb-md-rule { border: 0; border-top: 1px solid var(--tb-border); margin: 12px 0; }
.tb-md-codewrap {
  margin: 0 0 9px;
  border: 1px solid var(--tb-border);
  border-radius: 11px;
  background: var(--tb-surface);
  box-shadow: inset 0 0.5px 0 var(--tb-border-top);
  overflow: hidden;
}
.tb-md-code { margin: 0; padding: 9px 11px; max-height: 320px; overflow: auto; }
.tb-md-code code { white-space: pre; font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace; font-size: 12px; line-height: 1.5; }
.tb-md-inline-code {
  padding: 1px 5px;
  border-radius: 5px;
  background: var(--tb-code-bg);
  font-family: ui-monospace, "SF Mono", "Cascadia Mono", Menlo, monospace;
  font-size: .90em;
  overflow-wrap: anywhere;
}
.tb-md-link { color: var(--tb-accent); text-decoration: none; border-bottom: 1px solid color-mix(in srgb, var(--tb-accent) 40%, transparent); overflow-wrap: anywhere; }
.tb-md-tablewrap {
  margin: 0 0 10px;
  overflow-x: auto;
  border: 1px solid var(--tb-border);
  border-radius: 12px;
  background: var(--tb-surface);
  box-shadow: inset 0 0.5px 0 var(--tb-border-top);
}
.tb-md-table { border-collapse: collapse; min-width: 100%; font-size: 12.5px; font-variant-numeric: tabular-nums; }
.tb-md-table th, .tb-md-table td { border-bottom: 1px solid var(--tb-border); padding: 7px 11px; text-align: left; white-space: nowrap; }
.tb-md-table th { background: var(--tb-surface-subtle); font-weight: 600; color: var(--tb-text); }
.tb-md-table tr:last-child td { border-bottom: 0; }
.tb-md-table [data-align="right"] { text-align: right; }
.tb-md-table [data-align="center"] { text-align: center; }
`;
