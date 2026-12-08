-- An open Stripe Checkout holds a slot. Only a confirmed payment counts as a sale.
CREATE TABLE launch_checkouts (
  entry_token TEXT PRIMARY KEY NOT NULL,
  email TEXT NOT NULL,
  plan TEXT NOT NULL CHECK (plan IN ('monthly', 'yearly', 'lifetime')),
  intro INTEGER NOT NULL CHECK (intro IN (0, 1)),
  state TEXT NOT NULL CHECK (state IN ('reserved', 'paid', 'expired')),
  price_id TEXT NOT NULL,
  amount_due INTEGER NOT NULL CHECK (amount_due > 0),
  stripe_session_id TEXT UNIQUE,
  stripe_subscription_id TEXT UNIQUE,
  expires_at INTEGER NOT NULL,
  paid_at INTEGER,
  updates_until TEXT
);
CREATE UNIQUE INDEX launch_open_email ON launch_checkouts(email) WHERE state = 'reserved';
CREATE UNIQUE INDEX launch_discount_email ON launch_checkouts(email) WHERE intro = 1 AND state != 'expired';
CREATE INDEX launch_plan_availability ON launch_checkouts(plan, state) WHERE intro = 1;
CREATE INDEX launch_lifetime_email ON launch_checkouts(email) WHERE plan = 'lifetime' AND state = 'paid';
