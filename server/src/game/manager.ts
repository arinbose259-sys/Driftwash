import { randomInt } from 'node:crypto';
import { CODE_REGEX, DEFAULT_SETTINGS, TICK_MS, type LobbySummary, type ServerMsg } from '@driftwatch/shared';
import { Room, RoomError } from './room.js';
import type { Repo, SessionRow } from '../db/repo.js';

export interface ManagerDeps {
  repo: Repo;
  send(sessionId: string, msg: ServerMsg): void;
  isConnected(sessionId: string): boolean;
}

/** Owns every live room in this process, the code index, and the public lobby list subscribers. */
export class RoomManager {
  rooms = new Map<string, Room>(); // by code
  private bySession = new Map<string, Room>();
  private subscribers = new Set<string>();
  private listDirty = false;
  private timer: NodeJS.Timeout | null = null;

  constructor(private deps: ManagerDeps) {}

  start(): void {
    let next = Date.now();
    const loop = () => {
      const now = Date.now();
      for (const room of this.rooms.values()) {
        try { room.tick(); } catch (e) { console.error(`[tick] room ${room.code}`, e); }
      }
      if (this.listDirty) { this.listDirty = false; this.pushList(); }
      next += TICK_MS;
      if (next < now - 1000) next = now; // fell far behind (e.g. debugger): resync instead of bursting
      this.timer = setTimeout(loop, Math.max(0, next - Date.now()));
    };
    this.timer = setTimeout(loop, TICK_MS);
  }
  stop(): void { if (this.timer) clearTimeout(this.timer); }

  roomOf(sessionId: string): Room | undefined {
    const r = this.bySession.get(sessionId);
    if (r && (!r.members.has(sessionId) || r.closed)) { this.bySession.delete(sessionId); return undefined; }
    return r;
  }

  private makeRoom(id: string, code: string, hostId: string, isPublic: boolean, settings = DEFAULT_SETTINGS): Room {
    const room = new Room(id, code, hostId, isPublic, settings, {
      repo: this.deps.repo,
      send: (sid, msg) => this.deps.send(sid, msg),
      isConnected: (sid) => this.deps.isConnected(sid),
      onChanged: (r) => { for (const sid of r.members.keys()) this.bySession.set(sid, r); this.listDirty = true; },
      onClosed: (r) => {
        this.rooms.delete(r.code);
        for (const [sid, rr] of this.bySession) if (rr === r) this.bySession.delete(sid);
        this.listDirty = true;
      },
      now: () => Date.now(),
      rng: () => randomInt(0, 2 ** 31) / 2 ** 31,
    });
    this.rooms.set(code, room);
    return room;
  }

  async create(session: SessionRow, isPublic: boolean, presetId?: string): Promise<Room> {
    await this.leaveIdleLobby(session.id);
    let settings = DEFAULT_SETTINGS;
    if (presetId) {
      if (!session.userId) throw new RoomError('UNAUTHORIZED', 'Presets need an account.');
      settings = (await this.deps.repo.getPreset(session.userId, presetId)) ?? DEFAULT_SETTINGS;
    }
    const { id, code } = await this.deps.repo.createLobby(session.id, isPublic, settings);
    const room = this.makeRoom(id, code, session.id, isPublic, settings);
    room.members.set(session.id, { id: session.id, name: session.displayName, userId: session.userId, color: 0, hat: 'none', pet: 'none', joinedAt: Date.now(), connected: true, disconnectedAt: null });
    this.bySession.set(session.id, room);
    this.deps.send(session.id, { t: 'lobby', state: room.lobbyState() });
    this.listDirty = true;
    return room;
  }

  async join(session: SessionRow, rawCode: string): Promise<Room> {
    const code = rawCode.replace(/\s+/g, '').toUpperCase();
    if (!CODE_REGEX.test(code)) throw new RoomError('INVALID_CODE', 'Codes are 6 letters and digits (no I, O, 0 or 1).');
    const room = this.rooms.get(code);
    if (!room || room.closed) {
      if (await this.deps.repo.wasRecentlyClosed(code)) throw new RoomError('CLOSED', 'That lobby has closed.');
      throw new RoomError('NOT_FOUND', `No lobby with code ${code}.`);
    }
    const current = this.roomOf(session.id);
    if (current && current !== room) await this.leaveIdleLobby(session.id);
    await room.join({ id: session.id, name: session.displayName, userId: session.userId });
    this.bySession.set(session.id, room);
    return room;
  }

  /** Leaving one lobby for another is allowed from the lobby; abandoning a running game needs an explicit leave. */
  private async leaveIdleLobby(sessionId: string): Promise<void> {
    const current = this.roomOf(sessionId);
    if (!current) return;
    if (current.phase === 'game' || current.phase === 'starting') throw new RoomError('ALREADY_IN_LOBBY', `You are in a game in progress (code ${current.code}). Leave it first.`);
    await current.leave(sessionId, 'left');
    this.bySession.delete(sessionId);
  }

  subscribe(sessionId: string): void { this.subscribers.add(sessionId); this.deps.send(sessionId, { t: 'lobbies', list: this.list() }); }
  unsubscribe(sessionId: string): void { this.subscribers.delete(sessionId); }

  list(): LobbySummary[] {
    return [...this.rooms.values()].map((r) => r.summary()).filter((s): s is LobbySummary => s !== null).sort((a, b) => b.players - a.players || a.code.localeCompare(b.code)).slice(0, 100);
  }
  private pushList(): void {
    if (!this.subscribers.size) return;
    const msg: ServerMsg = { t: 'lobbies', list: this.list() };
    for (const sid of this.subscribers) this.deps.send(sid, msg);
  }
}
