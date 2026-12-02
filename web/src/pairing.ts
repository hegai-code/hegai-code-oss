import { ApiError, apiJson } from './api.js';

/**
 * Phone sign-in by QR (docs/PHONE-PAIRING.md): the web side. The pure helpers
 * (code format, error words, the `/pair` fragment) live here so they are
 * testable without a DOM.
 */

export type PairingStatus = 'pending' | 'claimed' | 'approved' | 'issued' | 'cancelled' | 'expired' | 'rejected';

export type PairingCreated = { pairingId: string; code: string; qrSvg: string; link: string; expiresAt: number };
export type PairingState = {
  status: PairingStatus;
  deviceLabel?: string;
  platform?: 'ios' | 'android';
  matchNumber?: number;
  expiresAt: number;
};

export const pairingApi = {
  create: () => apiJson<PairingCreated>('/api/auth/pairings', { method: 'POST', body: '{}' }),
  get: (id: string) => apiJson<PairingState>(`/api/auth/pairings/${encodeURIComponent(id)}`),
  approve: (id: string) => apiJson<{ status: PairingStatus }>(`/api/auth/pairings/${encodeURIComponent(id)}/approve`, { method: 'POST', body: '{}' }),
  cancel: (id: string, keepalive = false) =>
    apiJson<{ status: PairingStatus }>(`/api/auth/pairings/${encodeURIComponent(id)}/cancel`, { method: 'POST', body: '{}', keepalive }),
};

/** `ABCD1234` / `abcd-1234` → `ABCD-1234`; anything not 8 base32 chars → null. */
const CODE_CHARS = /^[0-9A-HJKMNP-TV-Z]{8}$/;
export function parsePairCode(input: string): string | null {
  const raw = input.replace(/[\s-]/g, '').toUpperCase().replace(/O/g, '0').replace(/[IL]/g, '1');
  return CODE_CHARS.test(raw) ? `${raw.slice(0, 4)}-${raw.slice(4)}` : null;
}

export function formatPairCode(code: string): string {
  return parsePairCode(code) ?? code;
}

const ERROR_RU: Record<string, string> = {
  invalid_code: 'Код не подошёл. Создайте новый.',
  expired: 'Код истёк. Создайте новый.',
  already_claimed: 'Этот код уже использован другим телефоном.',
  rejected: 'Подключение отклонено.',
  cancelled: 'Подключение отменено.',
  not_approved: 'Подключение ещё не подтверждено.',
  rate_limited: 'Слишком много попыток. Подождите минуту и повторите.',
  account_inactive: 'Аккаунт сейчас не активен — подключить телефон нельзя.',
};

/** The hub's `error` code (an `ApiError`'s message) in Russian words. */
export function pairErrorRu(error: unknown): string {
  if (error instanceof ApiError) {
    const known = ERROR_RU[error.message];
    if (known) return known;
    if (error.status === 429) return ERROR_RU.rate_limited!;
    if (error.status === 401 || error.status === 403) return 'Нет доступа. Войдите заново и повторите.';
    return 'Не удалось подключить телефон. Попробуйте ещё раз.';
  }
  return 'Нет связи с сервером. Проверьте сеть и повторите.';
}

/** `#p=<secret>` of `/pair` → the secret, or null when it is not 43 base64url chars. */
export function parsePairHash(hash: string): string | null {
  const m = /^#?p=([A-Za-z0-9_-]{43})$/.exec(hash);
  return m ? m[1]! : null;
}

export function pairAppLink(origin: string, secret: string): string {
  return `ccremote://connect?hub=${encodeURIComponent(origin)}&pair=${encodeURIComponent(secret)}`;
}

/** An SVG from our own hub as an image source: as an `<img>` it cannot run script. */
export function svgDataUri(svg: string): string {
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
}

/** `4:07` for the seconds left (never negative). */
export function formatCountdown(msLeft: number): string {
  const s = Math.max(0, Math.ceil(msLeft / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

export function platformRu(p?: string): string {
  return p === 'ios' ? 'iPhone' : p === 'android' ? 'Android' : 'Телефон';
}
