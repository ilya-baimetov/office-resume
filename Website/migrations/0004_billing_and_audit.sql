ALTER TABLE checkouts ADD COLUMN stripe_customer_id TEXT;

CREATE TABLE stripe_events (
  id TEXT PRIMARY KEY,
  type TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  claim_until INTEGER NOT NULL DEFAULT 0,
  completed_at INTEGER,
  attempts INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE admin_audit_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  recorded_at INTEGER NOT NULL,
  operation TEXT NOT NULL,
  actor TEXT NOT NULL,
  target TEXT,
  outcome TEXT NOT NULL,
  details_json TEXT NOT NULL
);

CREATE INDEX admin_audit_log_recent ON admin_audit_log(recorded_at DESC, id DESC);
CREATE INDEX accounts_complimentary_active ON accounts(email) WHERE complimentary_enabled = 1;
CREATE INDEX accounts_complimentary_pending ON accounts(COALESCE(notion_grant_retry_at, 0), id)
  WHERE complimentary_version > 0;
DROP INDEX installations_recent;
CREATE INDEX installations_recent ON installations(recorded_at DESC, installation_id DESC, build DESC);
