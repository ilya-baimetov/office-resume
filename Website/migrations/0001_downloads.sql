CREATE TABLE IF NOT EXISTS downloads (
  id TEXT PRIMARY KEY NOT NULL,
  downloaded_at INTEGER NOT NULL,
  installed_at INTEGER,
  activated_at INTEGER,
  email TEXT
);
