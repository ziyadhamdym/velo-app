import { DatabaseSync } from 'node:sqlite';
import fs from 'node:fs';
import path from 'node:path';

/**
 * Relational metadata & collaboration database (Section 20).
 * Strictly stores lightweight metadata, comments, spatial anchors, questions, polls, and tasks.
 * Never stores video or audio blobs.
 */
export function openMetadataDatabase(dbPath = ':memory:') {
  if (dbPath !== ':memory:') {
    fs.mkdirSync(path.dirname(dbPath), { recursive: true });
  }
  const db = new DatabaseSync(dbPath);
  db.exec('PRAGMA journal_mode = WAL;');
  db.exec('PRAGMA foreign_keys = ON;');
  db.exec('PRAGMA busy_timeout = 5000;');

  db.exec(`
    CREATE TABLE IF NOT EXISTS users (
      id TEXT PRIMARY KEY NOT NULL,
      auth_subject TEXT NOT NULL UNIQUE,
      token_hash TEXT NOT NULL UNIQUE,
      display_name TEXT NOT NULL,
      account_status TEXT NOT NULL DEFAULT 'active' CHECK (account_status IN ('active', 'suspended')),
      created_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS recordings (
      id TEXT PRIMARY KEY NOT NULL,
      client_recording_id TEXT NOT NULL,
      owner_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      provider_type TEXT NOT NULL CHECK (provider_type IN ('google_drive', 'onedrive', 'dropbox', 'youtube', 's3_compatible', 'local_only')),
      provider_file_id TEXT NOT NULL,
      provider_resource_key TEXT,
      playback_mode TEXT NOT NULL CHECK (playback_mode IN ('google_drive_embed', 'direct_media_html5', 'youtube_embed')),
      playback_url TEXT NOT NULL,
      fallback_web_view_url TEXT,
      title TEXT NOT NULL,
      duration_seconds REAL NOT NULL DEFAULT 0 CHECK (duration_seconds >= 0),
      width INTEGER NOT NULL DEFAULT 1920 CHECK (width > 0),
      height INTEGER NOT NULL DEFAULT 1080 CHECK (height > 0),
      version INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
      availability_status TEXT NOT NULL DEFAULT 'ready' CHECK (availability_status IN ('ready', 'processing', 'deleted', 'provider_unavailable', 'quota_exceeded')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE (owner_id, client_recording_id)
    );
    CREATE INDEX IF NOT EXISTS idx_recordings_owner ON recordings(owner_id, created_at DESC);

    CREATE TABLE IF NOT EXISTS share_links (
      id TEXT PRIMARY KEY NOT NULL,
      recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
      public_id TEXT NOT NULL UNIQUE,
      visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'anyone_with_link', 'restricted')),
      status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked')),
      expires_at TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_share_links_public_id ON share_links(public_id);

    CREATE TABLE IF NOT EXISTS collaborators (
      id TEXT PRIMARY KEY NOT NULL,
      recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
      user_id TEXT REFERENCES users(id) ON DELETE CASCADE,
      collaborator_email TEXT,
      role TEXT NOT NULL DEFAULT 'viewer' CHECK (role IN ('viewer', 'commenter', 'editor')),
      access_status TEXT NOT NULL DEFAULT 'active' CHECK (access_status IN ('active', 'revoked')),
      created_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS comments (
      id TEXT PRIMARY KEY NOT NULL,
      recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
      recording_version INTEGER NOT NULL DEFAULT 1,
      author_id TEXT REFERENCES users(id) ON DELETE SET NULL,
      author_token_hash TEXT,
      author_name TEXT NOT NULL,
      is_anonymous INTEGER NOT NULL DEFAULT 0,
      parent_comment_id TEXT REFERENCES comments(id) ON DELETE CASCADE,
      body TEXT NOT NULL,
      timestamp_ms INTEGER CHECK (timestamp_ms IS NULL OR timestamp_ms >= 0),
      is_manual_timestamp INTEGER NOT NULL DEFAULT 0,
      spatial_json TEXT,
      status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_comments_recording ON comments(recording_id, created_at ASC);

    CREATE TABLE IF NOT EXISTS questions (
      id TEXT PRIMARY KEY NOT NULL,
      recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
      timestamp_ms INTEGER CHECK (timestamp_ms IS NULL OR timestamp_ms >= 0),
      question_type TEXT NOT NULL CHECK (question_type IN ('open_ended', 'single_choice', 'multiple_choice', 'yes_no', 'approval_request', 'decision_request')),
      title TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      is_required INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
      created_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS question_options (
      id TEXT PRIMARY KEY NOT NULL,
      question_id TEXT NOT NULL REFERENCES questions(id) ON DELETE CASCADE,
      label TEXT NOT NULL,
      position INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE IF NOT EXISTS responses (
      id TEXT PRIMARY KEY NOT NULL,
      question_id TEXT NOT NULL REFERENCES questions(id) ON DELETE CASCADE,
      respondent_id TEXT NOT NULL,
      option_id TEXT REFERENCES question_options(id) ON DELETE CASCADE,
      response_text TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_responses_question ON responses(question_id);

    CREATE TABLE IF NOT EXISTS tasks (
      id TEXT PRIMARY KEY NOT NULL,
      recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
      related_comment_id TEXT REFERENCES comments(id) ON DELETE SET NULL,
      title TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'completed')),
      priority TEXT NOT NULL DEFAULT 'medium' CHECK (priority IN ('low', 'medium', 'high', 'urgent')),
      assignee TEXT,
      due_date TEXT,
      timestamp_ms INTEGER,
      spatial_json TEXT,
      external_tracker TEXT NOT NULL DEFAULT 'none',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_tasks_recording ON tasks(recording_id, created_at DESC);

    CREATE TABLE IF NOT EXISTS idempotency_keys (
      idem_key TEXT NOT NULL,
      owner_id TEXT NOT NULL,
      status_code INTEGER NOT NULL,
      response_json TEXT NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY (idem_key, owner_id)
    );
  `);

  return db;
}
