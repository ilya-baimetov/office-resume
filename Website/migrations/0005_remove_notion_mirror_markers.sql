DROP TRIGGER downloads_notion_changed;
DROP TRIGGER installations_notion_account_changed;
DROP TRIGGER incidents_notion_account_changed;

DROP INDEX downloads_notion_pending;
DROP INDEX installations_notion_pending;
DROP INDEX incidents_notion_pending;

ALTER TABLE accounts DROP COLUMN notion_user_page_id;
ALTER TABLE accounts DROP COLUMN notion_user_synced_at;
ALTER TABLE accounts DROP COLUMN notion_user_retry_at;
ALTER TABLE downloads DROP COLUMN notion_page_id;
ALTER TABLE downloads DROP COLUMN notion_dirty;
ALTER TABLE downloads DROP COLUMN notion_retry_at;
ALTER TABLE installations DROP COLUMN notion_page_id;
ALTER TABLE installations DROP COLUMN notion_retry_at;
ALTER TABLE incidents DROP COLUMN notion_page_id;
ALTER TABLE incidents DROP COLUMN notion_dirty;
ALTER TABLE incidents DROP COLUMN notion_retry_at;
