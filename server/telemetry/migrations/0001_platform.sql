-- Adds the sender's platform (macOS | iOS | iPadOS) to a database made before it.
-- Run once, before deploying the Worker that writes the column:
--   npx wrangler d1 execute kite-telemetry --remote --file migrations/0001_platform.sql
-- Rows already there came from Macs (iPhone and iPad builds had not shipped).
ALTER TABLE usage ADD COLUMN platform TEXT NOT NULL DEFAULT 'macOS';
ALTER TABLE models ADD COLUMN platform TEXT NOT NULL DEFAULT 'macOS';
ALTER TABLE samples ADD COLUMN platform TEXT NOT NULL DEFAULT 'macOS';
