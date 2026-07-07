-- Add encoding metadata columns for existing databases.
-- Run: psql "$DATABASE_URL" -f db/migrate-encoding.sql

ALTER TABLE tracks ADD COLUMN IF NOT EXISTS file_size_bytes BIGINT;
ALTER TABLE tracks ADD COLUMN IF NOT EXISTS audio_codec VARCHAR(20);
ALTER TABLE tracks ADD COLUMN IF NOT EXISTS audio_bitrate INTEGER;
ALTER TABLE tracks ADD COLUMN IF NOT EXISTS audio_channels SMALLINT;
