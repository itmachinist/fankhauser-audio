-- Fankhauser Audio Database Schema

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

CREATE TABLE users (
    id SERIAL PRIMARY KEY,
    username VARCHAR(50) NOT NULL UNIQUE,
    email VARCHAR(100) NOT NULL UNIQUE,
    password_hash VARCHAR(255) NOT NULL,
    is_admin BOOLEAN DEFAULT FALSE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE books (
    id SERIAL PRIMARY KEY,
    title VARCHAR(200) NOT NULL,
    author VARCHAR(100) NOT NULL,
    description TEXT,
    cover_image_path VARCHAR(255),
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE tracks (
    id SERIAL PRIMARY KEY,
    book_id INTEGER REFERENCES books(id) ON DELETE CASCADE NOT NULL,
    title VARCHAR(100) NOT NULL,
    track_number INTEGER NOT NULL,
    file_path VARCHAR(255),
    duration_seconds INTEGER,
    chapters JSONB,
    file_size_bytes BIGINT,
    audio_codec VARCHAR(20),
    audio_bitrate INTEGER,
    audio_channels SMALLINT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE user_library (
    id SERIAL PRIMARY KEY,
    user_id INTEGER REFERENCES users(id) ON DELETE CASCADE NOT NULL,
    book_id INTEGER REFERENCES books(id) ON DELETE RESTRICT NOT NULL,
    granted_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    granted_by INTEGER REFERENCES users(id),
    UNIQUE(user_id, book_id)
);

CREATE TABLE playback_progress (
    id SERIAL PRIMARY KEY,
    user_id INTEGER REFERENCES users(id) ON DELETE CASCADE NOT NULL,
    track_id INTEGER REFERENCES tracks(id) ON DELETE CASCADE NOT NULL,
    position_seconds INTEGER NOT NULL DEFAULT 0,
    last_updated TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (user_id, track_id)
);

CREATE INDEX idx_user_library_user_id ON user_library(user_id);
CREATE INDEX idx_user_library_book_id ON user_library(book_id);
CREATE INDEX idx_playback_progress_user_id ON playback_progress(user_id);
CREATE INDEX idx_playback_progress_track_id ON playback_progress(track_id);
CREATE INDEX idx_tracks_book_id ON tracks(book_id);
