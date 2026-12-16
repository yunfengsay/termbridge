export interface ExistingAgentSessionState {
  id: string;
  status: string;
  revision: number;
}

interface TrackedDispatch {
  taskId: string;
  sessionId: string;
  initialRevision: number;
  sawWorking: boolean;
  /** Newly created panes boot in shell `idle` before the agent starts; avoid completing on boot echo. */
  requireWorking: boolean;
}

export type ExistingAgentDispatchEvent = {
  type: 'completed' | 'missing';
  taskId: string;
  sessionId: string;
};

/** Correlates durable Brain tasks with externally-owned Herdr / Rex pane state. */
export class ExistingAgentDispatchTracker {
  private readonly dispatches = new Map<string, TrackedDispatch>();

  begin(input: {
    taskId: string;
    sessionId: string;
    status: string;
    revision: number;
    requireWorking?: boolean;
  }): void {
    if ([...this.dispatches.values()].some((dispatch) => dispatch.sessionId === input.sessionId)) {
      throw new Error(`${input.sessionId} already has a Brain task in progress`);
    }
    this.dispatches.set(input.taskId, {
      taskId: input.taskId,
      sessionId: input.sessionId,
      initialRevision: input.revision,
      sawWorking: input.status === 'working',
      requireWorking: input.requireWorking === true,
    });
  }

  cancel(taskId: string): void {
    this.dispatches.delete(taskId);
  }

  evaluate(sessions: ExistingAgentSessionState[]): ExistingAgentDispatchEvent[] {
    const current = new Map(sessions.map((session) => [session.id, session]));
    const events: ExistingAgentDispatchEvent[] = [];
    for (const dispatch of this.dispatches.values()) {
      const session = current.get(dispatch.sessionId);
      if (!session) {
        events.push({ type: 'missing', taskId: dispatch.taskId, sessionId: dispatch.sessionId });
        this.dispatches.delete(dispatch.taskId);
        continue;
      }
      if (session.status === 'working') dispatch.sawWorking = true;
      const advanced = session.revision > dispatch.initialRevision;
      const completedAfterWorking = dispatch.sawWorking && (session.status === 'idle' || session.status === 'done');
      const completedWithoutWorking = dispatch.requireWorking
        ? advanced && session.status === 'done'
        : advanced && (session.status === 'idle' || session.status === 'done');
      if (completedAfterWorking || completedWithoutWorking) {
        events.push({ type: 'completed', taskId: dispatch.taskId, sessionId: dispatch.sessionId });
        this.dispatches.delete(dispatch.taskId);
      }
    }
    return events;
  }
}
