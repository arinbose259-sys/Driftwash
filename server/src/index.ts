import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { GameSettingsSchema } from '@driftwatch/shared';
import { createPool } from './db/pool.js';
import { migrate } from './db/migrate.js';
import { DbError, Repo, type SessionRow } from './db/repo.js';
import { Gateway } from './net/gateway.js';
import { KeyedLimiter } from './net/rateLimit.js';

const PORT = Number(process.env.PORT ?? 8080);
const ORIGINS = (process.env.ALLOWED_ORIGINS ?? '').split(',').map((s) => s.trim()).filter(Boolean);
const STATIC_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../client/dist');
const MAX_BODY = 8 * 1024;

const db = createPool();
await migrate(db);
const repo = new Repo(db);
const recovered = await repo.recoverAfterRestart();
if (recovered.lobbies || recovered.matches) console.log(`[boot] closed ${recovered.lobbies} stale lobbies, aborted ${recovered.matches} matches`);
const gateway = new Gateway(repo, ORIGINS);
gateway.manager.start();

const authLimiter = new KeyedLimiter(0.2, 10); // 10 burst, then one per 5s per IP
const apiLimiter = new KeyedLimiter(5, 30);

class HttpError extends Error { constructor(public status: number, message: string) { super(message); } }

function ip(req: IncomingMessage): string { return req.socket.remoteAddress ?? 'unknown'; }

function json(res: ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
  res.end(JSON.stringify(body));
}

async function readJson(req: IncomingMessage): Promise<Record<string, unknown>> {
  if (!(req.headers['content-type'] ?? '').startsWith('application/json')) throw new HttpError(415, 'Expected JSON.');
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > MAX_BODY) throw new HttpError(413, 'Body too large.');
    chunks.push(chunk as Buffer);
  }
  try {
    const v = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
    if (typeof v !== 'object' || v === null || Array.isArray(v)) throw new Error();
    return v;
  } catch { throw new HttpError(400, 'Invalid JSON.'); }
}

async function auth(req: IncomingMessage): Promise<SessionRow> {
  const h = req.headers.authorization ?? '';
  const token = h.startsWith('Bearer ') ? h.slice(7) : '';
  const s = token ? await repo.sessionByToken(token) : null;
  if (!s) throw new HttpError(401, 'Not signed in.');
  return s;
}
const str = (v: unknown, field: string): string => { if (typeof v !== 'string') throw new HttpError(400, `${field} is required.`); return v; };

async function api(req: IncomingMessage, res: ServerResponse, url: URL): Promise<void> {
  if (!apiLimiter.take(ip(req))) throw new HttpError(429, 'Too many requests.');
  const route = `${req.method} ${url.pathname}`;
  switch (route) {
    case 'POST /api/session': {
      if (!authLimiter.take(ip(req))) throw new HttpError(429, 'Too many requests.');
      const body = await readJson(req);
      const { token, session } = await repo.createGuestSession(str(body.name, 'name'));
      return json(res, 201, { token, session });
    }
    case 'POST /api/session/name': {
      const s = await auth(req);
      const name = await repo.setDisplayName(s.id, str((await readJson(req)).name, 'name'));
      gateway.updateSession({ ...s, displayName: name });
      return json(res, 200, { name });
    }
    case 'POST /api/register': {
      if (!authLimiter.take(ip(req))) throw new HttpError(429, 'Too many requests.');
      const s = await auth(req);
      const body = await readJson(req);
      await repo.register(s.id, str(body.username, 'username'), str(body.password, 'password'));
      const updated = (await repo.sessionByToken((req.headers.authorization ?? '').slice(7)))!;
      gateway.updateSession(updated);
      return json(res, 200, { session: updated });
    }
    case 'POST /api/login': {
      if (!authLimiter.take(ip(req))) throw new HttpError(429, 'Too many requests.');
      const body = await readJson(req);
      const out = await repo.login(str(body.username, 'username'), str(body.password, 'password'), typeof body.name === 'string' ? body.name : null);
      return json(res, 200, out);
    }
    case 'GET /api/me': return json(res, 200, { session: await auth(req) });
    case 'GET /api/stats': {
      const s = await auth(req);
      return json(res, 200, { stats: s.userId ? await repo.getStats(s.userId) : null });
    }
    case 'GET /api/history': {
      const s = await auth(req);
      return json(res, 200, { matches: await repo.getHistory({ userId: s.userId, sessionId: s.id }) });
    }
    case 'GET /api/presets': {
      const s = await auth(req);
      if (!s.userId) throw new HttpError(403, 'Presets need an account.');
      return json(res, 200, { presets: await repo.listPresets(s.userId) });
    }
    case 'POST /api/presets': {
      const s = await auth(req);
      if (!s.userId) throw new HttpError(403, 'Presets need an account.');
      const body = await readJson(req);
      const parsed = GameSettingsSchema.safeParse(body.settings);
      if (!parsed.success) throw new HttpError(400, 'Invalid settings.');
      return json(res, 200, { id: await repo.savePreset(s.userId, str(body.name, 'name'), parsed.data) });
    }
    case 'GET /api/health': {
      await db.query('SELECT 1');
      return json(res, 200, { ok: true, rooms: gateway.manager.rooms.size });
    }
  }
  const del = /^DELETE \/api\/presets\/([0-9a-f-]{36})$/.exec(route);
  if (del) {
    const s = await auth(req);
    if (!s.userId) throw new HttpError(403, 'Presets need an account.');
    if (!(await repo.deletePreset(s.userId, del[1]!))) throw new HttpError(404, 'Preset not found.');
    return json(res, 200, { ok: true });
  }
  throw new HttpError(404, 'Not found.');
}

const MIME: Record<string, string> = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml', '.png': 'image/png', '.ico': 'image/x-icon', '.woff2': 'font/woff2', '.json': 'application/json' };

async function serveStatic(res: ServerResponse, pathname: string): Promise<void> {
  const safe = path.normalize(decodeURIComponent(pathname)).replace(/^(\.\.[/\\])+/, '');
  let file = path.join(STATIC_DIR, safe);
  if (!file.startsWith(STATIC_DIR)) throw new HttpError(403, 'Forbidden.');
  try { if ((await stat(file)).isDirectory()) file = path.join(file, 'index.html'); }
  catch { file = path.join(STATIC_DIR, 'index.html'); } // SPA fallback
  try {
    const data = await readFile(file);
    const ext = path.extname(file);
    res.writeHead(200, { 'content-type': MIME[ext] ?? 'application/octet-stream', 'cache-control': file.includes('/assets/') ? 'public, max-age=31536000, immutable' : 'no-cache' });
    res.end(data);
  } catch { res.writeHead(404, { 'content-type': 'text/plain' }); res.end('Client not built. Run `npm run build` or use the Vite dev server.'); }
}

const server = createServer(async (req, res) => {
  res.setHeader('x-content-type-options', 'nosniff');
  res.setHeader('referrer-policy', 'no-referrer');
  res.setHeader('x-frame-options', 'DENY');
  const url = new URL(req.url ?? '/', 'http://local');
  try {
    if (url.pathname.startsWith('/api/')) await api(req, res, url);
    else if (req.method === 'GET' || req.method === 'HEAD') await serveStatic(res, url.pathname);
    else throw new HttpError(405, 'Method not allowed.');
  } catch (e) {
    if (e instanceof HttpError) return json(res, e.status, { error: e.message });
    if (e instanceof DbError) return json(res, e.code === 'UNAUTHORIZED' ? 401 : e.code === 'USERNAME_TAKEN' ? 409 : 400, { error: e.message, code: e.code });
    console.error('[http]', e);
    json(res, 500, { error: 'Server error.' });
  }
});

server.on('upgrade', (req, socket, head) => {
  if (new URL(req.url ?? '/', 'http://local').pathname !== '/ws') { socket.destroy(); return; }
  gateway.handleUpgrade(req, socket, head);
});

server.listen(PORT, () => console.log(`[driftwatch] listening on http://localhost:${PORT}`));

const shutdown = async () => {
  console.log('[driftwatch] shutting down');
  gateway.manager.stop();
  server.close();
  await db.end();
  process.exit(0);
};
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
