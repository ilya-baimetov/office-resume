CREATE TABLE accounts (
  id TEXT PRIMARY KEY NOT NULL DEFAULT (lower(hex(randomblob(16)))),
  email TEXT NOT NULL UNIQUE CHECK (email = lower(trim(email)) AND length(email) BETWEEN 3 AND 254),
  created_at INTEGER NOT NULL,
  email_verified_at INTEGER,
  trial_started_at INTEGER,
  trial_ends_at INTEGER,
  is_admin INTEGER NOT NULL DEFAULT 0 CHECK (is_admin IN (0, 1)),
  complimentary_enabled INTEGER NOT NULL DEFAULT 0 CHECK (complimentary_enabled IN (0, 1)),
  complimentary_version INTEGER NOT NULL DEFAULT 0 CHECK (complimentary_version >= 0),
  notion_grant_page_id TEXT,
  notion_grant_version INTEGER,
  notion_grant_retry_at INTEGER,
  notion_user_page_id TEXT,
  notion_user_synced_at INTEGER,
  CHECK ((trial_started_at IS NULL AND trial_ends_at IS NULL)
    OR (trial_started_at IS NOT NULL AND trial_ends_at IS NOT NULL AND trial_ends_at > trial_started_at))
);

CREATE TABLE sessions (
  token_hash TEXT PRIMARY KEY NOT NULL,
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('app', 'admin')),
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL CHECK (expires_at > created_at)
);
CREATE INDEX sessions_by_account ON sessions(account_id);
CREATE INDEX sessions_expiring ON sessions(expires_at);

CREATE TABLE challenges (
  code_hash TEXT PRIMARY KEY NOT NULL,
  email TEXT NOT NULL,
  verifier_hash TEXT,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL CHECK (expires_at > created_at),
  approved_at INTEGER,
  account_id TEXT REFERENCES accounts(id) ON DELETE CASCADE,
  CHECK ((approved_at IS NULL) = (account_id IS NULL))
);
CREATE INDEX challenges_by_account ON challenges(account_id);
CREATE INDEX challenges_expiring ON challenges(expires_at);

CREATE TABLE checkouts (
  id TEXT PRIMARY KEY NOT NULL DEFAULT (lower(hex(randomblob(16)))),
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE RESTRICT,
  state TEXT NOT NULL DEFAULT 'draft' CHECK (state IN ('draft','reserved','payment_pending','paid','expired','canceled')),
  created_at INTEGER NOT NULL,
  handoff_token_hash TEXT UNIQUE,
  handoff_expires_at INTEGER NOT NULL,
  reservation_expires_at INTEGER,
  replaces_checkout_id TEXT UNIQUE,
  plan TEXT CHECK (plan IN ('monthly','yearly','lifetime')),
  intro_applied INTEGER NOT NULL DEFAULT 0 CHECK (intro_applied IN (0,1)),
  stripe_price_id TEXT,
  stripe_coupon_id TEXT,
  currency TEXT,
  subtotal_cents INTEGER,
  total_cents INTEGER,
  stripe_session_id TEXT UNIQUE,
  stripe_payment_intent_id TEXT UNIQUE,
  paid_at INTEGER,
  updates_until INTEGER,
  refunded_cents INTEGER NOT NULL DEFAULT 0 CHECK (refunded_cents >= 0),
  dispute_status TEXT,
  license_revoked_at INTEGER,
  reconcile_after INTEGER,
  UNIQUE (id, account_id),
  FOREIGN KEY (replaces_checkout_id, account_id) REFERENCES checkouts(id, account_id) ON DELETE RESTRICT,
  CHECK (state IN ('draft','expired','canceled') OR
    (plan IS NOT NULL AND reservation_expires_at IS NOT NULL AND stripe_price_id IS NOT NULL
      AND currency IS NOT NULL AND subtotal_cents IS NOT NULL AND total_cents IS NOT NULL
      AND subtotal_cents >= total_cents AND total_cents > 0)),
  CHECK (intro_applied = 0 OR stripe_coupon_id IS NOT NULL),
  CHECK (state != 'paid' OR
    (paid_at IS NOT NULL AND stripe_session_id IS NOT NULL
      AND (plan != 'lifetime' OR (updates_until IS NOT NULL AND stripe_payment_intent_id IS NOT NULL)))),
  CHECK (updates_until IS NULL OR (plan = 'lifetime' AND paid_at IS NOT NULL AND updates_until > paid_at))
);
CREATE INDEX checkouts_by_account ON checkouts(account_id);
CREATE UNIQUE INDEX checkouts_open_account ON checkouts(account_id) WHERE state IN ('reserved','payment_pending');
CREATE UNIQUE INDEX checkouts_intro_account ON checkouts(account_id)
  WHERE intro_applied = 1 AND state IN ('reserved','payment_pending','paid');
CREATE INDEX checkouts_intro_plan ON checkouts(plan, state) WHERE intro_applied = 1;
CREATE INDEX checkouts_lifetime ON checkouts(account_id, updates_until DESC)
  WHERE plan = 'lifetime' AND state = 'paid' AND license_revoked_at IS NULL;
CREATE INDEX checkouts_reconcile ON checkouts(reconcile_after)
  WHERE state IN ('reserved','payment_pending');
CREATE INDEX checkouts_handoff_expiry ON checkouts(handoff_expires_at) WHERE state = 'draft';

CREATE TABLE subscriptions (
  stripe_subscription_id TEXT PRIMARY KEY NOT NULL,
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE RESTRICT,
  checkout_id TEXT UNIQUE,
  stripe_customer_id TEXT,
  stripe_price_id TEXT,
  plan TEXT NOT NULL CHECK (plan IN ('monthly','yearly')),
  status TEXT NOT NULL,
  period_ends_at INTEGER,
  stripe_trial_ends_at INTEGER,
  updated_at INTEGER NOT NULL,
  refresh_generation INTEGER NOT NULL DEFAULT 0,
  reconcile_after INTEGER,
  FOREIGN KEY (checkout_id, account_id) REFERENCES checkouts(id, account_id) ON DELETE RESTRICT
);
CREATE INDEX subscriptions_by_account ON subscriptions(account_id, status, period_ends_at DESC);
CREATE INDEX subscriptions_reconcile ON subscriptions(reconcile_after) WHERE reconcile_after IS NOT NULL;

CREATE TABLE limits (
  key TEXT PRIMARY KEY NOT NULL,
  window_started_at INTEGER NOT NULL,
  request_count INTEGER NOT NULL CHECK (request_count > 0),
  expires_at INTEGER NOT NULL CHECK (expires_at > window_started_at)
);
CREATE INDEX limits_expiring ON limits(expires_at);

CREATE TABLE downloads (
  id TEXT PRIMARY KEY NOT NULL,
  source TEXT NOT NULL DEFAULT 'website' CHECK (source IN ('website','in_app')),
  downloaded_at INTEGER NOT NULL,
  installed_at INTEGER,
  activated_at INTEGER,
  account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
  notion_page_id TEXT,
  notion_dirty INTEGER NOT NULL DEFAULT 1 CHECK (notion_dirty IN (0,1)),
  notion_retry_at INTEGER,
  CHECK (installed_at IS NULL OR installed_at >= downloaded_at),
  CHECK (activated_at IS NULL OR (installed_at IS NOT NULL AND activated_at >= installed_at))
);
CREATE INDEX downloads_by_account ON downloads(account_id);
CREATE INDEX downloads_recent ON downloads(downloaded_at DESC, id DESC);
CREATE INDEX downloads_notion_pending ON downloads(downloaded_at, id) WHERE notion_dirty = 1;
CREATE TRIGGER downloads_notion_changed
AFTER UPDATE OF installed_at, activated_at, account_id ON downloads
WHEN OLD.installed_at IS NOT NEW.installed_at OR OLD.activated_at IS NOT NEW.activated_at OR OLD.account_id IS NOT NEW.account_id
BEGIN
  UPDATE downloads SET notion_dirty = 1 WHERE id = NEW.id;
END;

CREATE TABLE installations (
  installation_id TEXT NOT NULL,
  build INTEGER NOT NULL CHECK (build > 0),
  account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
  recorded_at INTEGER NOT NULL,
  notion_page_id TEXT,
  notion_retry_at INTEGER,
  PRIMARY KEY (installation_id, build)
);
CREATE INDEX installations_by_account ON installations(account_id);
CREATE INDEX installations_recent ON installations(recorded_at DESC, installation_id, build DESC);
CREATE INDEX installations_notion_pending ON installations(recorded_at, installation_id, build) WHERE notion_page_id IS NULL;

CREATE TABLE incidents (
  id TEXT PRIMARY KEY NOT NULL,
  account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL,
  received_at INTEGER NOT NULL,
  app_version TEXT NOT NULL,
  build INTEGER,
  log_json TEXT CHECK (log_json IS NULL OR (json_valid(log_json) AND length(CAST(log_json AS BLOB)) <= 65536)),
  resolved_at INTEGER,
  log_expires_at INTEGER,
  notion_page_id TEXT,
  notion_dirty INTEGER NOT NULL DEFAULT 1 CHECK (notion_dirty IN (0,1)),
  notion_retry_at INTEGER
);
CREATE INDEX incidents_by_account ON incidents(account_id);
CREATE INDEX incidents_recent ON incidents(received_at DESC, id DESC);
CREATE INDEX incidents_notion_pending ON incidents(received_at, id) WHERE notion_dirty = 1;
CREATE INDEX incidents_log_expiry ON incidents(log_expires_at) WHERE log_json IS NOT NULL AND log_expires_at IS NOT NULL;

CREATE TRIGGER installations_notion_account_changed
AFTER UPDATE OF account_id ON installations
WHEN OLD.account_id IS NOT NEW.account_id
BEGIN
  UPDATE installations SET notion_page_id = NULL, notion_retry_at = NULL
    WHERE installation_id = NEW.installation_id AND build = NEW.build;
END;
CREATE TRIGGER incidents_notion_account_changed
AFTER UPDATE OF account_id ON incidents
WHEN OLD.account_id IS NOT NEW.account_id
BEGIN
  UPDATE incidents SET notion_dirty = 1, notion_retry_at = NULL WHERE id = NEW.id;
END;
