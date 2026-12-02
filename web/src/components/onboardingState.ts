import { storageGet, storageSet } from '../storage.js';

/** Whether a person has finished or skipped the first-run screens. Kept out of
 *  `Onboarding.tsx` so the app shell can ask without loading that chunk. */
const KEY = 'cc-onboarding';

/** Per person, not per browser: a shared laptop greets the next account. */
export function onboardingDone(userId: string): boolean {
  return storageGet(KEY)?.split(',').includes(userId) ?? false;
}

export function markOnboardingDone(userId: string): void {
  const prev = (storageGet(KEY) ?? '').split(',').filter(Boolean);
  if (!prev.includes(userId)) storageSet(KEY, [...prev, userId].join(','));
}


/** The phone step has no hub-side tick on every hub, so «Готово» on that step
 *  is remembered here, per person, like the rest of the first-run state. */
const PHONE_KEY = 'cc-onboarding-phone';

export function phoneStepDone(userId: string): boolean {
  return storageGet(PHONE_KEY)?.split(',').includes(userId) ?? false;
}

export function markPhoneStepDone(userId: string): void {
  const prev = (storageGet(PHONE_KEY) ?? '').split(',').filter(Boolean);
  if (!prev.includes(userId)) storageSet(PHONE_KEY, [...prev, userId].join(','));
}
