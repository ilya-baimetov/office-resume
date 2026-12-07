ALTER TABLE downloads ADD COLUMN notion_page_id TEXT;
ALTER TABLE downloads ADD COLUMN notion_dirty INTEGER NOT NULL DEFAULT 1;
CREATE INDEX IF NOT EXISTS downloads_notion_pending ON downloads (downloaded_at, id) WHERE notion_dirty = 1;

CREATE TRIGGER IF NOT EXISTS downloads_notion_changed
AFTER UPDATE OF installed_at, activated_at, email ON downloads
WHEN OLD.installed_at IS NOT NEW.installed_at OR OLD.activated_at IS NOT NEW.activated_at OR OLD.email IS NOT NEW.email
BEGIN
  UPDATE downloads SET notion_dirty = 1 WHERE id = NEW.id;
END;

ALTER TABLE app_installations ADD COLUMN notion_page_id TEXT;
CREATE INDEX IF NOT EXISTS app_installations_notion_pending
  ON app_installations (recorded_at, installation_id, build) WHERE notion_page_id IS NULL;

ALTER TABLE complimentary_access ADD COLUMN notion_page_id TEXT;
ALTER TABLE complimentary_access ADD COLUMN notion_synced_at INTEGER;
