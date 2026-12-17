import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { spawn, type ChildProcess } from 'node:child_process';
import path from 'node:path';
import pg from 'pg';
import WebSocket from 'ws';
import type { ServerMsg } from '@driftwatch/shared';

const PORT = 18080 + Math.floor(Math.random() * 1000);
const BASE = `http://localhost:${PORT}`;
const DB_URL = process.env.DATABASE_URL ?? 'postgres://driftwatch:driftwatch@localhost:5432/driftwatch';
let server: ChildProcess;
const db = new pg.Pool({ connectionString: DB_URL });

class Bot {
  ws!: WebSocket;
  inbox: ServerMsg[] = [];
  sessionId = '';
  constructor(public name: string, public token = '') {}
  async connect(): Promise<this> {
    if (!this.token) {
      const r = await fetch(`${BASE}/api/session`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name: this.name }) });
      const j = await r.json();
      this.token = j.token; this.sessionId = j.session.id;
    }
    this.ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    this.ws.on('message', (d) => this.inbox.push(JSON.parse(d.toString())));
    await new Promise((res) => this.ws.once('open', res));
    this.send({ t: 'hello', token: this.token });
    await this.wait('welcome');
    return this;
  }
  send(m: object) { this.ws.send(JSON.stringify(m)); }
  async wait<T extends ServerMsg['t']>(t: T, pred: (m: Extract<ServerMsg, { t: T }>) => boolean = () => true, ms = 8000): Promise<Extract<ServerMsg, { t: T }>> {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      const i = this.inbox.findIndex((m) => m.t === t && pred(m as Extract<ServerMsg, { t: T }>));
      if (i >= 0) return this.inbox.splice(i, 1)[0] as Extract<ServerMsg, { t: T }>;
      await new Promise((r) => setTimeout(r, 20));
    }
    throw new Error(`${this.name}: timed out waiting for ${t}; inbox: ${this.inbox.map((m) => m.t).join(',')}`);
  }
  close() { this.ws.close(); }
}

beforeAll(async () => {
  server = spawn(process.execPath, ['--import', 'tsx', path.resolve(__dirname, '../src/index.ts')], { env: { ...process.env, PORT: String(PORT), DATABASE_URL: DB_URL }, stdio: ['ignore', 'pipe', 'pipe'] });
  server.stderr!.on('data', (d) => process.stderr.write(d));
  await new Promise<void>((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('server did not start')), 15000);
    server.stdout!.on('data', (d) => { if (String(d).includes('listening')) { clearTimeout(t); resolve(); } });
  });
});
afterAll(async () => { server.kill('SIGTERM'); await db.end(); });

describe('full stack', () => {
  it('rejects bad names and unauthenticated sockets', async () => {
    const r = await fetch(`${BASE}/api/session`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name: '   ' }) });
    expect(r.status).toBe(400);
    const b = new Bot('x', 'not-a-real-token-but-long-enough');
    b.ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    b.ws.on('message', (d) => b.inbox.push(JSON.parse(d.toString())));
    await new Promise((res) => b.ws.once('open', res));
    b.send({ t: 'hello', token: b.token });
    expect((await b.wait('error')).code).toBe('UNAUTHORIZED');
  });

  it('join-by-code errors are specific', async () => {
    const a = await new Bot('Ana').connect();
    a.send({ t: 'lobby.join', code: 'abc' });
    expect((await a.wait('error')).code).toBe('INVALID_CODE');
    a.send({ t: 'lobby.join', code: 'ZZZZZZ' });
    expect((await a.wait('error')).code).toBe('NOT_FOUND');
    a.close();
  });

  it('host, public list, case-insensitive join, kick/ban, start, play, mimic leaves → crew win persisted', async () => {
    const host = await new Bot('Host').connect();
    const watcher = await new Bot('Watch').connect();
    watcher.send({ t: 'lobbies.subscribe' });
    await watcher.wait('lobbies');
    host.send({ t: 'lobby.create', isPublic: true });
    const { state } = await host.wait('lobby');
    expect(state.code).toMatch(/^[A-Z2-9]{6}$/);
    const listed = await watcher.wait('lobbies', (m) => m.list.some((l) => l.code === state.code));
    expect(listed.list.find((l) => l.code === state.code)!.hostName).toBe('Host');

    const bots = await Promise.all(['B1', 'B2', 'B3', 'B4'].map((n) => new Bot(n).connect()));
    for (const b of bots) { b.send({ t: 'lobby.join', code: state.code.toLowerCase() }); await b.wait('lobby'); }
    const full = await host.wait('lobby', (m) => m.state.players.length === 5);
    expect(new Set(full.state.players.map((p) => p.color)).size).toBe(5); // unique colours

    // colour clash is refused
    bots[0]!.send({ t: 'lobby.cosmetics', color: full.state.players.find((p) => p.id === host.sessionId)!.color, hat: 'crown', pet: 'none' });
    expect((await bots[0]!.wait('error')).code).toBe('COLOR_TAKEN');
    // only the host may change settings; invalid settings are refused
    bots[0]!.send({ t: 'lobby.settings', patch: { killCooldown: 30 } });
    expect((await bots[0]!.wait('error')).code).toBe('NOT_HOST');
    host.send({ t: 'lobby.settings', patch: { killCooldown: 31 } });
    expect((await host.wait('error')).code).toBe('BAD_SETTINGS');

    // ban B4: it cannot come back
    host.send({ t: 'lobby.kick', target: bots[3]!.sessionId, ban: true });
    expect((await bots[3]!.wait('lobby.left')).reason).toBe('banned');
    bots[3]!.send({ t: 'lobby.join', code: state.code });
    expect((await bots[3]!.wait('error')).code).toBe('BANNED');

    host.send({ t: 'lobby.settings', patch: { mimicCount: 2 } });
    await host.wait('lobby', (m) => m.state.settings.mimicCount === 2);
    host.send({ t: 'lobby.start' });
    expect((await host.wait('error')).code).toBe('TOO_MANY_MIMICS');
    host.send({ t: 'lobby.settings', patch: { mimicCount: 1, discussionTime: 0 } });
    await host.wait('lobby', (m) => m.state.settings.mimicCount === 1);
    host.send({ t: 'lobby.start' });
    await host.wait('lobby', (m) => m.state.countdownEndsAt !== null);

    const players = [host, bots[0]!, bots[1]!, bots[2]!];
    const starts = await Promise.all(players.map((p) => p.wait('game.start', () => true, 10000)));
    const mimicIdx = starts.findIndex((s) => s.role === 'mimic');
    expect(starts.filter((s) => s.role === 'mimic')).toHaveLength(1);
    expect(starts[mimicIdx]!.mimics).toEqual([players[mimicIdx]!.sessionId]);
    for (const s of starts) if (s.role === 'crew') expect(s.mimics).toEqual([]);

    const live = await db.query(`SELECT l.status, m.id FROM lobbies l JOIN matches m ON m.lobby_id = l.id WHERE l.code = $1 AND m.ended_at IS NULL`, [state.code]);
    expect(live.rows[0].status).toBe('in_game');
    // late joiners are refused while the game runs
    const late = await new Bot('Late').connect();
    late.send({ t: 'lobby.join', code: state.code });
    expect((await late.wait('error')).code).toBe('IN_PROGRESS');

    // snapshots flow during play
    const snap = await host.wait('snap', () => true, 8000);
    expect(snap.you.role).toBe(starts[0]!.role);

    // a crew player drops and reconnects with the same token: resumes in the same game
    const crewIdx = starts.findIndex((s, i) => s.role === 'crew' && i !== 0);
    const crew = players[crewIdx]!;
    crew.close();
    await new Promise((r) => setTimeout(r, 300));
    const again = new Bot(crew.name, crew.token);
    await again.connect();
    const resumed = await again.wait('game.start');
    expect(resumed.role).toBe('crew');
    players[crewIdx] = again;

    // the mimic leaves → crew win, persisted
    players[mimicIdx]!.send({ t: 'lobby.leave' });
    const over = await host.wait('gameover', () => true, 8000);
    expect(over).toMatchObject({ winner: 'crew', reason: 'mimics_left' });
    await new Promise((r) => setTimeout(r, 500));
    const m = await db.query(`SELECT winner, end_reason FROM matches WHERE id = $1`, [live.rows[0].id]);
    expect(m.rows[0]).toEqual({ winner: 'crew', end_reason: 'mimics_left' });
    const mp = await db.query(`SELECT count(*)::int AS n, count(*) FILTER (WHERE left_early)::int AS left FROM match_players WHERE match_id = $1`, [live.rows[0].id]);
    expect(mp.rows[0]).toEqual({ n: 4, left: 1 });
    const ev = await db.query(`SELECT kind FROM match_events WHERE match_id = $1 ORDER BY seq`, [live.rows[0].id]);
    expect(ev.rows.map((r) => r.kind)).toEqual(expect.arrayContaining(['start', 'leave', 'end']));
    const lob = await db.query(`SELECT status FROM lobbies WHERE code = $1 AND status <> 'closed'`, [state.code]);
    expect(lob.rows[0].status).toBe('open');

    for (const b of [...players, ...bots, watcher, late]) b.close();
  }, 40000);

  it('the database itself refuses invalid states', async () => {
    const s = await db.query(`INSERT INTO sessions (token_hash, display_name) VALUES (gen_random_bytes(32), 'Z') RETURNING id`);
    const sid = s.rows[0].id;
    await expect(db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('ABCDE0', $1, '{}')`, [sid])).rejects.toThrow(/check/);
    await expect(db.query(`INSERT INTO sessions (token_hash, display_name) VALUES (gen_random_bytes(32), 'ThisNameIsTooLong')`)).rejects.toThrow(/check/);
    const l = await db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('QQQQQQ', $1, '{}') RETURNING id`, [sid]);
    await expect(db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('QQQQQQ', $1, '{}')`, [sid])).rejects.toThrow(/lobbies_live_code/);
    await expect(db.query(`UPDATE lobbies SET status = 'closed' WHERE id = $1`, [l.rows[0].id])).rejects.toThrow(/check/); // closed needs closed_at
    await db.query(`DELETE FROM lobbies WHERE id = $1`, [l.rows[0].id]);
    await db.query(`DELETE FROM sessions WHERE id = $1`, [sid]);
  });
});
