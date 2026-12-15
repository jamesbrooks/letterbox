CREATE TABLE accounts (
  email TEXT PRIMARY KEY,
  refresh_token TEXT NOT NULL,
  history_id TEXT NOT NULL,
  inbox_unread INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE devices (
  token TEXT PRIMARY KEY,
  environment TEXT NOT NULL CHECK (environment IN ('sandbox', 'production')),
  updated_at INTEGER NOT NULL
);
