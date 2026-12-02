import { useEffect, useState } from 'react';
import { StoreButtons } from './components/PhoneApps.js';
import { APP_STORE_URL, hubAddress, isAndroidUa, isIosUa, PLAY_URL } from './lib.js';
import { pairAppLink, parsePairHash } from './pairing.js';

/**
 * `/pair#p=<secret>` — what the pairing QR opens. The secret is in the
 * fragment: it is read once and removed from the address bar and history. The
 * page never claims the pairing itself; the app does, on the person's tap.
 */
export function PairPage() {
  const [secret] = useState(() => parsePairHash(location.hash));
  useEffect(() => {
    if (location.hash) history.replaceState(null, '', location.pathname + location.search);
  }, []);
  const ios = isIosUa();
  const android = isAndroidUa();
  const phone = ios || android;
  const { origin } = hubAddress();
  return (
    <div className="auth-screen">
      <div className="auth-card app-page">
        <h1>Подключить телефон</h1>
        {phone && secret ? (
          <>
            <p>Откройте приложение Hegai Code — оно подключится к вашему аккаунту после подтверждения на компьютере.</p>
            <a className="btn primary app-connect" href={pairAppLink(origin, secret)}>Открыть в приложении</a>
            <p className="team-help">Ещё нет приложения? Установите его и вернитесь к этой странице.</p>
            <div className="store-buttons">
              <a className="btn" href={ios ? APP_STORE_URL : PLAY_URL}>{ios ? 'App Store' : 'Google Play'}</a>
            </div>
          </>
        ) : phone ? (
          <>
            <p>Ссылка неполная или устарела. Создайте новый код на компьютере: Настройки → Приложения → «Подключить телефон».</p>
            <div className="store-buttons">
              <a className="btn" href={ios ? APP_STORE_URL : PLAY_URL}>{ios ? 'App Store' : 'Google Play'}</a>
            </div>
          </>
        ) : (
          <>
            <p>Отсканируйте этот код в приложении Hegai Code на телефоне: на экране входа нажмите «Войти по QR-коду».</p>
            <StoreButtons />
          </>
        )}
      </div>
    </div>
  );
}
