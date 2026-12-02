import { useCallback, useEffect, useRef, useState } from 'react';
import { hubAddress, toMillis } from '../lib.js';
import { formatCountdown, formatPairCode, pairErrorRu, pairingApi, platformRu, svgDataUri } from '../pairing.js';
import type { PairingCreated, PairingState } from '../pairing.js';

type View = 'idle' | 'busy' | 'waiting' | 'claimed' | 'approving' | 'issued' | 'expired' | 'ended';

/**
 * «Подключить телефон»: a one-time QR and code, the number both screens show,
 * and the decision on the web (docs/PHONE-PAIRING.md). Closing the component
 * cancels a pairing that has not finished.
 */
export function PairPhone({ onIssued }: { onIssued?: () => void }) {
  const [view, setView] = useState<View>('idle');
  const [created, setCreated] = useState<PairingCreated | null>(null);
  const [state, setState] = useState<PairingState | null>(null);
  const [error, setError] = useState('');
  const [now, setNow] = useState(() => Date.now());
  const live = useRef<{ id: string; view: View } | null>(null);
  const issuedCb = useRef(onIssued);
  issuedCb.current = onIssued;
  live.current = created ? { id: created.pairingId, view } : null;

  // Leaving the page / closing the tab with an unfinished pairing cancels it.
  useEffect(() => {
    const drop = () => {
      const cur = live.current;
      // After «Подключить» the decision is made: leaving must not undo it (a cancel on `issued` revokes the phone).
      if (cur && (cur.view === 'waiting' || cur.view === 'claimed')) void pairingApi.cancel(cur.id, true).catch(() => {});
    };
    window.addEventListener('pagehide', drop);
    return () => {
      window.removeEventListener('pagehide', drop);
      drop();
    };
  }, []);

  const start = useCallback(async () => {
    setError('');
    setView('busy');
    try {
      const c = await pairingApi.create();
      setCreated(c);
      setState(null);
      setNow(Date.now());
      setView('waiting');
    } catch (e) {
      setError(pairErrorRu(e));
      setView('idle');
    }
  }, []);

  const id = created?.pairingId;
  const polling = view === 'waiting' || view === 'claimed' || view === 'approving';
  useEffect(() => {
    if (!id || !polling) return;
    let stop = false;
    const tick = async () => {
      try {
        const s = await pairingApi.get(id);
        if (stop) return;
        setState(s);
        if (s.status === 'claimed') setView((v) => (v === 'approving' ? v : 'claimed'));
        else if (s.status === 'issued') {
          setView('issued');
          issuedCb.current?.();
        } else if (s.status === 'expired') setView('expired');
        else if (s.status === 'cancelled' || s.status === 'rejected') {
          setError(s.status === 'rejected' ? 'Подключение отклонено.' : 'Подключение отменено.');
          setView('ended');
        }
      } catch (e) {
        if (stop) return;
        // A poll that cannot reach the hub stays quiet and tries again; a refusal ends it.
        if (e instanceof TypeError) return;
        setError(pairErrorRu(e));
        setView('ended');
      }
    };
    const timer = setInterval(() => void tick(), 2000);
    return () => {
      stop = true;
      clearInterval(timer);
    };
  }, [id, polling]);

  // The countdown, and the expiry the poll may be slow to report.
  const expiresAt = created ? toMillis(created.expiresAt) : 0;
  useEffect(() => {
    if (view !== 'waiting' && view !== 'claimed') return;
    const timer = setInterval(() => {
      const t = Date.now();
      setNow(t);
      if (t >= expiresAt) setView('expired');
    }, 1000);
    return () => clearInterval(timer);
  }, [view, expiresAt]);

  const approve = async () => {
    if (!id) return;
    setError('');
    setView('approving');
    try {
      await pairingApi.approve(id);
    } catch (e) {
      setError(pairErrorRu(e));
      setView('ended');
    }
  };
  const decline = async () => {
    if (id) await pairingApi.cancel(id).catch(() => {});
    setError('');
    setView('ended');
  };

  const device = state?.deviceLabel ? `${state.deviceLabel} · ${platformRu(state.platform)}` : platformRu(state?.platform);
  const status =
    view === 'waiting' ? 'Ждём телефон'
    : view === 'claimed' ? 'Телефон запросил подключение'
    : view === 'approving' ? 'Подключаем телефон…'
    : view === 'issued' ? 'Телефон подключён'
    : view === 'expired' ? 'Код истёк'
    : '';

  return (
    <div className="pair-phone">
      <div className="pair-live" role="status" aria-live="polite">{status}</div>
      {error && <p className="team-help pair-error" role="alert">{error}</p>}
      {(view === 'idle' || view === 'busy') && (
        <div>
          <button className="btn primary" disabled={view === 'busy'} onClick={() => void start()}>Подключить телефон</button>
          <p className="team-help">Войдёте в приложение без пароля: отсканируйте код и подтвердите здесь.</p>
        </div>
      )}
      {view === 'ended' && <button className="btn primary" onClick={() => void start()}>Новый код</button>}
      {view === 'expired' && (
        <div className="pair-row">
          <p className="team-help">Код истёк.</p>
          <button className="btn primary" onClick={() => void start()}>Новый код</button>
        </div>
      )}
      {created && (view === 'waiting') && (
        <div className="pair-body">
          <img className="phone-qr pair-qr" src={svgDataUri(created.qrSvg)} width={176} height={176} alt="QR-код для входа в приложение на телефоне" />
          <div className="pair-info">
            <p className="team-help">Откройте приложение Hegai Code, на экране входа нажмите «Войти по QR-коду» и наведите камеру. Или нажмите «Ввести код».</p>
            <div className="pair-code" aria-label="Код для ввода в приложении">{formatPairCode(created.code)}</div>
            <p className="team-help">Сервер: <code>{hubAddress().host}</code></p>
            <p className="team-help">Код действует ещё {formatCountdown(expiresAt - now)}</p>
            <button className="btn" onClick={() => void decline()}>Отмена</button>
          </div>
        </div>
      )}
      {(view === 'claimed' || view === 'approving') && (
        <div className="pair-claimed">
          <p className="pair-device">{device}</p>
          <div className="pair-match" aria-label="Число для сверки">{state?.matchNumber ?? ''}</div>
          <p>Сверьте число на телефоне. Если оно совпадает — подключайте.</p>
          <div className="pair-row">
            <button className="btn" disabled={view === 'approving'} onClick={() => void decline()}>Отклонить</button>
            <button className="btn primary" disabled={view === 'approving'} onClick={() => void approve()}>Подключить</button>
          </div>
        </div>
      )}
      {view === 'issued' && (
        <div className="pair-row">
          <p>Телефон подключён{state?.deviceLabel ? `: ${state.deviceLabel}` : ''}. Он появится в «Где я вошёл».</p>
          <button className="btn primary" onClick={() => { setCreated(null); setState(null); setView('idle'); }}>Готово</button>
        </div>
      )}
    </div>
  );
}
