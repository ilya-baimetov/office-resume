-- Keep the earlier resolution deadline and cap payload retention from receipt.
UPDATE incidents
SET log_expires_at = MIN(COALESCE(log_expires_at, received_at + 2592000000), received_at + 2592000000)
WHERE log_json IS NOT NULL
  AND (log_expires_at IS NULL OR log_expires_at > received_at + 2592000000);
