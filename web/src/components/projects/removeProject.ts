import { askConfirm } from '../../dialogs.js';
import { errorText } from '../../errorText.js';
import type { CentralState } from '../../useCentral.js';

/**
 * «Удалить с машины»: the one definition of the third project action.
 *
 * Three actions exist and each has its own word:
 *  - «Скрыть из списка» — this browser only (a filter, nothing on the machine);
 *  - «Убрать из списка проектов» — `/w/projects`: the agent forgets the row,
 *    the folder stays;
 *  - «Удалить с машины» — the agent moves the folder into its trash.
 * The start screen's dropdown and the side panel's menu both call this, so the
 * rights, the live-session check, the dialog and the refusals cannot drift.
 */

/** The agent's `projects.remove` refusals, in the person's language. */
export function describeRemoveError(message: string): string {
  if (/session is live/i.test(message)) return 'В проекте идёт сессия — закройте её, потом удаляйте.';
  if (/projects root/i.test(message)) return 'Удалить можно только проект из папки проектов на машине.';
  if (/not found/i.test(message)) return 'Папки уже нет на машине.';
  return errorText(message);
}

/** Why «Удалить с машины» is unavailable for a project, or `undefined` when it
 *  is allowed. `origin` is unknown in the side panel (it lists sessions, not the
 *  agent's scan): there the agent's own refusal covers it. */
export function projectDeleteBlock(p: { canControl: boolean; origin?: string; live: number }): string | undefined {
  if (!p.canControl) return 'Удалить проект с машины может только её владелец.';
  if (p.origin !== undefined && p.origin !== 'root') return 'С машины можно удалить только проект из папки проектов.';
  if (p.live > 0) return 'В проекте идёт сессия — закройте её, потом удаляйте.';
  return undefined;
}

/** Ask, then move the folder into the agent's trash. `null` = declined;
 *  otherwise the line to show the person and whether it worked. */
export async function deleteProjectFromMachine(
  rpc: CentralState['rpc'],
  p: { machineId: string; cwd: string; label: string; machineName: string },
): Promise<{ ok: boolean; note: string } | null> {
  const yes = await askConfirm(
    `Удалить «${p.label}» с машины ${p.machineName}?\n${p.cwd}\n\n` +
      'Папка переедет в корзину агента (~/.cc-remote/trash). Из этого интерфейса вернуть её нельзя.',
    { confirmLabel: 'Удалить с машины', danger: true },
  );
  if (!yes) return null;
  try {
    const r = await rpc<{ ok: boolean; movedTo?: string }>(p.machineId, 'projects.remove', { cwd: p.cwd });
    return { ok: true, note: r.movedTo ? `«${p.label}» — в корзине агента: ${r.movedTo}` : `«${p.label}» удалён с машины.` };
  } catch (err) {
    return { ok: false, note: describeRemoveError((err as Error).message) };
  }
}
