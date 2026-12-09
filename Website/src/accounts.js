export const TRIAL_MILLIS = 15 * 86_400_000;
export const APP_SESSION_MILLIS = 90 * 86_400_000;
export const SIGN_IN_MILLIS = 15 * 60_000;

export const accountConfirmation = `
  ON CONFLICT(email) DO UPDATE SET
    email_verified_at = COALESCE(accounts.email_verified_at, excluded.email_verified_at),
    trial_started_at = COALESCE(accounts.trial_started_at, excluded.trial_started_at),
    trial_ends_at = COALESCE(accounts.trial_ends_at, excluded.trial_ends_at)
  WHERE accounts.email_verified_at IS NULL OR accounts.trial_started_at IS NULL OR accounts.trial_ends_at IS NULL`;

export function isoDate(value) {
  return value == null ? null : new Date(value).toISOString();
}

export function randomToken() {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  return Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
}
