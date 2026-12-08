const LIMIT = 100;
export const plans = {
  monthly: { label: "Monthly", cents: 299, discount: 200, regular: "$2.99/month", introductory: "$0.99/month for 12 months, then $2.99/month", terms: "Renews monthly until canceled." },
  yearly: { label: "Yearly", cents: 1999, discount: 1000, regular: "$19.99/year", introductory: "$9.99 for the first year, then $19.99/year", terms: "Renews yearly until canceled." },
  lifetime: { label: "Lifetime", cents: 2999, discount: 1000, regular: "$29.99 once", introductory: "$19.99 once", terms: "Includes releases published within one year of purchase. Keep using eligible versions afterward. No automatic renewal." },
};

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
  if (!response.ok) throw new Error("Stripe returned HTTP " + response.status);
  return response.json();
}

async function couponRemaining(plan, options) {
  const { price, coupon } = options.catalog[plan];
  if (!price || !coupon || !options.stripeSecretKey) return 0;
  const c = await stripe(options, "coupons/" + encodeURIComponent(coupon));
  const durationOK = plan === "monthly" ? c.duration === "repeating" && c.duration_in_months === 12 : c.duration === "once";
  if (c.id !== coupon || !durationOK || c.currency !== "usd" || c.amount_off !== plans[plan].discount ||
      c.max_redemptions !== LIMIT || !Number.isInteger(c.times_redeemed)) {
    throw new Error("Stripe coupon does not match the launch terms");
  }
  return c.valid ? Math.max(0, LIMIT - c.times_redeemed) : 0;
}

function updateAnniversary(paidAt) {
  const date = new Date(paidAt);
  const month = date.getUTCMonth();
  date.setUTCFullYear(date.getUTCFullYear() + 1);
  if (date.getUTCMonth() !== month) date.setUTCDate(0); // February 29 anniversary.
  return date.toISOString();
}

export class LaunchCheckouts {
  constructor(db, options) {
    this.db = db;
    this.options = options;
  }

  async lifetime(email) {
    if (!this.db) return null;
    return this.db.prepare("SELECT updates_until FROM launch_checkouts WHERE email=? AND plan='lifetime' AND state='paid' ORDER BY updates_until DESC LIMIT 1")
      .bind(email).first();
  }

  async remaining(plan) {
    const stripeCount = await couponRemaining(plan, this.options);
    if (!stripeCount) return 0;
    const counts = await this.db.prepare("SELECT COUNT(*) AS used FROM launch_checkouts WHERE plan=? AND intro=1 AND state!='expired'")
      .bind(plan).first();
    return Math.max(0, Math.min(stripeCount, LIMIT - counts.used));
  }

  async offers(email) {
    const used = email && this.db && await this.db.prepare("SELECT 1 AS used FROM launch_checkouts WHERE email=? AND intro=1 AND state!='expired'")
      .bind(email).first();
    return Object.fromEntries(await Promise.all(Object.keys(plans).map(async plan =>
      [plan, { remaining: used ? 0 : await this.remaining(plan) }])));
  }

  byEntry(token) {
    return this.db.prepare("SELECT * FROM launch_checkouts WHERE entry_token=?").bind(token).first();
  }

  async reserve(entry, email, plan, intro) {
    const { price } = this.options.catalog[plan];
    if (!price || !this.db) throw new Error("Launch checkout is unavailable.");
    if (intro && !await this.remaining(plan)) return null;
    const amount = plans[plan].cents - (intro ? plans[plan].discount : 0);
    const expiresAt = (Math.ceil(this.options.nowMillis() / 1000) + 35 * 60) * 1000;
    // A session ID is persisted before its URL is returned. Entries without an ID cannot be paid by a buyer.
    await this.db.prepare("UPDATE launch_checkouts SET state='expired' WHERE state='reserved' AND stripe_session_id IS NULL AND expires_at<=?")
      .bind(this.options.nowMillis()).run();
    // One SQLite write transaction serializes the cap check. Partial unique indexes cover simultaneous plans and tabs.
    return this.db.prepare(`
      INSERT OR IGNORE INTO launch_checkouts(entry_token,email,plan,intro,state,price_id,amount_due,expires_at)
      SELECT ?1,?2,?3,?4,'reserved',?5,?6,?7
      WHERE (?4=0 OR (SELECT COUNT(*) FROM launch_checkouts WHERE plan=?3 AND intro=1 AND state!='expired') < ?8)
        AND NOT EXISTS (SELECT 1 FROM launch_checkouts WHERE email=?2 AND plan='lifetime' AND state='paid')
        AND NOT EXISTS (SELECT 1 FROM subscriptions WHERE email=?2 AND status IN ('active','trialing','past_due','unpaid','paused','incomplete'))
      RETURNING *`).bind(entry, email, plan, Number(intro), price, amount, expiresAt, LIMIT).first();
  }

  async release(entry) {
    await this.db.prepare("UPDATE launch_checkouts SET state='expired' WHERE entry_token=? AND state='reserved'").bind(entry).run();
  }

  async createSession(row, successURL, cancelURL) {
    const { options } = this;
    const { plan, email, entry_token: entry } = row;
    const mode = plan === "lifetime" ? "payment" : "subscription";
    const form = new URLSearchParams({
      mode, success_url: successURL, cancel_url: cancelURL, customer_email: email, client_reference_id: email,
      "payment_method_types[0]": "card", "line_items[0][price]": row.price_id, "line_items[0][quantity]": "1",
      "metadata[office_resume_checkout]": entry, expires_at: String(row.expires_at / 1000),
      "adaptive_pricing[enabled]": "false",
    });
    if (mode === "subscription") {
      form.set("subscription_data[metadata][email]", email);
      form.set("subscription_data[metadata][office_resume_checkout]", entry);
    }
    if (row.intro) form.set("discounts[0][coupon]", options.catalog[plan].coupon);
    const session = await stripe(options, "checkout/sessions", {
      method: "POST", body: form, headers: { "idempotency-key": "office-resume-checkout-" + entry },
    });
    if (!session.id || !session.url || session.amount_subtotal !== plans[plan].cents ||
        session.amount_total !== row.amount_due || session.currency !== "usd") {
      throw new Error("Stripe Checkout returned an unexpected price.");
    }
    const bound = await this.db.prepare("UPDATE launch_checkouts SET stripe_session_id=? WHERE entry_token=? AND state='reserved' RETURNING entry_token")
      .bind(session.id, entry).first();
    if (!bound) throw new Error("Checkout reservation expired.");
    return session.url;
  }

  async cancel(row) {
    if (!row?.stripe_session_id || row.state !== "reserved") return false;
    const path = "checkout/sessions/" + encodeURIComponent(row.stripe_session_id);
    const session = await stripe(this.options, path);
    if (session.status === "complete") return false;
    const closed = session.status === "expired" ? session : await stripe(this.options, path + "/expire", { method: "POST" });
    if (closed.status !== "expired" || closed.id !== row.stripe_session_id) return false;
    await this.release(row.entry_token);
    return true;
  }

  async reconcileExpired() {
    const cutoff = this.options.nowMillis() - 60_000;
    const pending = await this.db.prepare("SELECT * FROM launch_checkouts WHERE state='reserved' AND expires_at < ? ORDER BY expires_at LIMIT 8")
      .bind(cutoff).all();
    for (const row of pending.results) {
      if (!row.stripe_session_id) {
        await this.release(row.entry_token);
        continue;
      }
      // A local deadline cannot release a paid slot while its Stripe webhook is delayed.
      const session = await this.retrieveSession(row.stripe_session_id);
      if (session.status === "expired") await this.release(row.entry_token);
      if (session.status === "complete" && session.payment_status === "paid") {
        // Session creation is the earliest possible purchase time. The signed completion
        // event later resolves the exact anniversary without granting unearned releases.
        await this.recordPayment(row, session, session.created);
      }
    }
  }

  retrieveSession(id) {
    const path = "checkout/sessions/" + encodeURIComponent(id);
    return stripe(this.options, path + "?expand[]=line_items&expand[]=subscription");
  }

  async webhook(event) {
    const object = event.data?.object;
    const entry = object?.metadata?.office_resume_checkout;
    if (!entry || !this.db) return;
    const row = await this.byEntry(entry);
    if (!row || row.state === "expired" || row.stripe_session_id !== object.id) return;
    if (event.type === "checkout.session.expired" && object.status === "expired") {
      await this.release(entry);
      return;
    }
    if (event.type !== "checkout.session.completed" || object.payment_status !== "paid") return;
    if (row.state === "reserved") {
      await this.recordPayment(row, await this.retrieveSession(object.id), event.created);
    }
    const confirmedAt = event.created * 1000;
    if (Number.isSafeInteger(confirmedAt) && confirmedAt > 0) {
      await this.db.prepare("UPDATE launch_checkouts SET paid_at=?, updates_until=? WHERE entry_token=? AND state='paid' AND paid_at<?")
        .bind(confirmedAt, row.plan === "lifetime" ? updateAnniversary(confirmedAt) : null, entry, confirmedAt).run();
    }
  }

  async recordPayment(row, session, confirmedAt) {
    const entry = row.entry_token;
    const line = session.line_items?.data?.[0];
    const lifetime = row.plan === "lifetime";
    if (session.status !== "complete" || session.payment_status !== "paid" || session.id !== row.stripe_session_id ||
        session.metadata?.office_resume_checkout !== entry || session.client_reference_id !== row.email ||
        session.mode !== (lifetime ? "payment" : "subscription") || session.currency !== "usd" ||
        session.line_items?.has_more || session.line_items?.data?.length !== 1 || line?.quantity !== 1 ||
        line.price?.id !== row.price_id || line.price.id !== this.options.catalog[row.plan].price ||
        session.amount_subtotal !== plans[row.plan].cents || session.amount_total !== row.amount_due) {
      throw new Error("Checkout does not match the reserved Office Resume price.");
    }
    const paidAt = confirmedAt * 1000;
    if (!Number.isSafeInteger(paidAt) || paidAt <= 0) throw new Error("Missing payment timestamp.");
    let updatesUntil = null;
    let subID = null;
    const writes = [];
    if (lifetime) {
      updatesUntil = updateAnniversary(paidAt);
    } else {
      const subscription = session.subscription;
      if (!subscription?.id || subscription.metadata?.office_resume_checkout !== entry ||
          !subscription.items?.data?.some(item => item.price?.id === row.price_id)) throw new Error("Subscription does not match Checkout.");
      subID = subscription.id;
      const fields = subscriptionFields(row.plan, row.price_id, subscription);
      // Save both the paid receipt and its initial recurring state in the same D1 transaction.
      writes.push(this.db.prepare(`
        INSERT INTO subscriptions(email, status, plan, valid_until, trial_ends_at, customer_id)
        SELECT email, ?2, plan, ?3, ?4, ?5 FROM launch_checkouts WHERE entry_token=?1 AND state='reserved'
        ON CONFLICT(email) DO UPDATE SET status=excluded.status, plan=excluded.plan, valid_until=excluded.valid_until,
          trial_ends_at=excluded.trial_ends_at, customer_id=excluded.customer_id
      `).bind(entry, fields.status, fields.validUntil, fields.trialEndsAt, fields.customerID));
    }
    writes.push(this.db.prepare("UPDATE launch_checkouts SET state='paid', paid_at=?, updates_until=?, stripe_subscription_id=? WHERE entry_token=? AND state='reserved'")
      .bind(paidAt, updatesUntil, subID, entry));
    await this.db.batch(writes);
  }
}

export function subscriptionFields(plan, price, sub) {
  const item = sub.items?.data?.find(item => item.price?.id === price);
  const end = item?.current_period_end ?? sub.current_period_end;
  return {
    status: sub.status ?? "inactive", plan,
    validUntil: Number.isFinite(end) ? new Date(end * 1000).toISOString() : null,
    trialEndsAt: sub.trial_end ? new Date(sub.trial_end * 1000).toISOString() : null,
    customerID: typeof sub.customer === "string" ? sub.customer : sub.customer?.id ?? null,
  };
}
