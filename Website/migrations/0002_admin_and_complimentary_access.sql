CREATE TABLE IF NOT EXISTS admin_accounts (
  email TEXT PRIMARY KEY NOT NULL
);

CREATE TABLE IF NOT EXISTS admin_sessions (
  token_hash TEXT PRIMARY KEY NOT NULL,
  email TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS complimentary_access (
  email TEXT PRIMARY KEY NOT NULL,
  enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
  changed_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS downloads_recent ON downloads (downloaded_at DESC, id DESC);
