-- Kite "Help improve Kite" storage (D1). Apply with:
--   npx wrangler d1 execute kite-telemetry --remote --file schema.sql
-- A database made before the platform column: apply migrations/0001_platform.sql once, before
-- deploying the Worker that writes it.
CREATE TABLE IF NOT EXISTS usage (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  install TEXT NOT NULL,          -- random id made by the device (UUID v4), nothing else about it
  received_at INTEGER NOT NULL,   -- ms since 1970
  app TEXT NOT NULL,              -- Kite version
  channel TEXT NOT NULL,          -- stable | beta
  platform TEXT NOT NULL DEFAULT 'macOS', -- macOS | iOS | iPadOS (X-Kite-Platform; Macs don't send it)
  report TEXT NOT NULL            -- the JSON report (counters only)
);
CREATE INDEX IF NOT EXISTS usage_install ON usage (install, received_at);
CREATE INDEX IF NOT EXISTS usage_received ON usage (received_at);   -- the all-installs daily cap

CREATE TABLE IF NOT EXISTS models (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  install TEXT NOT NULL,
  name TEXT NOT NULL,             -- search | pointer | links | nextsite ...
  schema INTEGER NOT NULL,        -- the net's feature schema version
  sha256 TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  app TEXT NOT NULL,
  channel TEXT NOT NULL,
  platform TEXT NOT NULL DEFAULT 'macOS',
  meta TEXT NOT NULL,             -- small JSON: sample counts, holdout metrics
  bytes BLOB NOT NULL             -- the .net file as Kite stores it
);
CREATE INDEX IF NOT EXISTS models_install ON models (install, received_at);
CREATE INDEX IF NOT EXISTS models_received ON models (received_at); -- the all-installs daily cap
CREATE UNIQUE INDEX IF NOT EXISTS models_unique ON models (install, name, sha256);

CREATE TABLE IF NOT EXISTS samples (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  install TEXT NOT NULL,
  name TEXT NOT NULL,             -- pointer | links | logs
  encoding TEXT NOT NULL,         -- zlib | raw
  sha256 TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  app TEXT NOT NULL,
  channel TEXT NOT NULL,
  platform TEXT NOT NULL DEFAULT 'macOS',
  meta TEXT NOT NULL,             -- small JSON: rawBytes, events
  bytes BLOB NOT NULL             -- compressed anonymous floats or diagnostic log JSON
);
CREATE INDEX IF NOT EXISTS samples_install ON samples (install, received_at);
CREATE INDEX IF NOT EXISTS samples_received ON samples (received_at);
CREATE UNIQUE INDEX IF NOT EXISTS samples_unique ON samples (install, name, sha256);
