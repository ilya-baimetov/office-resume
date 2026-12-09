import { isoDate } from "./accounts.js";
import { logBacklog, logFailure } from "./operations.js";

const LIMIT = 100;
export const plans = {
  monthly: { label: "Monthly", cents: 299, discount: 200, regular: "$2.99/month", introductory: "$0.99/month for 12 months, then $2.99/month", terms: "Renews monthly until canceled." },
  yearly: { label: "Yearly", cents: 1999, discount: 1000, regular: "$19.99/year", introductory: "$9.99 for the first year, then $19.99/year", terms: "Renews yearly until canceled." },
  lifetime: { label: "Lifetime", cents: 2999, discount: 1000, regular: "$29.99 once", introductory: "$19.99 once", terms: "Includes releases published within one year of purchase. Keep using eligible versions afterward. No automatic renewal." },
};

export function stripeKeyFromEnvironment(env = {}, key = env.STRIPE_SECRET_KEY ?? "") {
  if (env.STRIPE_TEST_MODE_ONLY === "true" && !/^(sk|rk|rkcs)_test_/.test(key)) return "";
  return key;
}

export function launchCatalog(env = {}) {
  return Object.fromEntries(Object.keys(plans).map(plan => [plan, {
    price: env["STRIPE_LAUNCH_PRICE_" + plan.toUpperCase()] || "",
    coupon: env["STRIPE_LAUNCH_COUPON_" + plan.toUpperCase()] || "",
  }]));
}

async function stripe(options, path, init = {}) {
  const response = await options.fetchImpl("https://api.stripe.com/v1/" + path, {
    ...init,
    headers: { authorization: "Bearer " + options.stripeSecretKey, ...init.headers },
    redirect: "manual", signal: AbortSignal.timeout(10000),
  });
  if (!response.ok) throw Object.assign(new Error("Stripe request failed."), { status: response.status });
  return response.json();
}

async function couponRemaining(plan, options) {
  const { price, coupon } = options.catalog[plan];
  if (!price || !coupon || !options.stripeSecretKey) return 0;
  const c = await stripe(options, "coupons/" + encodeURIComponent(coupon));
  if (!validCoupon(plan, coupon, c)) throw new Error("Stripe coupon does not match the launch terms");
  return c.valid ? Math.max(0, LIMIT - c.times_redeemed) : 0;
}

function validCoupon(plan, id, coupon) {
  const { duration, duration_in_months, currency, amount_off, max_redemptions, times_redeemed } = coupon;
  const durationOK = plan === "monthly" ? duration === "repeating" && duration_in_months === 12 : duration === "once";
  return coupon.id === id && durationOK && currency === "usd" && amount_off === plans[plan].discount &&
    max_redemptions === LIMIT && Number.isInteger(times_redeemed) && times_redeemed >= 0;
}

export async function checkStripeBilling(options, testMode) {
  const mode = testMode ? "test" : "live";
  const validKey = new RegExp(`^(sk|rk|rkcs)_${mode}_`).test(options.stripeSecretKey);
  const checks = [{ name: "Stripe mode", ok: validKey, detail: validKey ? mode : "Missing or wrong-mode key" }];
  if (!validKey) return checks;

  const probe = async (name, path, validate, success = () => "OK") => {
    if (!path) return { name, ok: false, detail: "Missing configuration" };
    try {
      const data = await stripe(options, path);
      return validate(data) ? { name, ok: true, detail: success(data) }
        : { name, ok: false, detail: "Unexpected Stripe response or configuration" };
    } catch (error) {
      logFailure("stripe.release_check", error, { check: name });
      return { name, ok: false, detail: Number.isInteger(error.status) ? "Stripe HTTP " + error.status : "Stripe unavailable" };
    }
  };

  checks.push(...await Promise.all(Object.entries(plans).flatMap(([plan, { label, cents }]) => {
    const { price, coupon } = options.catalog[plan];
    const interval = { monthly: "month", yearly: "year" }[plan];
    return [
      probe(label + " price", price && "prices/" + encodeURIComponent(price), object =>
        object.id === price && object.livemode === !testMode && object.active === true &&
        object.currency === "usd" && object.unit_amount === cents &&
        (interval ? object.type === "recurring" && object.recurring?.interval === interval &&
          object.recurring.interval_count === 1 && object.recurring.usage_type === "licensed"
          : object.type === "one_time")),
      probe(label + " coupon", coupon && "coupons/" + encodeURIComponent(coupon),
        object => object.livemode === !testMode && validCoupon(plan, coupon, object),
        object => object.valid ? "OK" : "Promotion unavailable"),
    ];
  })));
  const apis = [
    ["Checkout Sessions", "checkout/sessions"], ["Subscriptions", "subscriptions"],
    ["PaymentIntents and charge expansion", "payment_intents"], ["Payment Disputes", "disputes"],
  ];
  checks.push(...await Promise.all(apis.map(([name, path]) => probe(name, path + "?limit=1" +
    (path === "payment_intents" ? "&expand[]=data.latest_charge" : ""),
  object => object.object === "list" && Array.isArray(object.data) && object.data.every(row => row.livemode === !testMode)))));
  return checks;
}

function updateAnniversary(paidAt) {
  const date = new Date(paidAt);
  const month = date.getUTCMonth();
  date.setUTCFullYear(date.getUTCFullYear() + 1);
  if (date.getUTCMonth() !== month) date.setUTCDate(0); // February 29 anniversary.
  return date.getTime();
}

const ACTIVE_SUBSCRIPTIONS = "'active','trialing','past_due','unpaid','paused','incomplete'";
const OPEN_CHECKOUTS = "'reserved','payment_pending'";
const INTRO_CHECKOUTS = "'reserved','payment_pending','paid'";
const RETRY_MILLIS = 5 * 60_000;
const HOURLY_MILLIS = 60 * 60_000;
const VERIFY_AT_PERIOD_END = new Set(["active", "trialing"]);
const RECOVERABLE = new Set(["past_due", "unpaid", "paused", "incomplete"]);
const objectID = value => typeof value === "string" ? value : value?.id ?? null;

function nextSubscriptionRefresh({ status, periodEnd }, now) {
  if (VERIFY_AT_PERIOD_END.has(status)) {
    if (periodEnd > now) return periodEnd;
    return now + (periodEnd != null && now - periodEnd < HOURLY_MILLIS ? RETRY_MILLIS : HOURLY_MILLIS);
  }
  return RECOVERABLE.has(status) ? now + HOURLY_MILLIS : null;
}

export class LaunchCheckouts {
  constructor(db, options) {
    this.db = db;
    this.options = options;
  }

  async lifetime(email) {
    if (!this.db) return null;
    const row = await this.db.prepare(`SELECT c.updates_until FROM checkouts c JOIN accounts a ON a.id = c.account_id
      WHERE a.email = ? AND c.plan = 'lifetime' AND c.state = 'paid' AND c.license_revoked_at IS NULL
      ORDER BY c.updates_until DESC LIMIT 1`).bind(email).first();
    return row && { updates_until: isoDate(row.updates_until) };
  }

  async offers(email) {
    const used = email && this.db && await this.db.prepare(`SELECT 1 FROM checkouts c JOIN accounts a ON a.id = c.account_id
      WHERE a.email = ? AND c.intro_applied = 1 AND c.state IN (${INTRO_CHECKOUTS})
        AND (c.state != 'reserved' OR c.stripe_session_id IS NOT NULL OR c.reconcile_after > ?)`)
      .bind(email, this.options.nowMillis()).first();
    const counts = this.db && !used ? (await this.db.prepare(`SELECT plan, count(*) AS used FROM checkouts
      WHERE intro_applied = 1 AND state IN (${INTRO_CHECKOUTS})
        AND (state != 'reserved' OR stripe_session_id IS NOT NULL OR reconcile_after > ?)
      GROUP BY plan`).bind(this.options.nowMillis()).all()).results : [];
    return Object.fromEntries(Object.keys(plans).map(plan => [plan, { remaining:
      this.db && !used && this.options.stripeSecretKey && this.options.catalog[plan].price && this.options.catalog[plan].coupon
        ? Math.max(0, LIMIT - (counts.find(row => row.plan === plan)?.used ?? 0)) : 0 }]));
  }

  byID(id) {
    return this.db.prepare("SELECT * FROM checkouts WHERE id = ?").bind(id).first();
  }

  async reserve(entry, plan, intro) {
    const now = this.options.nowMillis();
    if (entry.state === "reserved") {
      return entry.plan === plan && entry.intro_applied === Number(intro) &&
        (entry.stripe_session_id ? entry.reservation_expires_at > now : entry.reconcile_after > now) ? entry : null;
    }
    if (entry.state !== "draft") return null;

    const { price, coupon } = this.options.catalog[plan];
    if (!price || !this.options.stripeSecretKey) throw new Error("Checkout unavailable.");
    if (intro && !await couponRemaining(plan, this.options)) return null;

    const subtotal = plans[plan].cents;
    const total = subtotal - (intro ? plans[plan].discount : 0);
    const expiresAt = (Math.ceil(now / 1000) + 35 * 60) * 1000;
    const [, reservation] = await this.db.batch([
      this.db.prepare(`UPDATE checkouts SET state = 'expired', reconcile_after = NULL
        WHERE state = 'reserved' AND stripe_session_id IS NULL AND reconcile_after <= ?`).bind(now),
      this.db.prepare(`UPDATE OR IGNORE checkouts SET state = 'reserved', plan = ?2, intro_applied = ?3,
        stripe_price_id = ?4, stripe_coupon_id = ?5, currency = 'usd', subtotal_cents = ?6, total_cents = ?7,
        reservation_expires_at = ?8, reconcile_after = ?9 + ?10,
        stripe_customer_id = COALESCE(
          (SELECT c.stripe_customer_id FROM checkouts c WHERE c.account_id = checkouts.account_id
            AND c.state = 'paid' AND c.stripe_customer_id IS NOT NULL ORDER BY c.paid_at DESC, c.id LIMIT 1),
          (SELECT s.stripe_customer_id FROM subscriptions s WHERE s.account_id = checkouts.account_id
            AND s.stripe_customer_id IS NOT NULL ORDER BY s.updated_at DESC, s.stripe_subscription_id LIMIT 1)
        )
        WHERE id = ?1 AND state = 'draft' AND handoff_expires_at > ?9
          AND (?3 = 0 OR (SELECT count(*) FROM checkouts WHERE plan = ?2 AND intro_applied = 1 AND state IN (${INTRO_CHECKOUTS})) < ?11)
          AND NOT EXISTS (SELECT 1 FROM accounts WHERE id = checkouts.account_id AND complimentary_enabled = 1)
          AND NOT EXISTS (SELECT 1 FROM checkouts owned WHERE owned.account_id = checkouts.account_id AND owned.plan = 'lifetime'
            AND owned.state = 'paid' AND owned.license_revoked_at IS NULL)
          AND NOT EXISTS (SELECT 1 FROM subscriptions WHERE account_id = checkouts.account_id AND status IN (${ACTIVE_SUBSCRIPTIONS}))
        RETURNING *`).bind(entry.id, plan, Number(intro), price, intro ? coupon : null, subtotal, total, expiresAt, now, RETRY_MILLIS, LIMIT),
    ]);
    const row = reservation.results[0];
    return row ? { ...row, email: entry.email } : null;
  }

  async release(id, state = "expired") {
    await this.db.prepare(`UPDATE checkouts SET state = ?, reconcile_after = NULL
      WHERE id = ? AND state IN (${OPEN_CHECKOUTS})`).bind(state, id).run();
  }

  async createSession(row, successURL, cancelURL) {
    const mode = row.plan === "lifetime" ? "payment" : "subscription";
    const form = new URLSearchParams({
      mode, success_url: successURL, cancel_url: cancelURL, client_reference_id: row.account_id,
      "payment_method_types[0]": "card", "line_items[0][price]": row.stripe_price_id, "line_items[0][quantity]": "1",
      "metadata[office_resume_checkout]": row.id, expires_at: String(row.reservation_expires_at / 1000),
      "adaptive_pricing[enabled]": "false",
    });
    if (row.stripe_customer_id) form.set("customer", row.stripe_customer_id);
    else {
      form.set("customer_email", row.email);
      if (mode === "payment") form.set("customer_creation", "always");
    }
    const metadata = mode === "subscription" ? "subscription_data" : "payment_intent_data";
    form.set(`${metadata}[metadata][office_resume_checkout]`, row.id);
    if (row.stripe_coupon_id) form.set("discounts[0][coupon]", row.stripe_coupon_id);

    const session = row.stripe_session_id
      ? await this.retrieveSession(row.stripe_session_id)
      : await stripe(this.options, "checkout/sessions", {
        method: "POST", body: form, headers: { "idempotency-key": "office-resume-checkout-" + row.id },
      });
    if (session.status !== "open" || !session.id || !session.url || session.amount_subtotal !== row.subtotal_cents ||
        session.amount_total !== row.total_cents || session.currency !== row.currency) {
      if (session.id && session.status === "open") {
        const closed = await stripe(this.options, "checkout/sessions/" + encodeURIComponent(session.id) + "/expire", { method: "POST" });
        if (closed.status === "expired") await this.release(row.id);
      }
      throw new Error("Stripe Checkout returned an unexpected price or state.");
    }
    const bound = await this.db.prepare(`UPDATE checkouts SET stripe_session_id = ?,
      reconcile_after = reservation_expires_at + 60000
      WHERE id = ? AND state = 'reserved' AND reservation_expires_at > ?
        AND (stripe_session_id = ? OR (stripe_session_id IS NULL AND reconcile_after > ?)) RETURNING id`)
      .bind(session.id, row.id, this.options.nowMillis(), session.id, this.options.nowMillis()).first();
    if (!bound) throw new Error("Checkout reservation expired.");
    return session.url;
  }

  async cancel(row) {
    if (!row?.stripe_session_id || !["reserved", "canceled", "expired"].includes(row.state)) return false;
    if (row.state === "canceled") return true;
    const path = "checkout/sessions/" + encodeURIComponent(row.stripe_session_id);
    const session = await stripe(this.options, path);
    if (session.status === "complete") return false;
    const closed = session.status === "expired" ? session : await stripe(this.options, path + "/expire", { method: "POST" });
    if (closed.status !== "expired" || closed.id !== row.stripe_session_id) return false;
    const result = await this.db.prepare(`UPDATE checkouts SET state = 'canceled', reconcile_after = NULL
      WHERE id = ? AND state IN ('reserved','expired','canceled') RETURNING id`).bind(row.id).first();
    return Boolean(result);
  }

  async reconcileExpired() {
    const now = this.options.nowMillis();
    const pending = await this.db.prepare(`SELECT * FROM checkouts WHERE state IN (${OPEN_CHECKOUTS})
      AND reconcile_after <= ? ORDER BY reconcile_after LIMIT 8`).bind(now).all();
    logBacklog("stripe.checkout", pending.results[0]?.reconcile_after, now);
    for (const row of pending.results) {
      // Move a failing or still-pending payment behind the other work.
      const claimed = await this.db.prepare(`UPDATE checkouts SET reconcile_after = ? WHERE id = ?
        AND state IN (${OPEN_CHECKOUTS}) AND reconcile_after = ? RETURNING id`)
        .bind(now + RETRY_MILLIS, row.id, row.reconcile_after).first();
      if (!claimed) continue;
      try {
        if (!row.stripe_session_id) {
          await this.db.prepare(`UPDATE checkouts SET state = 'expired', reconcile_after = NULL
            WHERE id = ? AND state = 'reserved' AND stripe_session_id IS NULL AND reconcile_after = ?`)
            .bind(row.id, now + RETRY_MILLIS).run();
          continue;
        }
        const session = await this.retrieveSession(row.stripe_session_id);
        if (session.status === "expired") await this.release(row.id);
        else if (session.status === "complete" && session.payment_status === "paid") {
          await this.recordPayment(row, session, session.created);
        } else if (session.status === "complete") {
          await this.paymentPending(row.id);
        }
      } catch (error) {
        logFailure("stripe.checkout", error);
      }
    }
  }

  retrieveSession(id) {
    const path = "checkout/sessions/" + encodeURIComponent(id);
    return stripe(this.options, path + "?expand[]=line_items&expand[]=subscription");
  }

  paymentPending(id) {
    return this.db.prepare(`UPDATE checkouts SET state = 'payment_pending', reconcile_after = ?
      WHERE id = ? AND state IN (${OPEN_CHECKOUTS})`).bind(this.options.nowMillis() + RETRY_MILLIS, id).run();
  }

  async webhook(event) {
    const object = event.data?.object;
    const id = object?.metadata?.office_resume_checkout;
    if (!id || !this.db) return;
    const row = await this.byID(id);
    if (!row || row.stripe_session_id !== object.id) {
      throw new Error("Stripe checkout is not bound to its reservation.");
    }
    if (event.type === "checkout.session.expired" || event.type === "checkout.session.async_payment_failed") {
      await this.release(id);
      return;
    }
    if (object.payment_status !== "paid") {
      await this.paymentPending(id);
      return;
    }
    if (row.state !== "paid") {
      if (!["reserved", "payment_pending"].includes(row.state)) throw new Error("Paid checkout is not reserved.");
      await this.recordPayment(row, await this.retrieveSession(object.id), event.created);
    }
    // Recurring checkout receipts use the webhook timestamp when it is available.
    const paidAt = event.created * 1000;
    if (row.plan !== "lifetime" && Number.isSafeInteger(paidAt) && paidAt > 0) {
      await this.db.prepare("UPDATE checkouts SET paid_at = ? WHERE id = ? AND state = 'paid' AND paid_at < ?")
        .bind(paidAt, row.id, paidAt).run();
    }
  }

  verifyPaidSession(row, session) {
    const line = session.line_items?.data?.[0];
    const lifetime = row.plan === "lifetime";
    if (session.status !== "complete" || session.payment_status !== "paid" || session.id !== row.stripe_session_id ||
        session.metadata?.office_resume_checkout !== row.id || session.client_reference_id !== row.account_id ||
        (row.stripe_customer_id && objectID(session.customer ?? session.subscription?.customer) !== row.stripe_customer_id) ||
        session.mode !== (lifetime ? "payment" : "subscription") || session.currency !== row.currency ||
        session.line_items?.has_more || session.line_items?.data?.length !== 1 || line?.quantity !== 1 ||
        line.price?.id !== row.stripe_price_id || session.amount_subtotal !== row.subtotal_cents || session.amount_total !== row.total_cents) {
      throw new Error("Checkout does not match the reserved Office Resume price.");
    }
  }

  async lifetimePayment(row, session) {
    const id = objectID(session.payment_intent);
    if (!id || (row.stripe_payment_intent_id && row.stripe_payment_intent_id !== id)) {
      throw new Error("PaymentIntent does not match the lifetime checkout.");
    }
    const intent = await stripe(this.options, "payment_intents/" + encodeURIComponent(id) + "?expand[]=latest_charge");
    const charge = intent.latest_charge;
    const paidAt = charge?.created * 1000;
    if (intent.id !== id || intent.status !== "succeeded" || intent.metadata?.office_resume_checkout !== row.id ||
        !charge?.id || objectID(charge.payment_intent) !== id || charge.status !== "succeeded" ||
        charge.paid !== true || charge.captured !== true || charge.currency !== row.currency ||
        charge.amount_captured !== row.total_cents || !Number.isSafeInteger(paidAt) || paidAt <= 0 ||
        !Number.isSafeInteger(charge.amount_refunded) || charge.amount_refunded < 0) {
      throw new Error("Stripe charge does not match the paid lifetime checkout.");
    }
    // Lifetime Checkout uses automatic card capture. The successful charge
    // anchors coverage even when Checkout or a webhook was created earlier or later.
    return { id, chargeID: charge.id, paidAt, refunded: charge.amount_refunded, disputed: charge.disputed === true, customerID: objectID(session.customer) };
  }

  saveLifetimePayment(row, payment, disputeStatus = null, repair = false) {
    return this.db.prepare(`UPDATE checkouts SET state = 'paid', paid_at = ?, updates_until = ?,
      stripe_payment_intent_id = ?, stripe_customer_id = COALESCE(?, stripe_customer_id), refunded_cents = MAX(refunded_cents, ?),
      dispute_status = CASE WHEN dispute_status = 'lost' THEN dispute_status ELSE COALESCE(?, dispute_status) END,
      license_revoked_at = CASE WHEN ? >= total_cents OR ? = 'lost'
        THEN COALESCE(license_revoked_at, ?) ELSE license_revoked_at END, reconcile_after = NULL
      WHERE id = ? AND account_id = ? AND stripe_session_id = ?
        AND (state IN (${OPEN_CHECKOUTS}) OR (? = 1 AND state = 'paid'))
      RETURNING id`).bind(payment.paidAt, updateAnniversary(payment.paidAt), payment.id, payment.customerID, payment.refunded,
      disputeStatus, payment.refunded, disputeStatus, this.options.nowMillis(), row.id, row.account_id,
      row.stripe_session_id, Number(repair)).first();
  }

  async recheckLifetime(accountID, checkoutID) {
    const row = await this.db.prepare(`SELECT * FROM checkouts WHERE account_id = ? AND id = ?
      AND plan = 'lifetime' AND stripe_session_id IS NOT NULL AND state IN ('paid', ${OPEN_CHECKOUTS})`)
      .bind(accountID, checkoutID).first();
    if (!row) return false;
    const session = await this.retrieveSession(row.stripe_session_id);
    if (session.status !== "complete" || session.payment_status !== "paid") return false;
    this.verifyPaidSession(row, session);
    const payment = await this.lifetimePayment(row, session);
    let disputeStatus = null;
    if (payment.disputed || row.dispute_status) {
      const disputes = await stripe(this.options, "disputes?limit=100&charge=" + encodeURIComponent(payment.chargeID));
      if (disputes.has_more !== false || !Array.isArray(disputes.data) || disputes.data.some(dispute =>
        objectID(dispute.payment_intent) !== payment.id || objectID(dispute.charge) !== payment.chargeID ||
        typeof dispute.status !== "string") || (!disputes.data.length && payment.disputed)) {
        throw new Error("Stripe disputes do not match the lifetime charge.");
      }
      disputeStatus = (disputes.data.find(item => item.status === "lost") ?? disputes.data[0])?.status;
    }
    return Boolean(await this.saveLifetimePayment(row, payment, disputeStatus, true));
  }

  async recordPayment(row, session, confirmedAt) {
    this.verifyPaidSession(row, session);
    if (row.plan === "lifetime") {
      await this.saveLifetimePayment(row, await this.lifetimePayment(row, session));
      return;
    }
    const paidAt = confirmedAt * 1000;
    if (!Number.isSafeInteger(paidAt) || paidAt <= 0) throw new Error("Missing payment timestamp.");
    const sub = session.subscription;
    if (!sub?.id || sub.metadata?.office_resume_checkout !== row.id) throw new Error("Subscription does not match Checkout.");
    const fields = this.subscriptionSnapshot(sub, row.stripe_price_id, row.plan);
    // Schedule a fresh read even if a subscription webhook arrived before this receipt.
    await this.db.batch([
      this.db.prepare(`INSERT INTO subscriptions
        (stripe_subscription_id, account_id, checkout_id, stripe_customer_id, stripe_price_id, plan, status,
         period_ends_at, stripe_trial_ends_at, updated_at, reconcile_after)
        SELECT ?2, account_id, id, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9 FROM checkouts
        WHERE id = ?1 AND state IN (${OPEN_CHECKOUTS})`)
        .bind(row.id, sub.id, fields.customerID, fields.price, fields.plan, fields.status,
          fields.periodEnd, fields.trialEnd, this.options.nowMillis()),
      this.db.prepare(`UPDATE checkouts SET state = 'paid', paid_at = ?, stripe_customer_id = COALESCE(?, stripe_customer_id), reconcile_after = NULL
        WHERE id = ? AND state IN (${OPEN_CHECKOUTS})`).bind(paidAt, fields.customerID, row.id),
    ]);
  }

  subscriptionSnapshot(sub, previousPrice, previousPlan) {
    const prices = new Map([
      [this.options.catalog.monthly.price, "monthly"], [this.options.catalog.yearly.price, "yearly"],
      [this.options.stripePriceMonthly, "monthly"], [this.options.stripePriceYearly, "yearly"],
    ].filter(([price]) => price));
    const item = sub.items?.data?.find(candidate => {
      const price = candidate.price?.id;
      return price && (prices.has(price) || previousPrice === price);
    });
    const price = item?.price.id ?? previousPrice;
    const plan = prices.get(price) ?? previousPlan;
    const end = item?.current_period_end ?? sub.current_period_end;
    return { price, plan, status: item ? sub.status ?? "inactive" : "inactive",
      periodEnd: Number.isFinite(end) ? end * 1000 : null,
      trialEnd: Number.isFinite(sub.trial_end) ? sub.trial_end * 1000 : null,
      customerID: objectID(sub.customer) };
  }

  async refreshSubscription(id, dueAt = null) {
    if (!/^sub_[A-Za-z0-9_]+$/.test(id ?? "")) return false;
    const now = this.options.nowMillis();
    const claim = await this.db.prepare(`UPDATE subscriptions SET refresh_generation = refresh_generation + 1, reconcile_after = ?
      WHERE stripe_subscription_id = ? AND (? IS NULL OR reconcile_after = ?) RETURNING *`)
      .bind(now + RETRY_MILLIS, id, dueAt, dueAt).first();
    if (!claim) return false;

    const sub = await stripe(this.options, "subscriptions/" + encodeURIComponent(id));
    if (sub.id !== id) throw new Error("Stripe returned a different subscription.");
    const fields = this.subscriptionSnapshot(sub, claim.stripe_price_id, claim.plan);
    const refreshedAt = this.options.nowMillis();
    await this.db.prepare(`UPDATE subscriptions SET status = ?, plan = ?, stripe_customer_id = ?, stripe_price_id = ?,
      period_ends_at = ?, stripe_trial_ends_at = ?, updated_at = ?, reconcile_after = ?
      WHERE stripe_subscription_id = ? AND refresh_generation = ?`)
      .bind(fields.status, fields.plan, fields.customerID, fields.price, fields.periodEnd, fields.trialEnd,
        refreshedAt, nextSubscriptionRefresh(fields, refreshedAt), id, claim.refresh_generation).run();
    return true;
  }

  async recheckSubscription(accountID, checkoutID) {
    const row = await this.db.prepare(`SELECT s.stripe_subscription_id FROM subscriptions s
      WHERE s.account_id = ? AND s.checkout_id = ?`).bind(accountID, checkoutID).first();
    if (row) return this.refreshSubscription(row.stripe_subscription_id);
    const checkout = await this.db.prepare(`SELECT * FROM checkouts WHERE id = ? AND account_id = ?
      AND plan IN ('monthly', 'yearly') AND stripe_session_id IS NOT NULL AND state IN (${OPEN_CHECKOUTS})`)
      .bind(checkoutID, accountID).first();
    if (!checkout) return false;
    const session = await this.retrieveSession(checkout.stripe_session_id);
    if (session.status !== "complete" || session.payment_status !== "paid") return false;
    await this.recordPayment(checkout, session, session.created);
    return true;
  }

  async subscriptionWebhook(object) {
    if (await this.refreshSubscription(object.id)) return;
    const checkoutID = object.metadata?.office_resume_checkout;
    if (checkoutID && await this.byID(checkoutID)) throw new Error("Subscription checkout is awaiting its payment receipt.");
  }

  async reconcileSubscriptions() {
    const now = this.options.nowMillis();
    const { results } = await this.db.prepare(`SELECT stripe_subscription_id, reconcile_after FROM subscriptions
      WHERE reconcile_after <= ? ORDER BY reconcile_after LIMIT 8`).bind(now).all();
    logBacklog("stripe.subscription", results[0]?.reconcile_after, now);
    for (const row of results) {
      try {
        await this.refreshSubscription(row.stripe_subscription_id, row.reconcile_after);
      } catch (error) {
        logFailure("stripe.subscription", error);
      }
    }
  }

  async paymentAdjustment(event) {
    const object = event.data?.object;
    const paymentIntent = objectID(object?.payment_intent);
    if (!paymentIntent) return;
    const checkout = await this.db.prepare(`SELECT id, total_cents FROM checkouts
      WHERE stripe_payment_intent_id = ? AND plan = 'lifetime' AND state = 'paid'`).bind(paymentIntent).first();
    if (!checkout) {
      // Charge metadata is copied from the PaymentIntent. Disputes expose the PaymentIntent ID.
      const source = event.type === "charge.refunded" ? object
        : await stripe(this.options, "payment_intents/" + encodeURIComponent(paymentIntent));
      const pendingID = source.metadata?.office_resume_checkout;
      if (pendingID && await this.byID(pendingID)) {
        throw new Error("Lifetime payment adjustment is awaiting its checkout receipt.");
      }
      return;
    }

    if (event.type === "charge.refunded") {
      const cents = object.amount_refunded;
      if (!Number.isSafeInteger(cents) || cents < 0) throw new Error("Invalid refunded amount.");
      await this.db.prepare(`UPDATE checkouts SET refunded_cents = MAX(refunded_cents, ?),
        license_revoked_at = CASE WHEN ? >= total_cents THEN COALESCE(license_revoked_at, ?) ELSE license_revoked_at END
        WHERE id = ?`).bind(cents, cents, this.options.nowMillis(), checkout.id).run();
      return;
    }

    const dispute = await stripe(this.options, "disputes/" + encodeURIComponent(object.id));
    if (objectID(dispute.payment_intent) !== paymentIntent || typeof dispute.status !== "string") {
      throw new Error("Stripe dispute does not match the payment.");
    }
    await this.db.prepare(`UPDATE checkouts SET dispute_status = ?, license_revoked_at =
      CASE WHEN ? = 'lost' THEN COALESCE(license_revoked_at, ?) ELSE license_revoked_at END WHERE id = ?`)
      .bind(dispute.status, dispute.status, this.options.nowMillis(), checkout.id).run();
  }
}
