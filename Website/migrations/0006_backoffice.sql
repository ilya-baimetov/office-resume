CREATE TABLE events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  tbl TEXT NOT NULL,
  row_id TEXT NOT NULL,
  op TEXT NOT NULL CHECK (op IN ('insert','update','delete')),
  at INTEGER NOT NULL DEFAULT (CAST(unixepoch('subsec') * 1000 AS INTEGER))
);
CREATE INDEX events_by_age ON events(at, id);

CREATE TABLE outbox_state (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  floor INTEGER NOT NULL DEFAULT 0
);
INSERT INTO outbox_state (id) VALUES (1);

CREATE TABLE tokens (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL UNIQUE,
  token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64),
  scope_read INTEGER NOT NULL CHECK (scope_read IN (0,1)),
  scope_write INTEGER NOT NULL CHECK (scope_write IN (0,1)),
  created_at INTEGER NOT NULL,
  revoked_at INTEGER,
  CHECK (scope_read OR scope_write)
);
CREATE TABLE consumers (
  token_id TEXT PRIMARY KEY REFERENCES tokens(id) ON DELETE CASCADE,
  lease TEXT,
  lease_expires_at INTEGER,
  state TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(state) AND json_type(state) = 'object')
);
CREATE TABLE idempotency (
  token_id TEXT NOT NULL REFERENCES tokens(id) ON DELETE CASCADE,
  key TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  response TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(response) AND json_type(response) = 'array'),
  PRIMARY KEY (token_id, key)
);
CREATE TABLE guard (ok INTEGER NOT NULL CONSTRAINT command_guard CHECK (ok = 1), label TEXT);
CREATE INDEX installations_backoffice_key ON installations(installation_id || '/' || CAST(build AS TEXT));

CREATE TRIGGER accounts_outbox_insert AFTER INSERT ON accounts
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('accounts', NEW.id, 'insert');
END;

CREATE TRIGGER accounts_outbox_update AFTER UPDATE ON accounts
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.id, 'delete'
    WHERE (OLD.id) IS NOT (NEW.id);
  INSERT INTO events(tbl, row_id, op) VALUES ('accounts', NEW.id, 'update');
END;

CREATE TRIGGER accounts_outbox_delete AFTER DELETE ON accounts
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('accounts', OLD.id, 'delete');
END;

CREATE TRIGGER checkouts_outbox_insert AFTER INSERT ON checkouts
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('checkouts', NEW.id, 'insert');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL AND NEW.state = 'paid';
END;

CREATE TRIGGER checkouts_outbox_update AFTER UPDATE ON checkouts
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'checkouts', OLD.id, 'delete'
    WHERE (OLD.id) IS NOT (NEW.id);
  INSERT INTO events(tbl, row_id, op) VALUES ('checkouts', NEW.id, 'update');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL AND (OLD.state = 'paid' OR NEW.state = 'paid');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL AND OLD.account_id IS NOT NEW.account_id AND OLD.state = 'paid';
END;

CREATE TRIGGER checkouts_outbox_delete AFTER DELETE ON checkouts
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('checkouts', OLD.id, 'delete');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL AND OLD.state = 'paid';
END;

CREATE TRIGGER subscriptions_outbox_insert AFTER INSERT ON subscriptions
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('subscriptions', NEW.stripe_subscription_id, 'insert');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
END;

CREATE TRIGGER subscriptions_outbox_update AFTER UPDATE ON subscriptions
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'subscriptions', OLD.stripe_subscription_id, 'delete'
    WHERE (OLD.stripe_subscription_id) IS NOT (NEW.stripe_subscription_id);
  INSERT INTO events(tbl, row_id, op) VALUES ('subscriptions', NEW.stripe_subscription_id, 'update');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL AND OLD.account_id IS NOT NEW.account_id;
END;

CREATE TRIGGER subscriptions_outbox_delete AFTER DELETE ON subscriptions
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('subscriptions', OLD.stripe_subscription_id, 'delete');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL;
END;

CREATE TRIGGER downloads_outbox_insert AFTER INSERT ON downloads
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('downloads', NEW.id, 'insert');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
END;

CREATE TRIGGER downloads_outbox_update AFTER UPDATE ON downloads
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'downloads', OLD.id, 'delete'
    WHERE (OLD.id) IS NOT (NEW.id);
  INSERT INTO events(tbl, row_id, op) VALUES ('downloads', NEW.id, 'update');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL AND OLD.account_id IS NOT NEW.account_id;
END;

CREATE TRIGGER downloads_outbox_delete AFTER DELETE ON downloads
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('downloads', OLD.id, 'delete');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL;
END;

CREATE TRIGGER installations_outbox_insert AFTER INSERT ON installations
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('installations', NEW.installation_id || '/' || CAST(NEW.build AS TEXT), 'insert');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
END;

CREATE TRIGGER installations_outbox_update AFTER UPDATE ON installations
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'installations', OLD.installation_id || '/' || CAST(OLD.build AS TEXT), 'delete'
    WHERE (OLD.installation_id || '/' || CAST(OLD.build AS TEXT)) IS NOT (NEW.installation_id || '/' || CAST(NEW.build AS TEXT));
  INSERT INTO events(tbl, row_id, op) VALUES ('installations', NEW.installation_id || '/' || CAST(NEW.build AS TEXT), 'update');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', NEW.account_id, 'update'
    WHERE NEW.account_id IS NOT NULL;
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL AND OLD.account_id IS NOT NEW.account_id;
END;

CREATE TRIGGER installations_outbox_delete AFTER DELETE ON installations
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('installations', OLD.installation_id || '/' || CAST(OLD.build AS TEXT), 'delete');
  INSERT INTO events(tbl, row_id, op) SELECT 'accounts', OLD.account_id, 'update'
    WHERE OLD.account_id IS NOT NULL;
END;

CREATE TRIGGER incidents_outbox_insert AFTER INSERT ON incidents
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('incidents', NEW.id, 'insert');
END;

CREATE TRIGGER incidents_outbox_update AFTER UPDATE ON incidents
BEGIN
  INSERT INTO events(tbl, row_id, op) SELECT 'incidents', OLD.id, 'delete'
    WHERE (OLD.id) IS NOT (NEW.id);
  INSERT INTO events(tbl, row_id, op) VALUES ('incidents', NEW.id, 'update');
END;

CREATE TRIGGER incidents_outbox_delete AFTER DELETE ON incidents
BEGIN
  INSERT INTO events(tbl, row_id, op) VALUES ('incidents', OLD.id, 'delete');
END;
