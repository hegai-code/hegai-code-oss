/**
 * Labels that arrive from agents and the hub in English or as service codes,
 * turned into words. Display only: the pace maths (`usagePace.ts`) keeps
 * reading the original label.
 */

/** «Session (5hr)», «Weekly (7 day)», «Weekly Fable» → Russian. Anything else
 *  is returned as it came. */
export function usageLabelRu(label: string): string {
  return label
    .replace(/\bSession \((\d+)\s*hrs?\)/gi, 'Сессия ($1 ч)')
    .replace(/\bSession \((\d+)\s*weeks?\)/gi, (_m, n: string) => `Сессия (${n} ${n === '1' ? 'неделя' : 'нед.'})`)
    .replace(/\bWeekly \((\d+)\s*days?\)/gi, 'Неделя ($1 дней)')
    .replace(/\bWeekly (?!\()([^:]+)/g, 'Неделя · $1')
    .replace(/\bSession\b/g, 'Сессия')
    .replace(/\bWeekly\b/g, 'Неделя');
}

/** A sign-in's label: `tool:term-sh` is a script's own sign-in, not a device. */
export function signInLabelRu(label: string | undefined | null): string | undefined {
  if (!label) return label ?? undefined;
  const m = /^tool:(.+)$/i.exec(label.trim());
  return m ? `Служебный вход: ${m[1]}` : label;
}
