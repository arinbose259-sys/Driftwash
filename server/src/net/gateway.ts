import type { IncomingMessage } from 'node:http';
import { WebSocketServer, type WebSocket } from 'ws';
import { ClientMsgSchema, type ClientMsg, type ErrorCode, type ServerMsg } from '@driftwatch/shared';
import { Bucket } from './rateLimit.js';
import { DbError, type Repo, type SessionRow } from '../db/repo.js';
import { RoomManager } from '../game/manager.js';
import { RoomError } from '../game/room.js';

const MAX_MSG_BYTES = 4096;
const MAX_VIOLATIONS = 200;
const HEARTBEAT_MS = 15_000;

interface Conn {
  ws: WebSocket;
  session: SessionRow | null;
  alive: boolean;
  input: Bucket;
  chat: Bucket;
  action: Bucket;
  violations: number;
}

const DB_CODES: Record<string, ErrorCode> = {
  NOT_FOUND: 'NOT_FOUND', LOBBY_FULL: 'LOBBY_FULL', IN_PROGRESS: 'IN_PROGRESS', BANNED: 'BANNED', CLOSED: 'CLOSED',
  COLOR_TAKEN: 'COLOR_TAKEN', ALREADY_IN_LOBBY: 'ALREADY_IN_LOBBY', INVALID_ACTION: 'INVALID_ACTION', UNAUTHORIZED: 'UNAUTHORIZED',
};

const LOBBY_ACTIONS = new Set(['lobby.cosmetics', 'lobby.settings', 'lobby.visibility', 'lobby.kick', 'lobby.start', 'lobby.cancelStart']);

export class Gateway {
  private sockets = new Map<string, Conn>(); // session id -> current connection
  readonly manager: RoomManager;
  private wss: WebSocketServer;

  constructor(private repo: Repo, private allowedOrigins: string[]) {
    this.manager = new RoomManager({ repo, send: (sid, m) => this.send(sid, m), isConnected: (sid) => this.sockets.has(sid) });
    this.wss = new WebSocketServer({ noServer: true, maxPayload: MAX_MSG_BYTES });
    this.wss.on('connection', (ws) => this.onConnection(ws));
    setInterval(() => {
      for (const c of this.allConns) {
        if (!c.alive) { c.ws.terminate(); continue; }
        c.alive = false;
        c.ws.ping();
      }
    }, HEARTBEAT_MS).unref();
  }

  private allConns = new Set<Conn>();

  originAllowed(origin: string | undefined, host: string | undefined): boolean {
    if (!origin) return true; // non-browser clients (tests, bots) send no Origin
    try {
      const u = new URL(origin);
      if (this.allowedOrigins.includes(origin)) return true;
      if (host && u.host === host) return true;
      return this.allowedOrigins.length === 0 && (u.hostname === 'localhost' || u.hostname === '127.0.0.1');
    } catch { return false; }
  }

  handleUpgrade(req: IncomingMessage, socket: import('node:stream').Duplex, head: Buffer): void {
    if (!this.originAllowed(req.headers.origin, req.headers.host)) { socket.write('HTTP/1.1 403 Forbidden\r\n\r\n'); socket.destroy(); return; }
    this.wss.handleUpgrade(req, socket, head, (ws) => this.wss.emit('connection', ws, req));
  }

  send(sessionId: string, msg: ServerMsg): void {
    const c = this.sockets.get(sessionId);
    if (c && c.ws.readyState === c.ws.OPEN) c.ws.send(JSON.stringify(msg));
  }
  private reply(c: Conn, msg: ServerMsg): void { if (c.ws.readyState === c.ws.OPEN) c.ws.send(JSON.stringify(msg)); }
  private fail(c: Conn, code: ErrorCode, message: string): void { this.reply(c, { t: 'error', code, message }); }

  private onConnection(ws: WebSocket): void {
    const now = Date.now();
    const c: Conn = { ws, session: null, alive: true, input: new Bucket(40, 60, now), chat: new Bucket(0.8, 3, now), action: new Bucket(15, 30, now), violations: 0 };
    this.allConns.add(c);
    ws.on('pong', () => { c.alive = true; });
    ws.on('message', (data, isBinary) => {
      c.alive = true;
      if (isBinary) return this.violate(c);
      let parsed: ClientMsg;
      try {
        const r = ClientMsgSchema.safeParse(JSON.parse(data.toString()));
        if (!r.success) { this.fail(c, 'BAD_MESSAGE', 'Malformed message.'); return this.violate(c); }
        parsed = r.data;
      } catch { this.fail(c, 'BAD_MESSAGE', 'Malformed message.'); return this.violate(c); }
      this.dispatch(c, parsed).catch((e) => this.handleError(c, e));
    });
    ws.on('close', () => {
      this.allConns.delete(c);
      if (c.session && this.sockets.get(c.session.id) === c) {
        this.sockets.delete(c.session.id);
        this.manager.unsubscribe(c.session.id);
        this.manager.roomOf(c.session.id)?.disconnected(c.session.id);
      }
    });
  }

  private violate(c: Conn): void {
    if (++c.violations > MAX_VIOLATIONS) c.ws.close(4008, 'Too many invalid messages');
  }

  private handleError(c: Conn, e: unknown): void {
    if (e instanceof RoomError) return this.fail(c, e.code, e.message);
    if (e instanceof DbError) return this.fail(c, DB_CODES[e.code] ?? 'INVALID_ACTION', e.message);
    console.error('[gateway] unexpected error', e);
    this.fail(c, 'SERVER_ERROR', 'Something went wrong on the server.');
  }

  private async dispatch(c: Conn, msg: ClientMsg): Promise<void> {
    const now = Date.now();
    if (msg.t === 'ping') return this.reply(c, { t: 'pong', c: msg.c, s: now });
    if (msg.t === 'input') { if (!c.input.take(now)) { this.violate(c); return; } }
    else if (msg.t === 'chat') { if (!c.chat.take(now)) return this.fail(c, 'RATE_LIMITED', 'Slow down a little.'); }
    else if (!c.action.take(now)) { this.violate(c); return this.fail(c, 'RATE_LIMITED', 'Too many actions.'); }

    if (msg.t === 'hello') {
      if (c.session) return this.fail(c, 'INVALID_ACTION', 'Already identified.');
      const session = await this.repo.sessionByToken(msg.token);
      if (!session) { this.fail(c, 'UNAUTHORIZED', 'Session expired. Please pick a name again.'); c.ws.close(4001, 'unauthorized'); return; }
      const prev = this.sockets.get(session.id);
      if (prev && prev !== c) { prev.session = null; prev.ws.close(4002, 'Opened in another tab'); }
      c.session = session;
      this.sockets.set(session.id, c);
      this.reply(c, { t: 'welcome', sessionId: session.id, name: session.displayName, username: session.username, serverNow: now });
      this.manager.roomOf(session.id)?.resume(session.id);
      return;
    }
    const s = c.session;
    if (!s) return this.fail(c, 'UNAUTHORIZED', 'Say hello first.');

    switch (msg.t) {
      case 'lobbies.subscribe': return this.manager.subscribe(s.id);
      case 'lobbies.unsubscribe': return this.manager.unsubscribe(s.id);
      case 'lobby.create': { await this.manager.create(s, msg.isPublic, msg.presetId); this.manager.unsubscribe(s.id); return; }
      case 'lobby.join': { await this.manager.join(s, msg.code); this.manager.unsubscribe(s.id); return; }
    }
    const room = this.manager.roomOf(s.id);
    if (!room) return msg.t === 'input' ? undefined : this.fail(c, 'NOT_IN_LOBBY', 'You are not in a lobby.');
    if (msg.t === 'lobby.leave') return room.leave(s.id, 'left');
    if (msg.t === 'chat') return room.chat(s.id, msg.text);
    if (LOBBY_ACTIONS.has(msg.t)) return room.handleLobby(s.id, msg);
    const err = room.handleGame(s.id, msg);
    if (err && msg.t !== 'input') this.fail(c, 'INVALID_ACTION', err);
  }

  /** Refreshes the cached display name on a live connection (after a rename or login). */
  updateSession(session: SessionRow): void {
    const c = this.sockets.get(session.id);
    if (c) c.session = session;
  }
}
