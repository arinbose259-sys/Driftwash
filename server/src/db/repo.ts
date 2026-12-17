import { createHash, randomBytes, randomInt, scrypt as scryptCb, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';
import { CODE_ALPHABET, CODE_LENGTH, COLORS, GameSettingsSchema, type GameSettings, type Role, type EndReason } from '@driftwatch/shared';
import { tx, type Db, type Tx } from './pool.js';

const scrypt = promisify(scryptCb) as (pw: string, salt: Buffer, len: number) => Promise<Buffer>;

export class DbError extends Error {
  constructor(public code: string, message: string) { super(message); }
}

export interface SessionRow { id: string; userId: string | null; username: string | null; displayName: string }

const hashToken = (token: string) => createHash('sha256').update(token).digest();
const pgCode = (e: unknown) => (e as { code?: string }).code;
const constraint = (e: unknown) => (e as { constraint?: string }).constraint;

export function sanitizeName(raw: string): string | null {
  const name = raw.replace(/[\u0000-\u001f\u007f]/g, '').trim().replace(/\s+/g, ' ');
  return name.length >= 1 && name.length <= 10 ? name : null;
}

export class Repo {
  constructor(private db: Db) {}

  // ------------------------------------------------------------ sessions & accounts
  async createGuestSession(displayName: string): Promise<{ token: string; session: SessionRow }> {
    const name = sanitizeName(displayName);
    if (!name) throw new DbError('BAD_NAME', 'Name must be 1–10 characters.');
    const token = randomBytes(32).toString('base64url');
    const { rows } = await this.db.query<{ id: string }>('INSERT INTO sessions (token_hash, display_name) VALUES ($1, $2) RETURNING id', [hashToken(token), name]);
    return { token, session: { id: rows[0]!.id, userId: null, username: null, displayName: name } };
  }

  async sessionByToken(token: string): Promise<SessionRow | null> {
    const { rows } = await this.db.query(
      `UPDATE sessions s SET last_seen_at = now() WHERE token_hash = $1
       RETURNING s.id, s.user_id, s.display_name, (SELECT username FROM users u WHERE u.id = s.user_id) AS username`,
      [hashToken(token)],
    );
    const r = rows[0];
    return r ? { id: r.id, userId: r.user_id, username: r.username, displayName: r.display_name } : null;
  }

  async setDisplayName(sessionId: string, raw: string): Promise<string> {
    const name = sanitizeName(raw);
    if (!name) throw new DbError('BAD_NAME', 'Name must be 1–10 characters.');
    await this.db.query('UPDATE sessions SET display_name = $2 WHERE id = $1', [sessionId, name]);
    return name;
  }

  /** Upgrades the calling guest session into an account (keeps the same session id, so live seats survive). */
  async register(sessionId: string, username: string, password: string): Promise<void> {
    if (!/^[A-Za-z0-9_]{3,16}$/.test(username)) throw new DbError('BAD_USERNAME', 'Username must be 3–16 letters, digits or _.');
    if (password.length < 8 || password.length > 128) throw new DbError('BAD_PASSWORD', 'Password must be 8–128 characters.');
    const salt = randomBytes(16);
    const hash = await scrypt(password, salt, 32);
    await tx(this.db, async (c) => {
      const s = await c.query('SELECT user_id FROM sessions WHERE id = $1 FOR UPDATE', [sessionId]);
      if (!s.rowCount) throw new DbError('UNAUTHORIZED', 'Session not found.');
      if (s.rows[0].user_id) throw new DbError('ALREADY_REGISTERED', 'This session already has an account.');
      try {
        const u = await c.query<{ id: string }>('INSERT INTO users (username, password_hash) VALUES ($1, $2) RETURNING id', [username, `scrypt$${salt.toString('base64')}$${hash.toString('base64')}`]);
        await c.query('UPDATE sessions SET user_id = $2 WHERE id = $1', [sessionId, u.rows[0]!.id]);
        await c.query('INSERT INTO user_stats (user_id) VALUES ($1)', [u.rows[0]!.id]);
      } catch (e) {
        if (pgCode(e) === '23505') throw new DbError('USERNAME_TAKEN', 'That username is taken.');
        throw e;
      }
    });
  }

  async login(username: string, password: string, displayName: string | null): Promise<{ token: string; session: SessionRow }> {
    const { rows } = await this.db.query('SELECT id, username, password_hash FROM users WHERE lower(username) = lower($1)', [username]);
    const u = rows[0];
    // Always run scrypt so response time does not reveal whether the username exists.
    const [, saltB64, hashB64] = (u?.password_hash ?? 'scrypt$AAAAAAAAAAAAAAAAAAAAAA==$AAAA').split('$');
    const expected = Buffer.from(hashB64!, 'base64');
    const actual = await scrypt(password, Buffer.from(saltB64!, 'base64'), 32);
    if (!u || expected.length !== actual.length || !timingSafeEqual(expected, actual)) throw new DbError('BAD_LOGIN', 'Wrong username or password.');
    const token = randomBytes(32).toString('base64url');
    const name = sanitizeName(displayName ?? '') ?? (u.username as string).slice(0, 10);
    const s = await this.db.query<{ id: string }>('INSERT INTO sessions (token_hash, user_id, display_name) VALUES ($1, $2, $3) RETURNING id', [hashToken(token), u.id, name]);
    return { token, session: { id: s.rows[0]!.id, userId: u.id, username: u.username, displayName: name } };
  }

  // ------------------------------------------------------------ lobbies
  /** Creates a lobby with a fresh unique code and seats the host. Retries on the (vanishingly rare) code collision. */
  async createLobby(hostSessionId: string, isPublic: boolean, settings: GameSettings): Promise<{ id: string; code: string }> {
    for (let attempt = 0; attempt < 8; attempt++) {
      const code = Array.from({ length: CODE_LENGTH }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join('');
      try {
        return await tx(this.db, async (c) => {
          const l = await c.query<{ id: string }>('INSERT INTO lobbies (code, host_session_id, is_public, settings) VALUES ($1, $2, $3, $4) RETURNING id', [code, hostSessionId, isPublic, settings]);
          await c.query('INSERT INTO lobby_members (lobby_id, session_id, color) VALUES ($1, $2, 0)', [l.rows[0]!.id, hostSessionId]);
          return { id: l.rows[0]!.id, code };
        });
      } catch (e) {
        if (pgCode(e) === '23505' && constraint(e) === 'lobbies_live_code') continue;
        if (pgCode(e) === '23505' && constraint(e) === 'lobby_members_one_lobby') throw new DbError('ALREADY_IN_LOBBY', 'You are already in a lobby.');
        throw e;
      }
    }
    throw new DbError('SERVER_ERROR', 'Could not allocate a lobby code.');
  }

  /** Seats a session in a lobby atomically: lobby row lock serialises concurrent joins so capacity and colours never overflow. */
  async joinLobby(lobbyId: string, sessionId: string): Promise<{ color: number }> {
    return tx(this.db, async (c) => {
      const l = await c.query('SELECT status, settings FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      if (!l.rowCount) throw new DbError('NOT_FOUND', 'Lobby not found.');
      const { status, settings } = l.rows[0];
      if (status === 'closed') throw new DbError('CLOSED', 'That lobby has closed.');
      if (status === 'in_game') throw new DbError('IN_PROGRESS', 'That game is already in progress.');
      const ban = await c.query(`SELECT 1 FROM lobby_removals WHERE lobby_id = $1 AND session_id = $2 AND kind = 'ban'`, [lobbyId, sessionId]);
      if (ban.rowCount) throw new DbError('BANNED', 'You were banned from this lobby.');
      const m = await c.query<{ color: number }>('SELECT color FROM lobby_members WHERE lobby_id = $1 AND left_at IS NULL', [lobbyId]);
      if (m.rowCount! >= (settings.maxPlayers as number)) throw new DbError('LOBBY_FULL', 'That lobby is full.');
      const taken = new Set(m.rows.map((r) => r.color));
      const color = COLORS.find((col) => !taken.has(col.id))!.id;
      try {
        await c.query('INSERT INTO lobby_members (lobby_id, session_id, color) VALUES ($1, $2, $3)', [lobbyId, sessionId, color]);
      } catch (e) {
        if (pgCode(e) === '23505' && constraint(e) === 'lobby_members_one_lobby') throw new DbError('ALREADY_IN_LOBBY', 'You are already in another lobby.');
        throw e;
      }
      return { color };
    });
  }

  /** Removes a member; transfers host or closes the lobby in the same transaction. */
  async leaveLobby(lobbyId: string, sessionId: string, opts: { newHost: string | null; removal?: { by: string; kind: 'kick' | 'ban' } }): Promise<void> {
    await tx(this.db, async (c) => {
      await c.query('SELECT 1 FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      await c.query('UPDATE lobby_members SET left_at = now() WHERE lobby_id = $1 AND session_id = $2 AND left_at IS NULL', [lobbyId, sessionId]);
      if (opts.removal) {
        await c.query(
          `INSERT INTO lobby_removals (lobby_id, session_id, by_session_id, kind) VALUES ($1, $2, $3, $4)
           ON CONFLICT (lobby_id, session_id) WHERE kind = 'ban' DO NOTHING`,
          [lobbyId, sessionId, opts.removal.by, opts.removal.kind],
        );
      }
      if (opts.newHost) await c.query('UPDATE lobbies SET host_session_id = $2 WHERE id = $1', [lobbyId, opts.newHost]);
      else await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE id = $1 AND status <> 'closed'`, [lobbyId]);
    });
  }

  async setCosmetics(lobbyId: string, sessionId: string, color: number, hat: string, pet: string): Promise<void> {
    try {
      await this.db.query('UPDATE lobby_members SET color = $3, hat = $4, pet = $5 WHERE lobby_id = $1 AND session_id = $2 AND left_at IS NULL', [lobbyId, sessionId, color, hat, pet]);
    } catch (e) {
      if (pgCode(e) === '23505') throw new DbError('COLOR_TAKEN', 'That colour is taken.');
      throw e;
    }
  }

  async updateLobby(lobbyId: string, fields: { settings?: GameSettings; isPublic?: boolean }): Promise<void> {
    if (fields.settings) GameSettingsSchema.parse(fields.settings);
    await this.db.query('UPDATE lobbies SET settings = COALESCE($2, settings), is_public = COALESCE($3, is_public) WHERE id = $1', [lobbyId, fields.settings ?? null, fields.isPublic ?? null]);
  }

  async findLiveLobbyByCode(code: string): Promise<{ id: string; status: string } | null> {
    const { rows } = await this.db.query(`SELECT id, status FROM lobbies WHERE code = $1 AND status <> 'closed'`, [code]);
    return rows[0] ?? null;
  }

  async wasRecentlyClosed(code: string): Promise<boolean> {
    const { rowCount } = await this.db.query(`SELECT 1 FROM lobbies WHERE code = $1 AND status = 'closed' AND closed_at > now() - interval '1 day' LIMIT 1`, [code]);
    return (rowCount ?? 0) > 0;
  }

  // ------------------------------------------------------------ matches
  async startMatch(lobbyId: string, settings: GameSettings, players: Array<{ sessionId: string; userId: string | null; name: string; color: number; role: Role; tasksAssigned: number }>): Promise<string> {
    return tx(this.db, async (c) => {
      const l = await c.query('SELECT status FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      if (l.rows[0]?.status !== 'open') throw new DbError('INVALID_ACTION', 'Lobby is not open.');
      const m = await c.query<{ id: string }>('INSERT INTO matches (lobby_id, map, settings) VALUES ($1, $2, $3) RETURNING id', [lobbyId, settings.map, settings]);
      const matchId = m.rows[0]!.id;
      for (const p of players) {
        await c.query(
          'INSERT INTO match_players (match_id, session_id, user_id, display_name, color, role, tasks_assigned) VALUES ($1,$2,$3,$4,$5,$6,$7)',
          [matchId, p.sessionId, p.userId, p.name, p.color, p.role, p.tasksAssigned],
        );
      }
      await c.query(`UPDATE lobbies SET status = 'in_game' WHERE id = $1`, [lobbyId]);
      return matchId;
    });
  }

  async appendEvents(c: Db | Tx, matchId: string, events: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>): Promise<void> {
    if (!events.length) return;
    const vals: unknown[] = [];
    const tuples = events.map((e, i) => {
      vals.push(matchId, e.seq, e.kind, e.actor, e.target, e.payload);
      const b = i * 6;
      return `($${b + 1},$${b + 2},$${b + 3},$${b + 4},$${b + 5},$${b + 6})`;
    });
    await c.query(`INSERT INTO match_events (match_id, seq, kind, actor, target, payload) VALUES ${tuples.join(',')}`, vals);
  }

  async logEvents(matchId: string, events: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>): Promise<void> {
    await this.appendEvents(this.db, matchId, events);
  }

  /** Finalises a match, its players, the lobby and every account's stats in ONE transaction. */
  async endMatch(
    lobbyId: string,
    matchId: string,
    result: { winner: Role | null; reason: EndReason | 'aborted' },
    players: Array<{ sessionId: string; userId: string | null; role: Role; tasksCompleted: number; kills: number; died: boolean; ejected: boolean; killed: boolean; leftEarly: boolean; emergencies: number; reports: number }>,
    trailingEvents: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>,
    lobbyStatusAfter: 'open' | 'closed',
  ): Promise<void> {
    await tx(this.db, async (c) => {
      await c.query('SELECT 1 FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      await this.appendEvents(c, matchId, trailingEvents);
      const upd = await c.query('UPDATE matches SET ended_at = now(), winner = $2, end_reason = $3 WHERE id = $1 AND ended_at IS NULL', [matchId, result.winner, result.reason]);
      if (!upd.rowCount) throw new DbError('INVALID_ACTION', 'Match already ended.');
      for (const p of players) {
        const won = result.winner ? p.role === result.winner : null;
        await c.query(
          `UPDATE match_players SET tasks_completed = $3, kills = $4, died = $5, ejected = $6, left_early = $7, won = $8 WHERE match_id = $1 AND session_id = $2`,
          [matchId, p.sessionId, p.tasksCompleted, p.kills, p.died, p.ejected, p.leftEarly, won],
        );
        if (p.userId && result.winner) {
          const crew = p.role === 'crew' ? 1 : 0;
          await c.query(
            `INSERT INTO user_stats (user_id) VALUES ($1) ON CONFLICT (user_id) DO NOTHING`, [p.userId]);
          await c.query(
            `UPDATE user_stats SET games_played = games_played + 1, crew_games = crew_games + $2, mimic_games = mimic_games + $3,
               crew_wins = crew_wins + $4, mimic_wins = mimic_wins + $5, kills = kills + $6, tasks_completed = tasks_completed + $7,
               times_ejected = times_ejected + $8, times_killed = times_killed + $9, emergencies_called = emergencies_called + $10,
               bodies_reported = bodies_reported + $11, updated_at = now() WHERE user_id = $1`,
            [p.userId, crew, 1 - crew, won && crew ? 1 : 0, won && !crew ? 1 : 0, p.kills, p.tasksCompleted, p.ejected ? 1 : 0, p.killed ? 1 : 0, p.emergencies, p.reports],
          );
        }
      }
      if (lobbyStatusAfter === 'open') await c.query(`UPDATE lobbies SET status = 'open' WHERE id = $1 AND status = 'in_game'`, [lobbyId]);
      else await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE id = $1 AND status <> 'closed'`, [lobbyId]);
    });
  }

  async insertChat(lobbyId: string, matchId: string | null, sessionId: string, channel: 'lobby' | 'meeting' | 'ghost', body: string): Promise<void> {
    await this.db.query('INSERT INTO chat_messages (lobby_id, match_id, session_id, channel, body) VALUES ($1,$2,$3,$4,$5)', [lobbyId, matchId, sessionId, channel, body]);
  }

  // ------------------------------------------------------------ presets, stats, history
  async listPresets(userId: string) {
    const { rows } = await this.db.query('SELECT id, name, settings, updated_at FROM settings_presets WHERE user_id = $1 ORDER BY name', [userId]);
    return rows;
  }
  async savePreset(userId: string, name: string, settings: GameSettings): Promise<string> {
    const clean = name.trim();
    if (clean.length < 1 || clean.length > 24) throw new DbError('BAD_NAME', 'Preset name must be 1–24 characters.');
    const valid = GameSettingsSchema.parse(settings);
    const { rows } = await this.db.query<{ id: string }>(
      `INSERT INTO settings_presets (user_id, name, settings) VALUES ($1, $2, $3)
       ON CONFLICT (user_id, name) DO UPDATE SET settings = EXCLUDED.settings, updated_at = now() RETURNING id`,
      [userId, clean, valid],
    );
    return rows[0]!.id;
  }
  async deletePreset(userId: string, id: string): Promise<boolean> {
    const r = await this.db.query('DELETE FROM settings_presets WHERE id = $1 AND user_id = $2', [id, userId]);
    return (r.rowCount ?? 0) > 0;
  }
  async getPreset(userId: string, id: string): Promise<GameSettings | null> {
    const { rows } = await this.db.query('SELECT settings FROM settings_presets WHERE id = $1 AND user_id = $2', [id, userId]);
    if (!rows[0]) return null;
    const parsed = GameSettingsSchema.safeParse(rows[0].settings);
    return parsed.success ? parsed.data : null;
  }
  async getStats(userId: string) {
    const { rows } = await this.db.query('SELECT * FROM user_stats WHERE user_id = $1', [userId]);
    return rows[0] ?? null;
  }
  async getHistory(sessionOrUser: { userId: string | null; sessionId: string }, limit = 20) {
    const { rows } = await this.db.query(
      `SELECT m.id, m.map, m.started_at, m.ended_at, m.winner, m.end_reason, mp.role, mp.won, mp.kills, mp.tasks_completed, mp.tasks_assigned, mp.died, mp.ejected
         FROM match_players mp JOIN matches m ON m.id = mp.match_id
        WHERE (CASE WHEN $1::uuid IS NOT NULL THEN mp.user_id = $1 ELSE mp.session_id = $2 END) AND m.ended_at IS NOT NULL
        ORDER BY m.started_at DESC LIMIT $3`,
      [sessionOrUser.userId, sessionOrUser.sessionId, limit],
    );
    return rows;
  }

  /** Called at boot: rooms live in process memory, so anything left live by a previous process is closed out cleanly. */
  async recoverAfterRestart(): Promise<{ lobbies: number; matches: number }> {
    return tx(this.db, async (c) => {
      const m = await c.query(`UPDATE matches SET ended_at = now(), end_reason = 'aborted' WHERE ended_at IS NULL`);
      await c.query(`UPDATE lobby_members SET left_at = now() WHERE left_at IS NULL`);
      const l = await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE status <> 'closed'`);
      return { lobbies: l.rowCount ?? 0, matches: m.rowCount ?? 0 };
    });
  }
}
