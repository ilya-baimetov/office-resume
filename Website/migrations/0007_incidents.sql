CREATE TABLE IF NOT EXISTS incidents (
  id TEXT PRIMARY KEY,
  received_at INTEGER NOT NULL,
  account_email TEXT,
  app_version TEXT NOT NULL,
  build INTEGER,
  log_json TEXT CHECK (log_json IS NULL OR (json_valid(log_json) AND length(CAST(log_json AS BLOB)) <= 65536)),
  resolved_at INTEGER,
  log_expires_at INTEGER,
  notion_page_id TEXT,
  notion_dirty INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS incidents_recent ON incidents (received_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS incidents_notion_pending ON incidents (received_at, id) WHERE notion_dirty = 1;
CREATE INDEX IF NOT EXISTS incidents_log_expiry ON incidents (log_expires_at) WHERE log_json IS NOT NULL;
