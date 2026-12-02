import type { SessionSummary } from '@cc-remote/shared';

/**
 * A session this window started that already has its id but is not in its
 * machine's inventory yet (App, `started`). The shell keeps a summary for it so
 * its column, its tab and its single view do not lose it in the meantime.
 */
export type StartedSession = {
  machineId: string;
  sessionId: string;
  cwd: string;
  project?: string;
  source?: 'claude' | 'codex';
  provider?: string;
  /** When it got its id. */
  at: number;
};

/** After this the machine has had every chance to list it: forget it. */
export const STARTED_TTL_MS = 10 * 60_000;

/** How long the shell holds the placeholder of a start (App, `pendingNew`).
 *  A named start is in the started list well before this. */
export const PENDING_TTL_MS = 2 * 60_000;

/** The stand-in summary, the same one the placeholder shows (`pendingSummary`). */
export function startedSummary(
  list: StartedSession[],
  machineId: string,
  sessionId: string,
  now: number = Date.now(),
): SessionSummary | undefined {
  if (!sessionId) return undefined;
  const x = list.find((s) => s.machineId === machineId && s.sessionId === sessionId && now - s.at < STARTED_TTL_MS);
  if (!x) return undefined;
  return {
    sessionId: x.sessionId,
    title: 'Новая сессия',
    cwd: x.cwd,
    ...(x.project ? { project: x.project } : {}),
    lastModified: x.at,
    source: x.source ?? 'claude',
    ...(x.provider ? { provider: x.provider } : {}),
  } as SessionSummary;
}
