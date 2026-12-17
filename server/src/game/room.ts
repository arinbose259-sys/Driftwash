import { randomInt } from 'node:crypto';
import {
  GAME_GRACE_MS, GAME_OVER_MS, LOBBY_GRACE_MS, MIN_PLAYERS, START_COUNTDOWN_MS, maxMimicsFor, mergeSettings,
  type ClientMsg, type ErrorCode, type GameSettings, type Hat, type LobbyPlayer, type LobbyState, type LobbySummary, type Pet, type Phase, type Role, type ServerMsg,
} from '@driftwatch/shared';
import { Game, type GameResult } from './game.js';
import type { Repo } from '../db/repo.js';

export interface Member {
  id: string;
  name: string;
  userId: string | null;
  color: number;
  hat: Hat;
  pet: Pet;
  joinedAt: number;
  connected: boolean;
  disconnectedAt: number | null;
}

export interface RoomDeps {
  repo: Pick<Repo, 'joinLobby' | 'leaveLobby' | 'setCosmetics' | 'updateLobby' | 'startMatch' | 'endMatch' | 'logEvents' | 'insertChat'>;
  send(sessionId: string, msg: ServerMsg): void;
  isConnected(sessionId: string): boolean;
  onChanged(room: Room): void; // lobby list may need refreshing
  onClosed(room: Room): void;
  now(): number;
  rng(): number;
}

export class RoomError extends Error {
  constructor(public code: ErrorCode, message: string) { super(message); }
}

type RoomPhase = 'lobby' | 'countdown' | 'starting' | 'game' | 'ended';
interface PendingEvent { seq: number; kind: string; actor: string | null; target: string | null; payload: object }

export class Room {
  members = new Map<string, Member>();
  phase: RoomPhase = 'lobby';
  countdownEndsAt: number | null = null;
  endedUntil = 0;
  game: Game | null = null;
  matchId: string | null = null;
  closed = false;
  private queue: Promise<unknown> = Promise.resolve();
  private events: PendingEvent[] = [];
  private eventSeq = 0;
  private lastFlush = 0;
  private lastResult: { msg: ServerMsg; roles: Record<string, Role> } | null = null;
  private matchUsers = new Map<string, string | null>(); // session -> account, captured at start so leavers keep their stats

  constructor(readonly id: string, readonly code: string, public hostId: string, public isPublic: boolean, public settings: GameSettings, private deps: RoomDeps) {}

  /** Serialises every async mutation of this room: no two lobby operations ever interleave. */
  run<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.queue.then(() => (this.closed ? Promise.reject(new RoomError('CLOSED', 'That lobby has closed.')) : fn()));
    this.queue = next.catch(() => undefined);
    return next;
  }

  get publicPhase(): Phase {
    if (this.phase === 'game') return this.game!.phase;
    if (this.phase === 'starting') return 'countdown';
    return this.phase;
  }

  // ================================================================ views
  lobbyState(): LobbyState {
    return {
      code: this.code, isPublic: this.isPublic, hostId: this.hostId, phase: this.publicPhase, settings: this.settings,
      countdownEndsAt: this.phase === 'countdown' ? this.countdownEndsAt : null,
      players: [...this.members.values()].sort((a, b) => a.joinedAt - b.joinedAt).map((m): LobbyPlayer => ({
        id: m.id, name: m.name, color: m.color, hat: m.hat, pet: m.pet, isHost: m.id === this.hostId, connected: m.connected, isAccount: m.userId !== null,
      })),
    };
  }

  summary(): LobbySummary | null {
    if (!this.isPublic || this.phase !== 'lobby' || this.members.size >= this.settings.maxPlayers) return null;
    return { code: this.code, hostName: this.members.get(this.hostId)?.name ?? '?', players: this.members.size, maxPlayers: this.settings.maxPlayers, map: this.settings.map, mimics: this.settings.mimicCount };
  }

  broadcast(msg: ServerMsg, filter?: (m: Member) => boolean): void {
    for (const m of this.members.values()) if (!filter || filter(m)) this.deps.send(m.id, msg);
  }
  private pushLobby(): void { this.broadcast({ t: 'lobby', state: this.lobbyState() }); this.deps.onChanged(this); }

  // ================================================================ membership
  /** Seats a new member (DB first). If already a member, this is a resume. */
  join(session: { id: string; name: string; userId: string | null }): Promise<void> {
    return this.run(async () => {
      const existing = this.members.get(session.id);
      if (existing) { this.resume(session.id); return; }
      if (this.phase !== 'lobby' && this.phase !== 'countdown') throw new RoomError('IN_PROGRESS', 'That game is already in progress.');
      if (this.members.size >= this.settings.maxPlayers) throw new RoomError('LOBBY_FULL', 'That lobby is full.');
      const { color } = await this.deps.repo.joinLobby(this.id, session.id);
      this.members.set(session.id, { id: session.id, name: session.name, userId: session.userId, color, hat: 'none', pet: 'none', joinedAt: this.deps.now(), connected: true, disconnectedAt: null });
      this.pushLobby();
    });
  }

  /** Re-attaches a returning socket and sends a full state re-sync. */
  resume(id: string): void {
    const m = this.members.get(id);
    if (!m) return;
    m.connected = true;
    m.disconnectedAt = null;
    this.deps.send(id, { t: 'lobby', state: this.lobbyState() });
    if (this.phase === 'game' && this.game) { this.game.setConnected(id, true); this.game.resync(id); }
    else if (this.phase === 'ended' && this.lastResult) this.deps.send(id, this.lastResult.msg);
    this.pushLobby();
  }

  disconnected(id: string): void {
    const m = this.members.get(id);
    if (!m || !m.connected) return;
    m.connected = false;
    m.disconnectedAt = this.deps.now();
    if (this.phase === 'game') this.game?.setConnected(id, false);
    this.pushLobby();
  }

  leave(id: string, reason: 'left' | 'kicked' | 'banned' | 'timeout', by?: string): Promise<void> {
    return this.run(() => this.removeMember(id, reason, by));
  }

  private async removeMember(id: string, reason: 'left' | 'kicked' | 'banned' | 'timeout', by?: string): Promise<void> {
    if (!this.members.has(id)) return;
    const remaining = [...this.members.values()].filter((m) => m.id !== id).sort((a, b) => Number(b.connected) - Number(a.connected) || a.joinedAt - b.joinedAt);
    const newHost = this.hostId === id ? (remaining[0]?.id ?? null) : remaining.length ? this.hostId : null;
    await this.deps.repo.leaveLobby(this.id, id, { newHost, ...(reason === 'kicked' || reason === 'banned' ? { removal: { by: by!, kind: reason === 'banned' ? 'ban' as const : 'kick' as const } } : {}) });
    this.members.delete(id);
    this.deps.send(id, { t: 'lobby.left', reason: reason === 'timeout' ? 'left' : reason });
    if (!newHost) { this.close(); return; }
    this.hostId = newHost;
    if (this.phase === 'game') this.game?.removePlayer(id);
    // A departure that makes the pending start invalid cancels the countdown.
    if (this.phase === 'countdown' && this.startableError()) { this.phase = 'lobby'; this.countdownEndsAt = null; }
    this.pushLobby();
  }

  private close(): void {
    this.closed = true;
    this.deps.onClosed(this);
  }

  // ================================================================ lobby actions
  async handleLobby(id: string, msg: ClientMsg): Promise<void> {
    const isHost = id === this.hostId;
    const needHost = () => { if (!isHost) throw new RoomError('NOT_HOST', 'Only the host can do that.'); };
    const needLobby = () => { if (this.phase !== 'lobby') throw new RoomError('INVALID_ACTION', 'Settings are locked right now.'); };
    switch (msg.t) {
      case 'lobby.cosmetics':
        return this.run(async () => {
          if (this.phase !== 'lobby' && this.phase !== 'countdown' && this.phase !== 'ended') throw new RoomError('INVALID_ACTION', 'Not during a game.');
          const me = this.members.get(id)!;
          if ([...this.members.values()].some((m) => m.id !== id && m.color === msg.color)) throw new RoomError('COLOR_TAKEN', 'That colour is taken.');
          await this.deps.repo.setCosmetics(this.id, id, msg.color, msg.hat, msg.pet);
          me.color = msg.color; me.hat = msg.hat; me.pet = msg.pet;
          this.pushLobby();
        });
      case 'lobby.settings':
        return this.run(async () => {
          needHost(); needLobby();
          const merged = mergeSettings(this.settings, msg.patch);
          if (!merged.ok) throw new RoomError('BAD_SETTINGS', merged.error);
          if (merged.value.maxPlayers < this.members.size) throw new RoomError('BAD_SETTINGS', `There are already ${this.members.size} players here.`);
          await this.deps.repo.updateLobby(this.id, { settings: merged.value });
          this.settings = merged.value;
          this.pushLobby();
        });
      case 'lobby.visibility':
        return this.run(async () => {
          needHost(); needLobby();
          await this.deps.repo.updateLobby(this.id, { isPublic: msg.isPublic });
          this.isPublic = msg.isPublic;
          this.pushLobby();
        });
      case 'lobby.kick':
        return this.run(async () => {
          needHost();
          if (this.phase !== 'lobby' && this.phase !== 'countdown') throw new RoomError('INVALID_ACTION', 'You can only remove players in the lobby.');
          if (msg.target === id || !this.members.has(msg.target)) throw new RoomError('INVALID_ACTION', 'Invalid player.');
          await this.removeMember(msg.target, msg.ban ? 'banned' : 'kicked', id);
        });
      case 'lobby.start':
        return this.run(async () => {
          needHost(); needLobby();
          const err = this.startableError();
          if (err) throw err;
          this.phase = 'countdown';
          this.countdownEndsAt = this.deps.now() + START_COUNTDOWN_MS;
          this.pushLobby();
        });
      case 'lobby.cancelStart':
        return this.run(async () => {
          needHost();
          if (this.phase !== 'countdown') return;
          this.phase = 'lobby'; this.countdownEndsAt = null;
          this.pushLobby();
        });
      default:
        throw new RoomError('BAD_MESSAGE', 'Unsupported lobby action.');
    }
  }

  private startableError(): RoomError | null {
    const n = [...this.members.values()].filter((m) => m.connected).length;
    if (n < MIN_PLAYERS) return new RoomError('NOT_ENOUGH_PLAYERS', `At least ${MIN_PLAYERS} connected players are needed.`);
    if (this.settings.mimicCount > maxMimicsFor(n)) return new RoomError('TOO_MANY_MIMICS', `${n} players allow at most ${maxMimicsFor(n)} Mimic${maxMimicsFor(n) === 1 ? '' : 's'}.`);
    return null;
  }

  // ================================================================ chat
  async chat(id: string, text: string): Promise<void> {
    const clean = text.replace(/[\u0000-\u001f\u007f]/g, '').trim();
    if (!clean) return;
    const m = this.members.get(id)!;
    let channel: 'lobby' | 'meeting' | 'ghost';
    let audience: (x: Member) => boolean;
    if (this.phase !== 'game') { channel = 'lobby'; audience = () => true; }
    else {
      const g = this.game!;
      const me = g.players.get(id);
      if (!me || me.removed) throw new RoomError('INVALID_ACTION', 'Not in this game.');
      const isDead = (x: Member) => { const gp = g.players.get(x.id); return !!gp && !gp.alive && !gp.removed; };
      if (!me.alive) { channel = 'ghost'; audience = isDead; }
      else if (g.phase === 'meeting' && g.meeting && g.meeting.stage !== 'intro') { channel = 'meeting'; audience = (x) => !!g.players.get(x.id) && !g.players.get(x.id)!.removed; }
      else throw new RoomError('INVALID_ACTION', 'You can only talk during meetings.');
    }
    await this.deps.repo.insertChat(this.id, channel === 'lobby' ? null : this.matchId, id, channel, clean);
    this.broadcast({ t: 'chat', channel, from: id, name: m.name, color: m.color, text: clean, at: this.deps.now() }, audience);
  }

  // ================================================================ game
  handleGame(id: string, msg: ClientMsg): string | null {
    if (this.phase !== 'game' || !this.game) return 'No game is running.';
    return this.game.handle(id, msg, this.deps.now());
  }

  private log(kind: string, actor: string | null, target: string | null, payload: object = {}): void {
    this.events.push({ seq: this.eventSeq++, kind, actor, target, payload });
  }

  private async startGame(): Promise<void> {
    const players = [...this.members.values()].filter((m) => m.connected).sort((a, b) => a.joinedAt - b.joinedAt);
    // Members who are mid-reconnect when the countdown ends lose their seat rather than join a game blind.
    for (const m of [...this.members.values()].filter((x) => !x.connected)) await this.removeMember(m.id, 'timeout');
    if (this.closed) return;
    const err = this.startableError();
    if (err) { this.phase = 'lobby'; this.countdownEndsAt = null; this.pushLobby(); this.broadcast({ t: 'error', code: err.code, message: err.message }); return; }
    const order = players.map((p) => p.id);
    for (let i = order.length - 1; i > 0; i--) { const j = randomInt(i + 1); [order[i], order[j]] = [order[j]!, order[i]!]; }
    const mimicIds = new Set(order.slice(0, this.settings.mimicCount));
    const settings = this.settings;
    const inits = players.map((m) => ({ id: m.id, name: m.name, color: m.color, hat: m.hat, pet: m.pet, role: (mimicIds.has(m.id) ? 'mimic' : 'crew') as Role }));
    this.events = []; this.eventSeq = 0;
    const game = new Game(settings, inits, this.deps.now(), this.deps.rng, {
      send: (to, msg) => this.deps.send(to, msg),
      log: (k, a, t, p) => this.log(k, a, t, p),
      ended: (r) => { void this.run(() => this.finishGame(r)).catch((e) => console.error('[room] finish failed', e)); },
      isConnected: (sid) => this.members.get(sid)?.connected ?? false,
    });
    this.matchUsers = new Map(players.map((m) => [m.id, m.userId]));
    this.matchId = await this.deps.repo.startMatch(this.id, settings, inits.map((p) => ({
      sessionId: p.id, userId: this.members.get(p.id)!.userId, name: p.name, color: p.color, role: p.role,
      tasksAssigned: p.role === 'crew' ? game.players.get(p.id)!.tasks.length : 0,
    })));
    this.game = game;
    this.phase = 'game';
    this.countdownEndsAt = null;
    for (const p of inits) {
      this.deps.send(p.id, { t: 'game.start', role: p.role, mimics: p.role === 'mimic' ? [...mimicIds] : [], roster: game.roster(p.id), map: settings.map, settings });
      this.deps.send(p.id, { t: 'phase', phase: 'reveal', endsAt: game.phaseEndsAt, roster: game.roster(p.id) });
    }
    this.pushLobby();
  }

  private async finishGame(r: GameResult): Promise<void> {
    if (!this.game || !this.matchId) return;
    const g = this.game;
    const roles = Object.fromEntries([...g.players.values()].map((p) => [p.id, p.role])) as Record<string, Role>;
    const msg: ServerMsg = { t: 'gameover', winner: r.winner, reason: r.reason, roles, roster: g.roster('') };
    this.lastResult = { msg, roles };
    this.phase = 'ended';
    this.endedUntil = this.deps.now() + GAME_OVER_MS;
    this.broadcast(msg);
    const trailing = this.events.splice(0);
    const matchId = this.matchId;
    const save = () => this.deps.repo.endMatch(this.id, matchId, { winner: r.winner, reason: r.reason }, r.stats.map((s) => ({
      sessionId: s.id, userId: this.matchUsers.get(s.id) ?? null, role: s.role, tasksCompleted: s.tasksCompleted, kills: s.kills,
      died: s.died, ejected: s.ejected, killed: s.killed, leftEarly: s.leftEarly, emergencies: s.emergencies, reports: s.reports,
    })), trailing, 'open');
    for (let attempt = 1; ; attempt++) {
      try { await save(); break; } catch (e) {
        console.error(`[room] endMatch failed (attempt ${attempt}) for match ${matchId}`, e);
        if (attempt >= 3) break;
        await new Promise((res) => setTimeout(res, 250 * attempt));
      }
    }
    this.pushLobby();
  }

  // ================================================================ tick
  tick(): void {
    if (this.closed) return;
    const now = this.deps.now();
    if (this.phase === 'countdown' && this.countdownEndsAt !== null && now >= this.countdownEndsAt) {
      this.phase = 'starting';
      void this.run(() => this.startGame()).catch((e) => {
        console.error('[room] start failed', e);
        this.phase = 'lobby'; this.countdownEndsAt = null; this.game = null; this.matchId = null;
        this.broadcast({ t: 'error', code: 'SERVER_ERROR', message: 'The game could not be started.' });
        this.pushLobby();
      });
    }
    if (this.phase === 'game' && this.game) {
      this.game.tick(now);
      if (this.phase === 'game' && this.game.phase !== 'ended') for (const m of this.members.values()) {
        if (!m.connected) continue;
        const snap = this.game.snapshot(m.id);
        if (snap) this.deps.send(m.id, snap);
      }
      if (now - this.lastFlush > 1000 && this.events.length) {
        this.lastFlush = now;
        void this.run(async () => {
          if (!this.matchId || this.phase !== 'game') return;
          const batch = this.events.splice(0);
          try { await this.deps.repo.logEvents(this.matchId, batch); }
          catch (e) { console.error('[room] event flush failed; requeueing', e); this.events.unshift(...batch); }
        });
      }
    }
    if (this.phase === 'ended' && now >= this.endedUntil) {
      this.phase = 'lobby'; this.game = null; this.matchId = null; this.lastResult = null;
      this.broadcast({ t: 'phase', phase: 'lobby', endsAt: null, roster: [] });
      this.pushLobby();
    }
    // Grace expiry for disconnected members.
    const grace = this.phase === 'game' ? GAME_GRACE_MS : LOBBY_GRACE_MS;
    for (const m of this.members.values()) {
      if (!m.connected && m.disconnectedAt !== null && now - m.disconnectedAt >= grace) {
        m.disconnectedAt = null; // prevent re-queueing while the removal is in flight
        void this.leave(m.id, 'timeout').catch((e) => console.error('[room] grace removal failed', e));
      }
    }
  }
}
