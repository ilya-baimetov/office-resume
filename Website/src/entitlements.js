import { APP_SESSION_MILLIS, SIGN_IN_MILLIS, TRIAL_MILLIS, accountConfirmation, isoDate, randomToken } from "./accounts.js";
import { digest } from "./device-login.js";

const HANDOFF_MILLIS = 15 * 60_000;

const normalize = email => email.trim().toLowerCase();

const latestSubscription = `
  SELECT stripe_subscription_id FROM subscriptions WHERE account_id = a.id
  ORDER BY status IN ('active','trialing') DESC,
    status IN ('past_due','unpaid','paused','incomplete') DESC,
    COALESCE(period_ends_at, 0) DESC, updated_at DESC, stripe_subscription_id LIMIT 1`;

function subscription(row) {
  if (!row?.status) return null;
  return { status: row.status, plan: row.plan, validUntil: isoDate(row.period_ends_at),
    trialEndsAt: isoDate(row.stripe_trial_ends_at), customerID: row.stripe_customer_id };
}

export class D1EntitlementStore {
  constructor({ d1, now = Date.now }) {
    this.d1 = d1;
    this.now = now;
  }

  async createMagicLink(email) {
    const code = randomToken();
    const now = this.now();
    await this.d1.prepare("INSERT INTO challenges (code_hash, email, created_at, expires_at) VALUES (?, ?, ?, ?)")
      .bind(await digest(code), normalize(email), now, now + SIGN_IN_MILLIS).run();
    return code;
  }

  async exchangeMagicLink(code) {
    const key = await digest(code);
    const sessionToken = randomToken();
    const now = this.now();
    const challenge = "code_hash = ?1 AND verifier_hash IS NULL AND expires_at > ?2";
    const [, , redeemed] = await this.d1.batch([
      this.d1.prepare(`INSERT INTO accounts (email, created_at, email_verified_at, trial_started_at, trial_ends_at)
        SELECT email, ?2, ?2, ?2, ?3 FROM challenges WHERE ${challenge} ${accountConfirmation}`)
        .bind(key, now, now + TRIAL_MILLIS),
      this.d1.prepare(`INSERT INTO sessions (token_hash, account_id, kind, created_at, expires_at)
        SELECT ?3, accounts.id, 'app', ?2, ?4 FROM challenges JOIN accounts USING (email)
        WHERE ${challenge}`).bind(key, now, await digest(sessionToken), now + APP_SESSION_MILLIS),
      this.d1.prepare(`DELETE FROM challenges WHERE ${challenge} RETURNING email`).bind(key, now),
    ]);
    const email = redeemed.results[0]?.email;
    return email ? { email, sessionToken } : null;
  }

  async sessionByToken(sessionToken) {
    return this.d1.prepare(`SELECT a.id, a.email, s.created_at AS createdAt FROM sessions s
      JOIN accounts a ON a.id = s.account_id WHERE s.token_hash = ? AND s.kind = 'app' AND s.expires_at > ?`)
      .bind(await digest(sessionToken), this.now()).first();
  }

  async revokeSession(sessionToken) {
    await this.d1.prepare("DELETE FROM sessions WHERE token_hash = ? AND kind = 'app'")
      .bind(await digest(sessionToken)).run();
  }

  async accessByToken(sessionToken) {
    const row = await this.d1.prepare(`SELECT a.complimentary_enabled, a.trial_ends_at,
      s.status, s.plan, s.period_ends_at, s.stripe_trial_ends_at, s.stripe_customer_id,
      (SELECT MAX(updates_until) FROM checkouts WHERE account_id = a.id AND plan = 'lifetime'
        AND state = 'paid' AND license_revoked_at IS NULL) AS updates_until
      FROM sessions app JOIN accounts a ON a.id = app.account_id
      LEFT JOIN subscriptions s ON s.stripe_subscription_id = (${latestSubscription})
      WHERE app.token_hash = ? AND app.kind = 'app' AND app.expires_at > ?`)
      .bind(await digest(sessionToken), this.now()).first();
    return row && { complimentary: row.complimentary_enabled === 1, trialEndsAt: row.trial_ends_at,
      subscription: subscription(row), updatesUntil: isoDate(row.updates_until) };
  }

  async complimentary(email) {
    const row = await this.d1.prepare("SELECT complimentary_enabled FROM accounts WHERE email = ?").bind(normalize(email)).first();
    return row?.complimentary_enabled === 1;
  }

  async subscriptionByEmail(email) {
    const row = await this.d1.prepare(`SELECT s.* FROM accounts a LEFT JOIN subscriptions s
      ON s.stripe_subscription_id = (${latestSubscription}) WHERE a.email = ?`).bind(normalize(email)).first();
    return subscription(row);
  }

  async createBillingEntry(email) {
    const handoff = randomToken();
    const now = this.now();
    const row = await this.d1.prepare(`INSERT INTO checkouts (account_id, created_at, handoff_expires_at, handoff_token_hash)
      SELECT id, ?, ?, ? FROM accounts WHERE email = ? RETURNING id`)
      .bind(now, now + HANDOFF_MILLIS, await digest(handoff), normalize(email)).first();
    if (!row) throw new Error("Checkout account is unavailable.");
    return handoff;
  }

  async billingEntryByToken(handoff, { allowUsed = false, forCancel = false } = {}) {
    const now = this.now();
    return this.d1.prepare(`SELECT c.*, a.email FROM checkouts c JOIN accounts a ON a.id = c.account_id
      WHERE c.handoff_token_hash = ? AND
      ((c.handoff_expires_at > ? AND (c.state = 'draft' OR ? = 1)) OR
       (? = 1 AND c.state IN ('reserved','canceled','expired') AND c.reservation_expires_at > ?))`)
      .bind(await digest(handoff), now, Number(allowUsed), Number(forCancel), now).first();
  }

  async replaceBillingEntry(checkoutID) {
    const replacement = randomToken();
    const now = this.now();
    const row = await this.d1.prepare(`INSERT INTO checkouts
      (account_id, created_at, handoff_expires_at, handoff_token_hash, replaces_checkout_id)
      SELECT account_id, ?, ?, ?, id FROM checkouts
      WHERE id = ? AND state = 'canceled' AND stripe_session_id IS NOT NULL AND reservation_expires_at > ?
      ON CONFLICT(replaces_checkout_id) DO NOTHING RETURNING id`)
      .bind(now, now + HANDOFF_MILLIS, await digest(replacement), checkoutID, now).first();
    return row ? replacement : null;
  }
}
