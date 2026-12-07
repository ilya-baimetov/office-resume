CREATE INDEX IF NOT EXISTS downloads_by_email ON downloads (email) WHERE email IS NOT NULL;
CREATE INDEX IF NOT EXISTS app_installations_by_email ON app_installations (email);

-- Revisit the previously mirrored pages to apply their page locks.
UPDATE downloads SET notion_dirty = 1 WHERE notion_dirty = 0;
UPDATE app_installations SET notion_page_id = NULL WHERE notion_page_id IS NOT NULL;
