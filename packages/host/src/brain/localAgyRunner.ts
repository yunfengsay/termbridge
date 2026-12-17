import { spawn } from 'node:child_process';
import { accessSync, constants, existsSync, mkdirSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, join } from 'node:path';
import type { LocalBrainCapability } from '@termbridge/protocol';

export interface LocalAgyModelOption {
  id: string;
  label: string;
}

export const CURATED_LOCAL_AGY_MODELS: LocalAgyModelOption[] = [
  { id: 'gemini-4-neon-high', label: 'Gemini 4 Neon (High)' },
  { id: 'gemini-4-neon-xhigh', label: 'Gemini 4 Neon (XHigh)' },
  { id: 'claude-sonnet-5-5-medium', label: 'Claude Sonnet 5.5 (Med)' },
  { id: 'claude-opus-5-5-high', label: 'Claude Opus 5.5 (High)' },
  { id: 'gemini-4-hydrogen-high', label: 'Gemini 4 Hydrogen (High)' },
];

export interface LocalAgyToolStepEvent {
  stepIndex: number;
  stepType: string;
  state: string;
  summary: string;
}

export interface LocalAgyRunInput {
  prompt: string;
  localModel?: string;
  conversationId?: string;
  workspaceDir?: string;
  binaryPath?: string;
  env?: NodeJS.ProcessEnv;
  home?: string;
  signal?: AbortSignal;
  timeoutMs?: number;
  onTextDelta?: (delta: string, fullText: string) => void;
  onToolStep?: (step: LocalAgyToolStepEvent) => void;
  spawnImpl?: typeof spawn;
}

export interface LocalAgyRunResult {
  text: string;
  conversationId?: string;
  model?: string;
}

export interface LocalAgyPromptInput {
  text: string;
  runtimeContext: string;
  memoryPath: string;
  isFirstTurn: boolean;
  stagedImagePaths?: string[];
  priorUserSpeech?: string;
}

const VALID_MODEL_SLUG = /^[A-Za-z0-9._-]{1,80}$/;
const DEFAULT_TIMEOUT_MS = 10 * 60 * 1000;

export function normalizeLocalModelSlug(raw: string | undefined): string | undefined {
  const trimmed = raw?.trim();
  if (!trimmed || trimmed.toLowerCase() === 'auto') return undefined;
  return VALID_MODEL_SLUG.test(trimmed) ? trimmed : undefined;
}

function isExecutableFile(filePath: string): boolean {
  try {
    accessSync(filePath, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function detectLocalAgyBinary(
  env: NodeJS.ProcessEnv = process.env,
  home = homedir(),
): string | undefined {
  const explicit = env.TB_LOCAL_AGY_BIN?.trim();
  if (explicit) {
    return isExecutableFile(explicit) ? explicit : undefined;
  }
  const candidates = [
    join(home, '.local', 'bin', 'agy'),
    '/opt/homebrew/bin/agy',
    '/usr/local/bin/agy',
  ];
  for (const candidate of candidates) {
    if (isExecutableFile(candidate)) return candidate;
  }
  const pathEnv = env.PATH || '';
  for (const dir of pathEnv.split(delimiter)) {
    const trimmed = dir.trim();
    if (!trimmed) continue;
    const candidate = join(trimmed, 'agy');
    if (isExecutableFile(candidate)) return candidate;
  }
  return undefined;
}

export function readMacGlobalAgentModel(home = homedir()): string | undefined {
  const historyPath = join(home, '.termbridge', 'global-agent-history.json');
  if (!existsSync(historyPath)) return undefined;
  try {
    const parsed = JSON.parse(readFileSync(historyPath, 'utf8')) as { modelSlug?: unknown };
    return typeof parsed.modelSlug === 'string' ? normalizeLocalModelSlug(parsed.modelSlug) : undefined;
  } catch {
    return undefined;
  }
}

export function getLocalAgyCapability(
  env: NodeJS.ProcessEnv = process.env,
  home = homedir(),
): LocalBrainCapability {
  const binary = detectLocalAgyBinary(env, home);
  const defaultModel = readMacGlobalAgentModel(home);
  return {
    available: Boolean(binary),
    engine: 'agy',
    ...(defaultModel ? { defaultModel } : {}),
    models: CURATED_LOCAL_AGY_MODELS,
  };
}

export function buildLocalAgyPrompt(input: LocalAgyPromptInput): string {
  const sections: string[] = [];
  if (input.isFirstTurn) {
    sections.push([
      '[TermBridge Global Local Agent]',
      'You are acting as the user\'s local TermBridge Global Agent running directly on this Mac.',
      'Reply concisely in natural Chinese unless the user writes in another language.',
      'You have full local Mac access and can inspect or coordinate other running Herdr/Rex sessions using `tb ls`, `tb context list`, `tb context show <session-id>`, and `herdr` CLI tools when needed.',
      `Persistent user memory file (read when relevant): ${input.memoryPath}`,
      '[/TermBridge Global Local Agent]',
    ].join('\n'));
  }
  const contextLimit = input.isFirstTurn ? 6000 : 3500;
  const trimmedContext = input.runtimeContext.trim();
  if (trimmedContext) {
    sections.push(`[Live Host Fleet Snapshot]\n${trimmedContext.slice(0, contextLimit)}\n[/Live Host Fleet Snapshot]`);
  }
  if (input.priorUserSpeech?.trim()) {
    sections.push(`[Preceding unfinished speech fragment]\n${input.priorUserSpeech.trim().slice(0, 2000)}\n[/Preceding unfinished speech fragment]`);
  }
  if (input.stagedImagePaths && input.stagedImagePaths.length > 0) {
    sections.push(
      `[Attached local image file(s) — inspect directly with read_file]\n${input.stagedImagePaths.map((p) => `- ${p}`).join('\n')}\n[/Attached local image file(s)]`,
    );
  }
  sections.push(`[User message]\n${input.text.trim()}`);
  return sections.join('\n\n');
}

interface AgyStreamEvent {
  event?: string;
  conversation_id?: string;
  error?: string | { message?: string };
  init?: { model?: string };
  step_update?: {
    conversation_id?: string;
    step_index?: number;
    state?: string;
    step_type?: string;
    text_delta?: string;
    summary?: string;
  };
  result?: {
    conversation_id?: string;
    status?: string;
    response?: string;
    error?: string;
  };
}

function summarizeStepType(stepType: string): string {
  switch (stepType) {
    case 'run_command': return '执行本机命令';
    case 'read_file':
    case 'view_file': return '读取本地文件';
    case 'edit_file':
    case 'replace_file_content':
    case 'multi_replace_file_content':
    case 'write_file': return '修改本地文件';
    case 'grep_search':
    case 'find_by_name':
    case 'list_dir': return '检索代码与目录';
    case 'search_web': return '检索网页信息';
    default: return `执行 ${stepType}`;
  }
}

export async function runLocalAgyTurn(input: LocalAgyRunInput): Promise<LocalAgyRunResult> {
  input.signal?.throwIfAborted();
  const env = input.env ?? process.env;
  const home = input.home ?? homedir();
  const binary = input.binaryPath ?? detectLocalAgyBinary(env, home);
  if (!binary) {
    throw new Error('本机 Agy 不可用：未找到 agy CLI（请先在 Mac 上安装并登录 agy）');
  }
  const workspaceDir = input.workspaceDir ?? join(home, '.termbridge', 'global-agent-workspace');
  mkdirSync(workspaceDir, { recursive: true, mode: 0o700 });

  const requestedModel = normalizeLocalModelSlug(input.localModel) ?? readMacGlobalAgentModel(home);
  const args = [
    '--output-format', 'stream-json',
    '--dangerously-skip-permissions',
    '--disable-slash-commands',
  ];
  if (requestedModel) {
    args.push('--model', requestedModel);
  }
  if (input.conversationId?.trim()) {
    args.push('--conversation', input.conversationId.trim());
  }
  args.push(`--print=${input.prompt}`);

  const spawnFn = input.spawnImpl ?? spawn;
  const child = spawnFn(binary, args, {
    cwd: workspaceDir,
    env: {
      ...env,
      PATH: `${join(home, '.local', 'bin')}:/opt/homebrew/bin:/usr/local/bin:${env.PATH || '/usr/bin:/bin'}`,
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  return await new Promise<LocalAgyRunResult>((resolve, reject) => {
    let settled = false;
    let stdoutBuf = '';
    let stderrBuf = '';
    let streamedText = '';
    let resultResponse: string | undefined;
    let resultStatus: string | undefined;
    let streamError: string | undefined;
    let conversationId = input.conversationId?.trim() || undefined;
    let resolvedModel = requestedModel;

    const killChild = () => {
      try {
        child.kill('SIGTERM');
        const forceTimer = setTimeout(() => {
          try { child.kill('SIGKILL'); } catch { /* ignore */ }
        }, 1500);
        forceTimer.unref?.();
      } catch {
        // already exited
      }
    };

    const timeoutMs = input.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    const timeoutHandle = setTimeout(() => {
      if (settled) return;
      settled = true;
      killChild();
      reject(new Error(`本机 Agy 响应超时（>${Math.round(timeoutMs / 1000)}s），已中断`));
    }, timeoutMs);
    timeoutHandle.unref?.();

    const onAbort = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timeoutHandle);
      killChild();
      const abortErr = new Error('已取消本机 Agy 执行');
      abortErr.name = 'AbortError';
      reject(abortErr);
    };
    input.signal?.addEventListener('abort', onAbort, { once: true });

    const cleanup = () => {
      clearTimeout(timeoutHandle);
      input.signal?.removeEventListener('abort', onAbort);
    };

    const handleLine = (rawLine: string) => {
      const line = rawLine.trim();
      if (!line) return;
      let evt: AgyStreamEvent;
      try {
        evt = JSON.parse(line) as AgyStreamEvent;
      } catch {
        return;
      }
      if (typeof evt.conversation_id === 'string' && evt.conversation_id.trim()) {
        conversationId = evt.conversation_id.trim();
      }
      if (evt.event === 'init') {
        if (typeof evt.init?.model === 'string' && evt.init.model.trim()) {
          resolvedModel = evt.init.model.trim();
        }
        return;
      }
      if (evt.event === 'error') {
        streamError = typeof evt.error === 'string'
          ? evt.error
          : evt.error?.message || '本机 Agy 返回未知错误';
        return;
      }
      if (evt.event === 'step_update' && evt.step_update) {
        const step = evt.step_update;
        if (typeof step.conversation_id === 'string' && step.conversation_id.trim()) {
          conversationId = step.conversation_id.trim();
        }
        if (step.step_type === 'agent_response' && typeof step.text_delta === 'string' && step.text_delta.length > 0) {
          streamedText += step.text_delta;
          input.onTextDelta?.(step.text_delta, streamedText);
          return;
        }
        const stepType = step.step_type?.trim();
        if (
          stepType &&
          !['user_input', 'system_message', 'agent_response', 'thinking'].includes(stepType)
        ) {
          input.onToolStep?.({
            stepIndex: typeof step.step_index === 'number' ? step.step_index : 0,
            stepType,
            state: step.state || 'ACTIVE',
            summary: step.summary?.trim() || summarizeStepType(stepType),
          });
        }
        return;
      }
      if (evt.event === 'result' && evt.result) {
        if (typeof evt.result.conversation_id === 'string' && evt.result.conversation_id.trim()) {
          conversationId = evt.result.conversation_id.trim();
        }
        resultStatus = evt.result.status;
        if (typeof evt.result.response === 'string') {
          resultResponse = evt.result.response;
        }
        if (typeof evt.result.error === 'string' && evt.result.error.trim()) {
          streamError = evt.result.error.trim();
        }
      }
    };

    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk: string) => {
      stdoutBuf += chunk;
      let idx = stdoutBuf.indexOf('\n');
      while (idx !== -1) {
        const line = stdoutBuf.slice(0, idx);
        stdoutBuf = stdoutBuf.slice(idx + 1);
        handleLine(line);
        idx = stdoutBuf.indexOf('\n');
      }
    });

    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk: string) => {
      if (stderrBuf.length < 4096) stderrBuf += chunk;
    });

    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(new Error(`本机 Agy 启动失败：${err.message}`));
    });

    child.on('close', (code, signal) => {
      if (stdoutBuf.trim()) handleLine(stdoutBuf);
      if (settled) return;
      settled = true;
      cleanup();
      if (streamError) {
        reject(new Error(`本机 Agy 执行失败：${streamError}`));
        return;
      }
      if (code !== 0) {
        const detail = stderrBuf.trim().split('\n').slice(-3).join(' ').slice(0, 240)
          || (signal ? `signal ${signal}` : `exit code ${code}`);
        reject(new Error(`本机 Agy 已断开（${detail}）`));
        return;
      }
      if (resultStatus && resultStatus.toUpperCase() !== 'SUCCESS') {
        reject(new Error(`本机 Agy 返回异常状态：${resultStatus}`));
        return;
      }
      const finalText = (resultResponse ?? streamedText).trim();
      if (!finalText) {
        const detail = stderrBuf.trim().slice(0, 200) || '未收到有效回复';
        reject(new Error(`本机 Agy 已断开或未返回结果（${detail}）`));
        return;
      }
      resolve({
        text: finalText,
        conversationId,
        model: resolvedModel,
      });
    });
  });
}
