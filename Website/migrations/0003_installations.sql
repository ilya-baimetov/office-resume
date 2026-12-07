CREATE TABLE IF NOT EXISTS app_installations (
  installation_id TEXT NOT NULL,
  build INTEGER NOT NULL,
  email TEXT NOT NULL,
  recorded_at INTEGER NOT NULL,
  PRIMARY KEY (installation_id, build)
);

CREATE INDEX IF NOT EXISTS app_installations_recent ON app_installations (recorded_at DESC, installation_id, build);
