import { mkdirSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import {
  DELIVERABLE_INSTRUCTIONS,
  type AgentRegistry,
  type BrainCoordinator,
  type BrainTask,
} from '@termbridge/brain';
import type { PeerBridge } from '../bridge.js';
import type { BrainMemory } from '../brainMemory.js';
import type { ExistingAgentDispatchTracker } from '../brainDispatch.js';
import type { CompletionSupervisor } from '../completionSupervisor.js';
import {
  resolveAgent,
  resolveBrainAgent,
  resolveInteractiveAgentPromptCommand,
  type Config,
} from '../config.js';
import type { AgentContextIndex } from '../contextIndex.js';
import { pasteAndSubmit, type HerdrBridge } from '../herdr.js';
import type { RexBridge } from '../rex.js';
import {
  deriveTaskSessionLabel,
  resolveManagedCreateCwd,
  type ExternalSessionSource,
  type SessionHostRouter,
} from '../sessionHost.js';
import type { SessionManager } from '../sessionManager.js';
import type { SilentExecutions } from '../silentExecution.js';
import type { ToolScripts } from '../toolScripts.js';

export interface WorkerDispatchDeps {
  getConfig(): Config;
  getAgentRegistry(): AgentRegistry;
  brain: BrainCoordinator;
  brainMemory: BrainMemory;
  agentContexts: AgentContextIndex;
  herdr: HerdrBridge;
  rex?: RexBridge;
  sessionHost?: SessionHostRouter;
  mgr: SessionManager;
  getBridge(): PeerBridge;
  toolScripts: ToolScripts;
  silentExecutions: SilentExecutions;
  existingAgentDispatches: ExistingAgentDispatchTracker;
  completionSupervisor?: CompletionSupervisor;
  brainResultDirectory: string;
  brainPromptDirectory?: string;
  brainResultPaths: Map<string, string>;
  prefillDelayMs: number;
  resolveCwd?: (rawCwd?: string) => string;
  refreshAgentContexts?: () => Promise<void>;
  broadcastBrainSnapshot(): void;
}

export interface DispatchWorkerAgentInput {
  requestId: string;
  text: string;
  requestedAgent?: string;
  title?: string;
  cwd?: string;
  clientPlatform?: string;
}

export interface BrainWorkerController {
  continueVoiceAgent(sessionId: string, text: string): Promise<Record<string, unknown>>;
  cancelExecutionById(id: string): Promise<Record<string, unknown>>;
  dispatchWorkerAgent(input: DispatchWorkerAgentInput): Promise<Record<string, unknown>>;
}

export function createBrainWorkerController(deps: WorkerDispatchDeps): BrainWorkerController {
  async function continueVoiceAgent(sessionId: string, text: string): Promise<Record<string, unknown>> {
    const instruction = `${text}\n\n${deps.brainMemory.agentInstructions()}`;
    const herdrSession = deps.herdr.sessions.get(sessionId);
    if (herdrSession) {
      await deps.herdr.write(herdrSession, pasteAndSubmit(instruction));
      return { ok: true, sessionId, name: herdrSession.name, source: 'herdr', status: 'sent' };
    }
    const rexSession = deps.rex?.sessions.get(sessionId);
    if (rexSession) {
      await deps.rex!.write(rexSession, pasteAndSubmit(instruction));
      return { ok: true, sessionId, name: rexSession.name, source: 'rex', status: 'sent' };
    }
    const ptySession = deps.mgr.sessions.get(sessionId);
    if (ptySession) {
      deps.mgr.write(ptySession, pasteAndSubmit(instruction));
      return { ok: true, sessionId, name: ptySession.label, source: 'pty', status: 'sent' };
    }
    return { ok: false, error: `Agent session ${sessionId} is not available` };
  }

  async function cancelExecutionById(id: string): Promise<Record<string, unknown>> {
    if (id.startsWith('completion-')) {
      return {
        ok: deps.completionSupervisor?.cancel(id) ?? false,
        id,
        status: deps.completionSupervisor?.list().find((r) => r.id === id)?.status ?? 'not_found',
      };
    }
    const script = deps.toolScripts.cancel(id);
    if (script) return script;
    if (deps.silentExecutions.cancel(id.startsWith('fork-') ? id.slice(5) : id)) {
      return {
        ok: true,
        id,
        kind: 'silent_execution',
        status: 'cancelled',
        summary: 'Orchestration cancelled. Dispatched workers must be cancelled by their own task ID; completed actions cannot be undone.',
      };
    }
    const task = deps.brain.findTaskById(id);
    if (task) {
      if (task.status !== 'queued' && task.status !== 'dispatched') {
        return {
          ok: false,
          id,
          kind: 'worker_task',
          status: 'not_cancellable',
          error: `Task ${id} is already ${task.status}`,
          failureKind: 'not_cancellable',
          retryable: false,
        };
      }
      if (task.sessionId) {
        const ptySession = deps.mgr.sessions.get(task.sessionId);
        const herdrSession = deps.herdr.sessions.get(task.sessionId);
        const rexSession = deps.rex?.sessions.get(task.sessionId);
        if (ptySession) {
          deps.mgr.kill(ptySession);
        } else if (herdrSession) {
          await deps.herdr.write(herdrSession, Buffer.from('\x03'));
        } else if (rexSession) {
          await deps.rex!.write(rexSession, Buffer.from('\x03'));
        }
      }
      deps.existingAgentDispatches.cancel(task.taskId);
      const cancelled = deps.brain.cancelTask(task.taskId);
      deps.broadcastBrainSnapshot();
      return {
        ok: Boolean(cancelled),
        id: task.taskId,
        kind: 'worker_task',
        status: 'cancelled',
        summary: `${task.agent} 的任务已取消`,
        ...(task.sessionId ? { sessionId: task.sessionId } : {}),
      };
    }

    if (id.startsWith('phone-')) {
      const response = await deps.getBridge().call('app', 'phone.action.cancel', { actionId: id }, 10_000);
      if (!response.ok) {
        return {
          ok: false,
          id,
          kind: 'phone_action',
          status: 'not_cancellable',
          error: response.error || `Phone action ${id} could not be cancelled`,
          failureKind: 'not_cancellable',
          retryable: false,
        };
      }
      return {
        ok: true,
        id,
        kind: 'phone_action',
        status: 'cancelled',
        summary: '手机操作已取消',
        ...(response.data && typeof response.data === 'object' ? response.data as Record<string, unknown> : {}),
      };
    }

    const ptySession = deps.mgr.sessions.get(id);
    if (ptySession) {
      deps.mgr.kill(ptySession);
      return { ok: true, id, kind: 'pty_session', status: 'aborted', summary: 'Terminal 任务已终止' };
    }
    const herdrSession = deps.herdr.sessions.get(id);
    if (herdrSession) {
      await deps.herdr.write(herdrSession, Buffer.from('\x03'));
      return {
        ok: true,
        id,
        kind: 'herdr_session',
        status: 'aborted',
        sessionId: id,
        summary: `${herdrSession.name} 已收到中断信号`,
      };
    }
    const rexSession = deps.rex?.sessions.get(id);
    if (rexSession) {
      await deps.rex!.write(rexSession, Buffer.from('\x03'));
      return {
        ok: true,
        id,
        kind: 'rex_session',
        status: 'aborted',
        sessionId: id,
        summary: `${rexSession.name} 已收到中断信号`,
      };
    }
    return {
      ok: false,
      id,
      status: 'not_found',
      error: `No running execution ${id}`,
      failureKind: 'invalid_request',
      retryable: false,
    };
  }

  /**
   * The only path from Global conversation into a new local worker session.
   * Prefers the active external interactive host (Herdr today, Rex tomorrow) via
   * `SessionHostRouter` so Global-dispatched work looks, behaves, and renders
   * identically to user-created interactive sessions (including Agent Chat tool
   * grouping and desktop visibility), falling back to built-in PTY only when no
   * external host is available.
   */
  async function dispatchWorkerAgent(input: DispatchWorkerAgentInput): Promise<Record<string, unknown>> {
    const existing = deps.brain.findTaskByRequestId(input.requestId);
    if (existing) return workerDispatchResult(existing);
    const availableAgents = deps.getAgentRegistry().ids();
    if (input.requestedAgent && !availableAgents.includes(input.requestedAgent)) {
      throw new Error(`Agent ${input.requestedAgent} is not configured`);
    }

    const targetCwd = deps.resolveCwd
      ? deps.resolveCwd(input.cwd)
      : resolveManagedCreateCwd(input.cwd);

    const snapshot = deps.brain.getSnapshot();
    const runtimeContext = deps.agentContexts.buildPromptContext({
      currentRequest: input.text,
      clientPlatform: input.clientPlatform,
      messages: snapshot.messages,
      tasks: snapshot.tasks,
    });
    const agentInstruction = `${input.text.trim()}\n\n${deps.brainMemory.agentInstructions()}\n\n${DELIVERABLE_INSTRUCTIONS}`;
    const dispatchPrompt = `${agentInstruction}\n\n${runtimeContext}`;
    const task = deps.brain.submit({
      requestId: input.requestId,
      text: input.text,
      dispatchText: input.text,
      requestedAgent: input.requestedAgent,
      availableAgents,
      recordUserMessage: false,
    });
    deps.broadcastBrainSnapshot();

    const config = deps.getConfig();
    const label = deriveTaskSessionLabel({
      title: input.title,
      task: input.text,
      agent: task.agent,
      cwd: targetCwd,
    });

    if (deps.sessionHost?.canCreateExternal()) {
      const promptDir = deps.brainPromptDirectory ?? join(dirname(deps.brainResultDirectory), 'brain-prompts');
      mkdirSync(promptDir, { recursive: true, mode: 0o700 });
      pruneStalePromptFiles(promptDir);
      const promptPath = join(promptDir, `${task.taskId.replace(/[^a-zA-Z0-9._-]/g, '-')}.txt`);
      const interactiveLaunch = resolveInteractiveAgentPromptCommand(config, task.agent, promptPath);
      if (interactiveLaunch) {
        if (interactiveLaunch.usesInitialPromptFlag) {
          writeFileSync(promptPath, dispatchPrompt, { encoding: 'utf8', mode: 0o600 });
        }
        try {
          const created = await deps.sessionHost.createExternalSession({
            label,
            cwd: targetCwd,
            shellCommand: interactiveLaunch.shellCommand,
            deferLaunch: false,
          });
          if (created) {
            if (!interactiveLaunch.usesInitialPromptFlag) {
              rmSync(promptPath, { force: true });
              const hostRouter = deps.sessionHost;
              setTimeout(() => {
                void hostRouter.write(created.source, created.id, pasteAndSubmit(dispatchPrompt)).catch(() => undefined);
              }, deps.prefillDelayMs);
            }
            deps.brain.bindSession(task.taskId, created.id);
            deps.existingAgentDispatches.begin({
              taskId: task.taskId,
              sessionId: created.id,
              status: created.status,
              revision: created.revision,
              requireWorking: true,
            });
            deps.broadcastBrainSnapshot();
            void deps.refreshAgentContexts?.().catch(() => {});
            return workerDispatchResult(deps.brain.findTaskByRequestId(input.requestId) || task, {
              name: created.name || label,
              source: created.source,
              cwd: targetCwd,
            });
          }
          rmSync(promptPath, { force: true });
        } catch (error) {
          rmSync(promptPath, { force: true });
          deps.brain.failTask(task.taskId, (error as Error).message);
          deps.broadcastBrainSnapshot();
          return { ok: false, error: (error as Error).message };
        }
      }
    }

    mkdirSync(deps.brainResultDirectory, { recursive: true });
    const resultPath = join(deps.brainResultDirectory, `${task.taskId.replace(/[^a-zA-Z0-9._-]/g, '-')}.md`);
    rmSync(resultPath, { force: true });
    const brainAgent = resolveBrainAgent(config, task.agent, dispatchPrompt, resultPath);
    const resolved = brainAgent ?? resolveAgent(config, task.agent);
    if (!resolved) {
      deps.brain.failTask(task.taskId, `Agent ${task.agent} is no longer configured`);
      deps.broadcastBrainSnapshot();
      return { ok: false, error: `Agent ${task.agent} is no longer configured` };
    }

    try {
      const session = deps.mgr.create({
        command: resolved.command,
        args: resolved.args,
        cols: 100,
        rows: 30,
        cwd: targetCwd,
        label,
        ...(brainAgent ? { env: brainAgent.env, durable: false } : {}),
        onCreated: (createdSession) => {
          if (brainAgent) deps.brainResultPaths.set(createdSession.id, resultPath);
          deps.brain.bindSession(task.taskId, createdSession.id);
          deps.broadcastBrainSnapshot();
        },
      });
      if (!brainAgent) {
        // Use bracketed paste for interactive custom agents so multi-line prompts never
        // trigger accidental partial submissions in the TUI.
        setTimeout(() => {
          if (deps.mgr.sessions.has(session.id)) deps.mgr.write(session, pasteAndSubmit(dispatchPrompt));
        }, deps.prefillDelayMs);
      }
    } catch (error) {
      rmSync(resultPath, { force: true });
      deps.brain.failTask(task.taskId, (error as Error).message);
      deps.broadcastBrainSnapshot();
      return { ok: false, error: (error as Error).message };
    }
    return workerDispatchResult(deps.brain.findTaskByRequestId(input.requestId) || task, {
      name: label,
      source: 'pty',
      cwd: targetCwd,
    });
  }

  return { continueVoiceAgent, cancelExecutionById, dispatchWorkerAgent };
}

function pruneStalePromptFiles(dir: string, maxAgeMs = 60 * 60 * 1000): void {
  try {
    const cutoff = Date.now() - maxAgeMs;
    for (const entry of readdirSync(dir)) {
      const fullPath = join(dir, entry);
      try {
        if (statSync(fullPath).mtimeMs < cutoff) rmSync(fullPath, { force: true });
      } catch {
        // Ignore concurrent removals.
      }
    }
  } catch {
    // Best-effort cleanup only.
  }
}

function workerDispatchResult(
  task: BrainTask,
  meta?: { name?: string; source?: ExternalSessionSource | 'pty'; cwd?: string },
): Record<string, unknown> {
  return {
    ok: task.status !== 'failed',
    requestId: task.requestId,
    taskId: task.taskId,
    runId: task.taskId,
    agent: task.agent,
    status: task.status,
    ...(task.sessionId ? { sessionId: task.sessionId } : {}),
    ...(meta?.name ? { name: meta.name } : {}),
    ...(meta?.source ? { source: meta.source } : {}),
    ...(meta?.cwd ? { cwd: meta.cwd } : {}),
    ...(task.error ? { error: task.error } : {}),
  };
}
