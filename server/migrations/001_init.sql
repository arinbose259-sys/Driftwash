-- Driftwatch schema v1. Every invariant that can be expressed declaratively is enforced here,
-- so even a buggy server process cannot persist an invalid state.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TYPE lobby_status AS ENUM ('open', 'in_game', 'closed');
CREATE TYPE player_role AS ENUM ('crew', 'mimic');
CREATE TYPE match_end_reason AS ENUM ('tasks', 'votes', 'kills', 'sabotage', 'mimics_left', 'crew_left', 'aborted');
CREATE TYPE chat_channel AS ENUM ('lobby', 'meeting', 'ghost');
CREATE TYPE removal_kind AS ENUM ('kick', 'ban');

-- ------------------------------------------------------------------ accounts
CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  username      text NOT NULL CHECK (username ~ '^[A-Za-z0-9_]{3,16}$'),
  password_hash text NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_username_ci ON users (lower(username));

-- A session is one browser identity: guest (user_id NULL) or logged in. The raw token never touches the DB.
CREATE TABLE sessions (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_hash   bytea NOT NULL UNIQUE CHECK (octet_length(token_hash) = 32),
  user_id      uuid REFERENCES users(id) ON DELETE CASCADE,
  display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 10 AND display_name !~ '^\s|\s$'),
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX sessions_user ON sessions (user_id) WHERE user_id IS NOT NULL;

-- ------------------------------------------------------------------ settings presets
CREATE TABLE settings_presets (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name       text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 24),
  settings   jsonb NOT NULL CHECK (jsonb_typeof(settings) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, name)
);

-- ------------------------------------------------------------------ lobbies
CREATE TABLE lobbies (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code            char(6) NOT NULL CHECK (code ~ '^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$'),
  host_session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  is_public       boolean NOT NULL DEFAULT false,
  status          lobby_status NOT NULL DEFAULT 'open',
  settings        jsonb NOT NULL CHECK (jsonb_typeof(settings) = 'object'),
  created_at      timestamptz NOT NULL DEFAULT now(),
  closed_at       timestamptz,
  CHECK ((status = 'closed') = (closed_at IS NOT NULL)),
  CHECK (status = 'closed' OR host_session_id IS NOT NULL)
);
-- A code is unique among live lobbies; closed lobbies free their code for reuse.
CREATE UNIQUE INDEX lobbies_live_code ON lobbies (code) WHERE status <> 'closed';
CREATE INDEX lobbies_public_open ON lobbies (created_at DESC) WHERE status = 'open' AND is_public;

CREATE TABLE lobby_members (
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  color      smallint NOT NULL CHECK (color BETWEEN 0 AND 14),
  hat        text NOT NULL DEFAULT 'none',
  pet        text NOT NULL DEFAULT 'none',
  joined_at  timestamptz NOT NULL DEFAULT now(),
  left_at    timestamptz,
  id         bigserial PRIMARY KEY,
  CHECK (left_at IS NULL OR left_at >= joined_at)
);
-- One live seat per session per lobby, one live owner per colour per lobby.
CREATE UNIQUE INDEX lobby_members_live_seat ON lobby_members (lobby_id, session_id) WHERE left_at IS NULL;
CREATE UNIQUE INDEX lobby_members_live_color ON lobby_members (lobby_id, color) WHERE left_at IS NULL;
-- A session can sit in at most one live lobby at a time.
CREATE UNIQUE INDEX lobby_members_one_lobby ON lobby_members (session_id) WHERE left_at IS NULL;

CREATE TABLE lobby_removals (
  id            bigserial PRIMARY KEY,
  lobby_id      uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  session_id    uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  by_session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  kind          removal_kind NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CHECK (by_session_id IS NULL OR by_session_id <> session_id)
);
CREATE UNIQUE INDEX lobby_removals_one_ban ON lobby_removals (lobby_id, session_id) WHERE kind = 'ban';

-- ------------------------------------------------------------------ matches
CREATE TABLE matches (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  map        text NOT NULL CHECK (map IN ('kelp', 'ridge')),
  settings   jsonb NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at   timestamptz,
  winner     player_role,
  end_reason match_end_reason,
  -- a finished match has an end time and a reason; only an aborted match has no winner
  CHECK ((ended_at IS NULL) = (end_reason IS NULL)),
  CHECK ((winner IS NULL) = (end_reason IS NULL OR end_reason = 'aborted')),
  CHECK (ended_at IS NULL OR ended_at >= started_at)
);
-- At most one running match per lobby.
CREATE UNIQUE INDEX matches_one_live ON matches (lobby_id) WHERE ended_at IS NULL;
CREATE INDEX matches_started ON matches (started_at DESC);

CREATE TABLE match_players (
  match_id        uuid NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
  session_id      uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  user_id         uuid REFERENCES users(id) ON DELETE SET NULL,
  display_name    text NOT NULL,
  color           smallint NOT NULL CHECK (color BETWEEN 0 AND 14),
  role            player_role NOT NULL,
  tasks_assigned  smallint NOT NULL DEFAULT 0 CHECK (tasks_assigned >= 0),
  tasks_completed smallint NOT NULL DEFAULT 0 CHECK (tasks_completed BETWEEN 0 AND tasks_assigned),
  kills           smallint NOT NULL DEFAULT 0 CHECK (kills >= 0),
  died            boolean NOT NULL DEFAULT false,
  ejected         boolean NOT NULL DEFAULT false,
  left_early      boolean NOT NULL DEFAULT false,
  won             boolean,
  PRIMARY KEY (match_id, session_id),
  UNIQUE (match_id, color),
  CHECK (role = 'mimic' OR kills = 0),
  CHECK (role = 'crew' OR tasks_completed = 0),
  CHECK (NOT (ejected AND NOT died))
);
CREATE INDEX match_players_user ON match_players (user_id, match_id) WHERE user_id IS NOT NULL;

-- Append-only, gap-free per-match event log (seq is assigned by the room's ordered writer).
CREATE TABLE match_events (
  match_id   uuid NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
  seq        integer NOT NULL CHECK (seq >= 0),
  kind       text NOT NULL CHECK (kind ~ '^[a-z_]{2,32}$'),
  actor      uuid REFERENCES sessions(id) ON DELETE SET NULL,
  target     uuid REFERENCES sessions(id) ON DELETE SET NULL,
  payload    jsonb NOT NULL DEFAULT '{}'::jsonb,
  at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, seq)
);

-- ------------------------------------------------------------------ chat
CREATE TABLE chat_messages (
  id         bigserial PRIMARY KEY,
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  match_id   uuid REFERENCES matches(id) ON DELETE CASCADE,
  session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  channel    chat_channel NOT NULL,
  body       text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((channel = 'lobby') = (match_id IS NULL))
);
CREATE INDEX chat_messages_lobby ON chat_messages (lobby_id, created_at);

-- ------------------------------------------------------------------ statistics (accounts only)
CREATE TABLE user_stats (
  user_id          uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  games_played     integer NOT NULL DEFAULT 0 CHECK (games_played >= 0),
  crew_games       integer NOT NULL DEFAULT 0 CHECK (crew_games >= 0),
  mimic_games      integer NOT NULL DEFAULT 0 CHECK (mimic_games >= 0),
  crew_wins        integer NOT NULL DEFAULT 0 CHECK (crew_wins BETWEEN 0 AND crew_games),
  mimic_wins       integer NOT NULL DEFAULT 0 CHECK (mimic_wins BETWEEN 0 AND mimic_games),
  kills            integer NOT NULL DEFAULT 0 CHECK (kills >= 0),
  tasks_completed  integer NOT NULL DEFAULT 0 CHECK (tasks_completed >= 0),
  times_ejected    integer NOT NULL DEFAULT 0 CHECK (times_ejected >= 0),
  times_killed     integer NOT NULL DEFAULT 0 CHECK (times_killed >= 0),
  emergencies_called integer NOT NULL DEFAULT 0 CHECK (emergencies_called >= 0),
  bodies_reported  integer NOT NULL DEFAULT 0 CHECK (bodies_reported >= 0),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (games_played = crew_games + mimic_games)
);
