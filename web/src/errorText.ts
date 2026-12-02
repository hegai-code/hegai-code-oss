/**
 * Hub / agent / RPC error text → a sentence in the person's language.
 *
 * The hub and the agents answer in English («Machine is offline.»); a person
 * should not have to read that. ONE table instead of four local translators.
 * Anything not recognised is returned as it came: a wrong guess would hide the
 * one line that says what actually happened.
 */
const RULES: [RegExp, string][] = [
  [/machine is offline/i, 'Машина не в сети.'],
  [/read-only workspace/i, 'В этой команде у вас только просмотр.'],
  [/session access denied/i, 'У вас нет доступа к этой сессии.'],
  [/session was deleted/i, 'Сессия удалена.'],
  [/session not found/i, 'Сессия не найдена.'],
  [/too many requests in flight/i, 'Слишком много запросов сразу — подождите секунду и повторите.'],
  [/request id is already in use/i, 'Запрос уже выполняется — повторите через мгновение.'],
  [/opening history is not replicated yet/i, 'История ещё загружается — повторите через минуту.'],
  [/not connected|rpc timeout|нет связи с хабом|машина не ответила вовремя/i, 'Машина не ответила — подключение потерялось. Попробуйте ещё раз.'],
];

/** Translate one known English hub error; unknown text comes back unchanged. */
export function errorText(message: string): string {
  const text = message.trim();
  for (const [re, ru] of RULES) if (re.test(text)) return ru;
  return message;
}

/** `errorText` for a caught value (`Error`, string or anything else). */
export function errorTextOf(err: unknown): string {
  return errorText(err instanceof Error ? err.message : String(err));
}
