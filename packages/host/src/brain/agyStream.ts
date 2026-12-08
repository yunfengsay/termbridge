/**
 * Pure stream-json formatter for `agy --output-format stream-json -p` background worker sessions.
 * Renders real-time model init, tool/step progress, and streaming text deltas to the PTY so
 * viewers never stare at a silent blank screen, while persisting the clean final reply to
 * `TB_BRAIN_RESULT` for Global Brain completion pickup.
 */

export interface AgyStreamState {
  streamedText: string;
  finalResponse?: string;
  lastStepKey?: string;
  wroteDeltaLine: boolean;
}

export function createAgyStreamState(): AgyStreamState {
  return { streamedText: '', wroteDeltaLine: false };
}

export function formatAgyStreamLine(line: string, state: AgyStreamState): string {
  const trimmed = line.trim();
  if (!trimmed) return '';
  if (!trimmed.startsWith('{')) {
    state.streamedText += (state.streamedText ? '\n' : '') + trimmed;
    return `${trimmed}\n`;
  }
  let parsed: Record<string, unknown>;
  try {
    parsed = JSON.parse(trimmed) as Record<string, unknown>;
  } catch {
    state.streamedText += (state.streamedText ? '\n' : '') + trimmed;
    return `${trimmed}\n`;
  }

  const event = typeof parsed.event === 'string' ? parsed.event : '';
  if (event === 'init') {
    const init = (parsed.init ?? {}) as Record<string, unknown>;
    const model = typeof init.model === 'string' ? init.model : 'agy';
    const cwd = typeof init.cwd === 'string' ? init.cwd : '';
    return `\x1b[2m[agy] 模型: ${model}${cwd ? ` · ${cwd}` : ''}\x1b[0m\n\n`;
  }

  if (event === 'step_update') {
    const step = (parsed.step_update ?? {}) as Record<string, unknown>;
    const stepType = typeof step.step_type === 'string' ? step.step_type : '';
    const stepState = typeof step.state === 'string' ? step.state : '';
    const textDelta = typeof step.text_delta === 'string' ? step.text_delta : '';
    const stepIndex = typeof step.step_index === 'number' ? step.step_index : -1;

    if (textDelta) {
      state.streamedText += textDelta;
      state.wroteDeltaLine = !textDelta.endsWith('\n');
      return textDelta;
    }

    if (!stepType || stepType === 'user_input' || stepType === 'system_message' || stepType === 'agent_response') {
      return '';
    }

    const prefix = state.wroteDeltaLine ? '\n' : '';
    const stepKey = `${stepIndex}:${stepType}:${stepState}`;
    if (stepKey === state.lastStepKey) return '';
    state.lastStepKey = stepKey;

    if (stepState === 'ACTIVE') {
      state.wroteDeltaLine = false;
      return `${prefix}\x1b[2m▶ ${stepType}…\x1b[0m\n`;
    }
    if (stepState === 'DONE') {
      const duration = typeof step.duration_seconds === 'number' && Number.isFinite(step.duration_seconds)
        ? ` (${step.duration_seconds.toFixed(1)}s)`
        : '';
      state.wroteDeltaLine = false;
      return `${prefix}\x1b[2m✓ ${stepType}${duration}\x1b[0m\n`;
    }
    return '';
  }

  if (event === 'result') {
    const result = (parsed.result ?? {}) as Record<string, unknown>;
    const response = typeof result.response === 'string' ? result.response : '';
    if (response) state.finalResponse = response;
    const duration = typeof result.duration_seconds === 'number' && Number.isFinite(result.duration_seconds)
      ? ` (${result.duration_seconds.toFixed(1)}s)`
      : '';
    let out = '';
    if (response && !state.streamedText.trim()) {
      out += response.endsWith('\n') ? response : `${response}\n`;
    } else if (state.wroteDeltaLine) {
      out += '\n';
    }
    state.wroteDeltaLine = false;
    return `${out}\n\x1b[2m[agy] 已完成${duration}\x1b[0m\n`;
  }

  return '';
}

export function finalizeAgyStreamResult(state: AgyStreamState): string {
  return (state.finalResponse ?? state.streamedText).trim();
}

/**
 * Self-contained Node script passed via `TB_BRAIN_AGY_FORMATTER` so `resolveBrainAgent` works
 * identically in `tsx` dev mode and single-file `dist/host.js` builds without external file paths.
 */
export const AGY_STREAM_FORMATTER_SCRIPT = [
  "const fs=require('node:fs'),rl=require('node:readline');",
  "const outPath=process.env.TB_BRAIN_RESULT||'';",
  "let streamed='',finalResp='',lastKey='',needNl=false;",
  "process.stdout.write('\\x1b[1;36m[agy]\\x1b[0m 任务已启动，正在思考并调用工具…\\n');",
  "const i=rl.createInterface({input:process.stdin,crlfDelay:Infinity});",
  "i.on('line',raw=>{",
  "  const t=raw.trim();if(!t)return;",
  "  if(!t.startsWith('{')){streamed+=(streamed?'\\n':'')+t;process.stdout.write(t+'\\n');return;}",
  "  let p;try{p=JSON.parse(t);}catch{streamed+=(streamed?'\\n':'')+t;process.stdout.write(t+'\\n');return;}",
  "  const ev=p.event||'';",
  "  if(ev==='init'){const d=p.init||{};process.stdout.write('\\x1b[2m[agy] 模型: '+(d.model||'agy')+(d.cwd?' · '+d.cwd:'')+'\\x1b[0m\\n\\n');return;}",
  "  if(ev==='step_update'){",
  "    const s=p.step_update||{};",
  "    if(typeof s.text_delta==='string'&&s.text_delta){streamed+=s.text_delta;needNl=!s.text_delta.endsWith('\\n');process.stdout.write(s.text_delta);return;}",
  "    const st=s.step_type||'';if(!st||st==='user_input'||st==='system_message'||st==='agent_response')return;",
  "    const key=s.step_index+':'+st+':'+s.state;if(key===lastKey)return;lastKey=key;",
  "    const pre=needNl?'\\n':'';needNl=false;",
  "    if(s.state==='ACTIVE')process.stdout.write(pre+'\\x1b[2m▶ '+st+'…\\x1b[0m\\n');",
  "    else if(s.state==='DONE'){const dur=typeof s.duration_seconds==='number'?' ('+s.duration_seconds.toFixed(1)+'s)':'';process.stdout.write(pre+'\\x1b[2m✓ '+st+dur+'\\x1b[0m\\n');}",
  "    return;",
  "  }",
  "  if(ev==='result'){",
  "    const r=p.result||{};if(typeof r.response==='string'&&r.response)finalResp=r.response;",
  "    if(finalResp&&!streamed.trim())process.stdout.write(finalResp.endsWith('\\n')?finalResp:finalResp+'\\n');",
  "    else if(needNl)process.stdout.write('\\n');",
  "    needNl=false;",
  "    const dur=typeof r.duration_seconds==='number'?' ('+r.duration_seconds.toFixed(1)+'s)':'';",
  "    process.stdout.write('\\n\\x1b[2m[agy] 已完成'+dur+'\\x1b[0m\\n');",
  "  }",
  "});",
  "i.on('close',()=>{const text=(finalResp||streamed).trim();if(outPath&&text){try{fs.writeFileSync(outPath,text,'utf8');}catch{}}});",
].join('\n');
