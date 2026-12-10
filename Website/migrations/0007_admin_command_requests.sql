CREATE TABLE admin_command_requests (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  key TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  response TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(response) AND json_type(response) = 'array'),
  PRIMARY KEY (account_id, key)
);
