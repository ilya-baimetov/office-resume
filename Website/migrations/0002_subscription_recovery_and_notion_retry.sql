ALTER TABLE accounts ADD COLUMN notion_user_retry_at INTEGER;

UPDATE subscriptions
SET reconcile_after = CASE
  WHEN status IN ('active', 'trialing') AND period_ends_at > unixepoch() * 1000 THEN period_ends_at
  ELSE unixepoch() * 1000 END
WHERE reconcile_after IS NULL
  AND status IN ('active', 'trialing', 'past_due', 'unpaid', 'paused', 'incomplete');
