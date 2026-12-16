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
  toolStepCount: number;
}

export function createAgyStreamState(): AgyStreamState {
  return { streamedText: '', wroteDeltaLine: false, toolStepCount: 0 };
}

function pickNonEmptyString(record: Record<string, unknown>, keys: readonly string[]): string {
  for (const key of keys) {
    const val = record[key];
    if (typeof val === 'string' && val.trim()) return val.trim();
  }
  return '';
}

function describeAgyStep(step: Record<string, unknown>): { label: string; isGenericTool: boolean } {
  const stepType = typeof step.step_type === 'string' ? step.step_type.trim() : '';
  const nestedTool = (step.tool && typeof step.tool === 'object' && !Array.isArray(step.tool))
    ? step.tool as Record<string, unknown>
    : undefined;
  const rawName = pickNonEmptyString(step, ['tool_name', 'toolName', 'name', 'action'])
    || (nestedTool ? pickNonEmptyString(nestedTool, ['name', 'tool_name', 'title']) : '')
    || stepType;
  const rawDetail = pickNonEmptyString(step, ['title', 'summary', 'description', 'command', 'file_path', 'path', 'query', 'url'])
    || (nestedTool ? pickNonEmptyString(nestedTool, ['summary', 'description', 'command', 'path', 'query']) : '');
  const cleanDetail = rawDetail.replace(/\s+/g, ' ').slice(0, 60);
  if (rawName && rawName !== 'tool') {
    return {
      label: cleanDetail && cleanDetail !== rawName ? `${rawName} · ${cleanDetail}` : rawName,
      isGenericTool: false,
    };
  }
  if (cleanDetail) return { label: cleanDetail, isGenericTool: false };
  return { label: stepType || 'tool', isGenericTool: true };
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
    const rawModel = typeof init.model === 'string' ? init.model.trim() : '';
    const model = rawModel && rawModel.toLowerCase() !== 'agy' ? rawModel : '';
    const cwd = typeof init.cwd === 'string' ? init.cwd.trim() : '';
    const parts = [model ? `模型: ${model}` : '', cwd].filter(Boolean);
    if (parts.length === 0) return '';
    return `\x1b[2m[agy] ${parts.join(' · ')}\x1b[0m\n\n`;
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

    const { label, isGenericTool } = describeAgyStep(step);

    if (stepState === 'ACTIVE') {
      state.wroteDeltaLine = false;
      if (isGenericTool) return '';
      return `${prefix}\x1b[2m▶ ${label}…\x1b[0m\n`;
    }
    if (stepState === 'DONE') {
      state.toolStepCount += 1;
      const duration = typeof step.duration_seconds === 'number' && Number.isFinite(step.duration_seconds)
        ? ` (${step.duration_seconds.toFixed(1)}s)`
        : '';
      state.wroteDeltaLine = false;
      const display = isGenericTool ? `已完成第 ${state.toolStepCount} 步工具调用` : label;
      return `${prefix}\x1b[2m✓ ${display}${duration}\x1b[0m\n`;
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
  "let streamed='',finalResp='',lastKey='',needNl=false,steps=0;",
  "const pick=(o,ks)=>{if(!o||typeof o!=='object')return '';for(const k of ks){const v=o[k];if(typeof v==='string'&&v.trim())return v.trim();}return '';};",
  "process.stdout.write('\\x1b[1;36m[agy]\\x1b[0m 任务已启动，正在思考并调用工具…\\n');",
  "const i=rl.createInterface({input:process.stdin,crlfDelay:Infinity});",
  "i.on('line',raw=>{",
  "  const t=raw.trim();if(!t)return;",
  "  if(!t.startsWith('{')){streamed+=(streamed?'\\n':'')+t;process.stdout.write(t+'\\n');return;}",
  "  let p;try{p=JSON.parse(t);}catch{streamed+=(streamed?'\\n':'')+t;process.stdout.write(t+'\\n');return;}",
  "  const ev=p.event||'';",
  "  if(ev==='init'){const d=p.init||{};const m=typeof d.model==='string'&&d.model.trim()&&d.model.trim().toLowerCase()!=='agy'?'模型: '+d.model.trim():'';const c=typeof d.cwd==='string'?d.cwd.trim():'';const parts=[m,c].filter(Boolean);if(parts.length)process.stdout.write('\\x1b[2m[agy] '+parts.join(' · ')+'\\x1b[0m\\n\\n');return;}",
  "  if(ev==='step_update'){",
  "    const s=p.step_update||{};",
  "    if(typeof s.text_delta==='string'&&s.text_delta){streamed+=s.text_delta;needNl=!s.text_delta.endsWith('\\n');process.stdout.write(s.text_delta);return;}",
  "    const st=s.step_type||'';if(!st||st==='user_input'||st==='system_message'||st==='agent_response')return;",
  "    const key=s.step_index+':'+st+':'+s.state;if(key===lastKey)return;lastKey=key;",
  "    const nt=s.tool&&typeof s.tool==='object'?s.tool:null;",
  "    const nm=pick(s,['tool_name','toolName','name','action'])||pick(nt,['name','tool_name','title'])||st;",
  "    const dt=(pick(s,['title','summary','description','command','file_path','path','query','url'])||pick(nt,['summary','description','command','path','query'])).replace(/\\s+/g,' ').slice(0,60);",
  "    const generic=(!nm||nm==='tool')&&!dt;",
  "    const lbl=!generic?(nm&&nm!=='tool'?(dt&&dt!==nm?nm+' · '+dt:nm):dt):st;",
  "    const pre=needNl?'\\n':'';needNl=false;",
  "    if(s.state==='ACTIVE'){if(!generic)process.stdout.write(pre+'\\x1b[2m▶ '+lbl+'…\\x1b[0m\\n');}",
  "    else if(s.state==='DONE'){steps+=1;const dur=typeof s.duration_seconds==='number'?' ('+s.duration_seconds.toFixed(1)+'s)':'';const disp=generic?'已完成第 '+steps+' 步工具调用':lbl;process.stdout.write(pre+'\\x1b[2m✓ '+disp+dur+'\\x1b[0m\\n');}",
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
