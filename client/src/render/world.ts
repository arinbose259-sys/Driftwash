import {
  BASE_SPEED, GHOST_SPEED_MULT, INPUT_DT, INTERACT_RANGE, MAPS, TILE_FLOOR, TILE_PROP, buildGrid, castRay, moveWithCollision, sanitizeInput, stationPoint,
  type Grid, type MapDef, type PlayerView, type Point, type Snapshot,
} from '@driftwatch/shared';
import { drawBody, drawPet, drawPod } from './character.js';
import { latestSnap, rosterEntry, store } from '../store.js';

export const TILE = 48;
const W = 1280, H = 720;
const INTERP_DELAY = 100; // ms behind the newest snapshot that remote players are drawn

interface MapCache { map: MapDef; grid: Grid; floor: HTMLCanvasElement; walls: HTMLCanvasElement }
const caches = new Map<string, MapCache>();

export function mapCache(id: MapDef['id']): MapCache {
  let c = caches.get(id);
  if (!c) { const map = MAPS[id]; const grid = buildGrid(map); c = { map, grid, ...prerender(map, grid) }; caches.set(id, c); }
  return c;
}

/** Pre-renders static floor and wall layers once per map. Walls are drawn with a lit top face and a darker front face. */
function prerender(map: MapDef, grid: Grid): { floor: HTMLCanvasElement; walls: HTMLCanvasElement } {
  const floor = document.createElement('canvas'); floor.width = map.width * TILE; floor.height = map.height * TILE;
  const walls = document.createElement('canvas'); walls.width = floor.width; walls.height = floor.height;
  const f = floor.getContext('2d')!, w = walls.getContext('2d')!;
  f.fillStyle = '#05090d'; f.fillRect(0, 0, floor.width, floor.height);
  const isFloor = (x: number, y: number) => x >= 0 && y >= 0 && x < grid.w && y < grid.h && grid.cells[y * grid.w + x] !== 0;
  const roomColor = (x: number, y: number) => map.rooms.find((r) => x >= r.rect.x && x < r.rect.x + r.rect.w && y >= r.rect.y && y < r.rect.y + r.rect.h)?.floor ?? '#3a4752';
  for (let y = 0; y < grid.h; y++) for (let x = 0; x < grid.w; x++) {
    if (!isFloor(x, y)) continue;
    const base = roomColor(x, y);
    f.fillStyle = base; f.fillRect(x * TILE, y * TILE, TILE, TILE);
    f.fillStyle = (x + y) % 2 ? 'rgba(255,255,255,.035)' : 'rgba(0,0,0,.05)'; f.fillRect(x * TILE, y * TILE, TILE, TILE);
    f.strokeStyle = 'rgba(0,0,0,.18)'; f.lineWidth = 1; f.strokeRect(x * TILE + 0.5, y * TILE + 0.5, TILE - 1, TILE - 1);
    f.fillStyle = 'rgba(255,255,255,.07)'; for (const [rx, ry] of [[6, 6], [TILE - 8, 6], [6, TILE - 8], [TILE - 8, TILE - 8]]) f.fillRect(x * TILE + rx!, y * TILE + ry!, 2, 2);
    if (grid.cells[y * grid.w + x] === TILE_PROP) {
      f.fillStyle = '#2a3a46'; f.fillRect(x * TILE + 2, y * TILE + 2, TILE - 4, TILE - 4);
      f.fillStyle = '#3d5363'; f.fillRect(x * TILE + 2, y * TILE + 2, TILE - 4, 10);
    }
  }
  // walls: any non-floor cell bordering floor
  for (let y = 0; y < grid.h; y++) for (let x = 0; x < grid.w; x++) {
    if (isFloor(x, y)) continue;
    let near = false;
    for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) if (isFloor(x + dx, y + dy)) near = true;
    if (!near) continue;
    const front = isFloor(x, y + 1);
    w.fillStyle = '#1c2c38'; w.fillRect(x * TILE, y * TILE, TILE, TILE);
    w.fillStyle = '#2d4556'; w.fillRect(x * TILE, y * TILE, TILE, 8);
    if (front) { w.fillStyle = '#16232d'; w.fillRect(x * TILE, y * TILE + TILE * 0.45, TILE, TILE * 0.55); w.fillStyle = '#4fd1c5'; w.globalAlpha = 0.18; w.fillRect(x * TILE, y * TILE + TILE - 4, TILE, 2); w.globalAlpha = 1; }
  }
  // the emergency beacon on its table
  const e = map.emergency;
  f.fillStyle = '#5a1a22'; f.beginPath(); f.arc(e.x * TILE, e.y * TILE, TILE * 0.55, 0, Math.PI * 2); f.fill();
  f.fillStyle = '#ff4f6d'; f.beginPath(); f.arc(e.x * TILE, e.y * TILE, TILE * 0.38, 0, Math.PI * 2); f.fill();
  f.fillStyle = 'rgba(255,255,255,.35)'; f.beginPath(); f.arc(e.x * TILE - 5, e.y * TILE - 6, TILE * 0.12, 0, Math.PI * 2); f.fill();
  // room labels
  f.font = 'bold 22px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; f.textAlign = 'center'; f.fillStyle = 'rgba(255,255,255,.13)';
  for (const r of map.rooms) f.fillText(r.name.toUpperCase(), (r.rect.x + r.rect.w / 2) * TILE, (r.rect.y + r.rect.h - 0.6) * TILE);
  // ducts
  for (const d of map.ducts) {
    f.fillStyle = '#1a242c'; f.fillRect(d.x * TILE + 6, d.y * TILE + 10, TILE - 12, TILE - 20);
    f.strokeStyle = '#5c6c78'; f.lineWidth = 2; f.strokeRect(d.x * TILE + 6, d.y * TILE + 10, TILE - 12, TILE - 20);
    for (let i = 0; i < 4; i++) { f.fillStyle = '#5c6c78'; f.fillRect(d.x * TILE + 10, d.y * TILE + 15 + i * 5, TILE - 20, 2); }
  }
  return { floor, walls };
}

// ======================================================================= local prediction
interface Pending { seq: number; dx: number; dy: number }
export const predict = { x: 0, y: 0, seq: 0, pending: [] as Pending[], ready: false, walk: 0 };

/** Called at 30 Hz with the current input vector: send it, apply it locally with the server's own movement code. */
export function stepLocal(dx: number, dy: number, send: (m: { t: 'input'; seq: number; dx: number; dy: number }) => void): void {
  const g = store.game; const snap = latestSnap();
  if (!g || !snap) return;
  const v = sanitizeInput(dx, dy);
  const seq = ++predict.seq;
  send({ t: 'input', seq, dx: v.dx, dy: v.dy });
  predict.pending.push({ seq, dx: v.dx, dy: v.dy });
  if (predict.pending.length > 90) predict.pending.shift();
  if (g.phase === 'playing' && !snap.you.inVent) {
    const p = applyMove({ x: predict.x, y: predict.y }, v.dx, v.dy, snap);
    if (p.x !== predict.x || p.y !== predict.y) predict.walk += 0.12;
    predict.x = p.x; predict.y = p.y;
  }
}

function applyMove(p: Point, dx: number, dy: number, snap: Snapshot): Point {
  const g = store.game!;
  const { map, grid } = mapCache(g.map);
  if (dx === 0 && dy === 0) return p;
  const speed = BASE_SPEED * g.settings.playerSpeed * (snap.you.alive ? 1 : GHOST_SPEED_MULT) * INPUT_DT;
  return moveWithCollision(grid, p, dx * speed, dy * speed, closedState(map, snap), !snap.you.alive);
}

function closedState(map: MapDef, snap: Snapshot): boolean[] { return map.doors.map((d) => snap.closedDoors.includes(d.id)); }

/** Server reconciliation: rewind to the authoritative position and replay inputs it has not processed yet. */
export function reconcile(snap: Snapshot): void {
  predict.pending = predict.pending.filter((p) => p.seq > snap.you.lastSeq);
  let pos = { x: snap.you.x, y: snap.you.y };
  if (store.game?.phase === 'playing' && !snap.you.inVent) for (const p of predict.pending) pos = applyMove(pos, p.dx, p.dy, snap);
  const err = Math.hypot(pos.x - predict.x, pos.y - predict.y);
  // Tiny corrections are blended to avoid visible jitter; anything larger snaps (teleports, kills, respawns).
  if (!predict.ready || err > 1.5) { predict.x = pos.x; predict.y = pos.y; predict.ready = true; }
  else if (err > 0.001) { predict.x += (pos.x - predict.x) * 0.35; predict.y += (pos.y - predict.y) * 0.35; }
}

// ======================================================================= remote interpolation
function interpolated(serverNow: number): Map<string, PlayerView & { walk: number }> {
  const snaps = store.game?.snaps ?? [];
  const out = new Map<string, PlayerView & { walk: number }>();
  if (!snaps.length) return out;
  const t = serverNow - INTERP_DELAY;
  let a = snaps[0]!, b = snaps[snaps.length - 1]!;
  for (let i = 0; i < snaps.length - 1; i++) if (snaps[i]!.now <= t && snaps[i + 1]!.now >= t) { a = snaps[i]!; b = snaps[i + 1]!; break; }
  const k = b.now === a.now ? 1 : Math.max(0, Math.min(1, (t - a.now) / (b.now - a.now)));
  // Only players present in the newer frame are drawn: if the server stopped sending someone, they are gone this frame.
  for (const pb of b.players) {
    const pa = a.players.find((p) => p.id === pb.id) ?? pb;
    const jump = Math.hypot(pb.x - pa.x, pb.y - pa.y) > 2.5;
    out.set(pb.id, { ...pb, x: jump ? pb.x : pa.x + (pb.x - pa.x) * k, y: jump ? pb.y : pa.y + (pb.y - pa.y) * k, walk: t / 260 });
  }
  return out;
}

// ======================================================================= frame
export interface Highlights { stations: string[]; ducts: string[] }

export function drawWorld(g: CanvasRenderingContext2D, serverNow: number, hl: Highlights): void {
  const game = store.game; const snap = latestSnap();
  g.fillStyle = '#04080c'; g.fillRect(0, 0, W, H);
  if (!game || !snap) return;
  const { map, grid, floor, walls } = mapCache(game.map);
  const me = { x: predict.x, y: predict.y };
  const camX = Math.round(me.x * TILE - W / 2), camY = Math.round(me.y * TILE - H / 2);
  const t = performance.now() / 1000;
  g.save();
  g.translate(-camX, -camY);
  g.drawImage(floor, 0, 0);

  // stations: glow when usable
  for (const id of hl.stations) {
    const p = stationPoint(map, id);
    const pulse = 0.55 + Math.sin(t * 5) * 0.25;
    g.strokeStyle = `rgba(255,200,87,${pulse})`; g.lineWidth = 3;
    g.beginPath(); g.arc(p.x * TILE, p.y * TILE, TILE * 0.42, 0, Math.PI * 2); g.stroke();
  }
  for (const s of map.stations) {
    g.fillStyle = '#26414f'; g.fillRect(s.x * TILE + 12, s.y * TILE + 4, TILE - 24, 16);
    g.fillStyle = hl.stations.includes(s.id) ? '#ffc857' : '#4fd1c5'; g.fillRect(s.x * TILE + 16, s.y * TILE + 8, TILE - 32, 6);
  }
  for (const id of hl.ducts) {
    const d = map.ducts.find((x) => x.id === id)!;
    g.strokeStyle = '#ff4f6d'; g.lineWidth = 3; g.strokeRect(d.x * TILE + 4, d.y * TILE + 8, TILE - 8, TILE - 16);
  }
  // duct lid pops
  for (const ev of game.ventEvents) {
    const age = (performance.now() - ev.at) / 1000;
    if (age > 0.6) continue;
    const d = map.ducts.find((x) => x.id === ev.duct)!;
    g.fillStyle = `rgba(150,170,180,${1 - age / 0.6})`; g.fillRect(d.x * TILE + 4, d.y * TILE + 4 - age * 30, TILE - 8, 8);
  }
  game.ventEvents = game.ventEvents.filter((e) => performance.now() - e.at < 1000);

  // security cameras: blink red while someone is watching
  for (const c of map.cameras) {
    g.fillStyle = '#2b3944'; g.beginPath(); g.arc(c.x * TILE, c.y * TILE - TILE * 0.5, 8, 0, Math.PI * 2); g.fill();
    g.fillStyle = snap.camsInUse && Math.floor(t * 2) % 2 === 0 ? '#ff3b3b' : '#4a5a66';
    g.beginPath(); g.arc(c.x * TILE, c.y * TILE - TILE * 0.5, 4, 0, Math.PI * 2); g.fill();
  }

  for (const b of snap.bodies) drawBody(g, b.x * TILE, b.y * TILE, TILE, rosterEntry(b.victim)?.color ?? 0, t);

  // collect drawables and depth-sort by y
  const others = interpolated(serverNow);
  type D = { y: number; draw: () => void };
  const list: D[] = [];
  for (const p of others.values()) {
    const r = rosterEntry(p.id); if (!r) continue;
    list.push({ y: p.y, draw: () => {
      if (p.visual === 'scan') { g.fillStyle = 'rgba(111,227,255,.25)'; g.beginPath(); g.ellipse(p.x * TILE, p.y * TILE, TILE * 0.6, TILE * 0.22, 0, 0, Math.PI * 2); g.fill(); g.strokeStyle = `rgba(111,227,255,${0.5 + Math.sin(t * 8) * 0.4})`; g.lineWidth = 2; const sy = p.y * TILE - TILE * (0.2 + ((t * 0.8) % 1) * 0.8); g.beginPath(); g.moveTo(p.x * TILE - TILE * 0.45, sy); g.lineTo(p.x * TILE + TILE * 0.45, sy); g.stroke(); }
      drawPet(g, r.pet, p.x * TILE - p.facing * TILE * 0.55, p.y * TILE + 2, TILE, t, p.ghost);
      drawPod(g, p.x * TILE, p.y * TILE, TILE, r, { facing: p.facing, moving: p.moving, walkPhase: p.walk, ghost: p.ghost, t });
      if (p.visual === 'lever') { g.fillStyle = 'rgba(120,200,255,.5)'; for (let i = 0; i < 5; i++) { const ph = (t + i / 5) % 1; g.beginPath(); g.arc(p.x * TILE + Math.sin(i * 3 + t) * 20, p.y * TILE - ph * TILE * 1.6, 3, 0, Math.PI * 2); g.fill(); } }
      nameTag(g, r.name, p.x * TILE, p.y * TILE - TILE * 1.25, game.role === 'mimic' && game.mimics.includes(p.id));
    } });
  }
  const meR = rosterEntry(store.sessionId ?? '');
  if (meR && !snap.you.inVent) {
    const moving = predict.pending.slice(-2).some((p) => p.dx !== 0 || p.dy !== 0) && game.phase === 'playing';
    const lastDx = [...predict.pending].reverse().find((p) => p.dx !== 0)?.dx ?? 1;
    list.push({ y: me.y, draw: () => {
      drawPet(g, meR.pet, me.x * TILE - Math.sign(lastDx) * TILE * 0.55, me.y * TILE + 2, TILE, t, !snap.you.alive);
      drawPod(g, me.x * TILE, me.y * TILE, TILE, meR, { facing: lastDx < 0 ? -1 : 1, moving, walkPhase: predict.walk, ghost: !snap.you.alive, t });
      nameTag(g, meR.name, me.x * TILE, me.y * TILE - TILE * 1.25, game.role === 'mimic');
    } });
  }
  list.sort((a, b) => a.y - b.y).forEach((d) => d.draw());

  // doors (drawn after characters so a closed door reads as solid)
  snap.closedDoors.forEach((id) => {
    const d = map.doors.find((x) => x.id === id)!;
    g.fillStyle = '#7a8790'; g.fillRect(d.rect.x * TILE, d.rect.y * TILE, d.rect.w * TILE, d.rect.h * TILE);
    g.fillStyle = '#ffc857';
    for (let i = 0; i < Math.max(d.rect.w, d.rect.h) * 3; i++) {
      if (d.rect.w > d.rect.h) g.fillRect(d.rect.x * TILE + i * 16, d.rect.y * TILE + TILE / 2 - 3, 8, 6);
      else g.fillRect(d.rect.x * TILE + TILE / 2 - 3, d.rect.y * TILE + i * 16, 6, 8);
    }
  });
  g.drawImage(walls, 0, 0);

  // fog of war: visibility polygon carved out of darkness (ghosts see everything)
  if (snap.you.alive) {
    const vision = visionRadius();
    const closed = closedState(map, snap);
    const N = 240;
    const pts: Point[] = [];
    for (let i = 0; i < N; i++) {
      const a = (i / N) * Math.PI * 2;
      const d = castRay(grid, me.x, me.y, a, vision, closed);
      pts.push({ x: me.x + Math.cos(a) * (d + 0.35), y: me.y + Math.sin(a) * (d + 0.35) });
    }
    g.save();
    g.beginPath();
    g.rect(camX - 10, camY - 10, W + 20, H + 20);
    pts.forEach((p, i) => (i ? g.lineTo(p.x * TILE, p.y * TILE) : g.moveTo(p.x * TILE, p.y * TILE)));
    g.closePath();
    g.fillStyle = 'rgba(3,7,11,0.93)';
    g.fill('evenodd');
    g.restore();
    const grad = g.createRadialGradient(me.x * TILE, me.y * TILE, vision * TILE * 0.55, me.x * TILE, me.y * TILE, vision * TILE);
    grad.addColorStop(0, 'rgba(3,7,11,0)'); grad.addColorStop(1, 'rgba(3,7,11,0.9)');
    g.fillStyle = grad;
    g.fillRect(camX, camY, W, H);
  }
  g.restore();
  void TILE_FLOOR;
}

export function visionRadius(): number {
  const g = store.game!; const snap = latestSnap()!;
  if (!snap.you.alive) return Infinity;
  if (g.role === 'mimic') return 5.5 * g.settings.mimicVision;
  const v = 5.5 * g.settings.crewVision;
  return snap.sabotage?.kind === 'lights' ? Math.max(1.4, v * 0.25) : v;
}

function nameTag(g: CanvasRenderingContext2D, name: string, x: number, y: number, red: boolean): void {
  g.font = 'bold 15px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; g.textAlign = 'center';
  g.lineWidth = 4; g.strokeStyle = 'rgba(0,0,0,.8)'; g.strokeText(name, x, y);
  g.fillStyle = red ? '#ff4f6d' : '#ffffff'; g.fillText(name, x, y);
}

export function nearStation(id: string, range = INTERACT_RANGE): boolean {
  const g = store.game; if (!g) return false;
  const p = stationPoint(mapCache(g.map).map, id);
  return Math.hypot(p.x - predict.x, p.y - predict.y) <= range;
}

/** Draws a camera's view into a sub-rectangle (used by the Monitors console). */
export function drawCameraFeed(g: CanvasRenderingContext2D, cam: Point, players: PlayerView[], bodies: Snapshot['bodies'], w: number, h: number, scale: number): void {
  const game = store.game!; const { floor, walls } = mapCache(game.map);
  const t = performance.now() / 1000;
  g.save();
  g.beginPath(); g.rect(0, 0, w, h); g.clip();
  g.scale(scale, scale);
  g.translate(-(cam.x * TILE - w / scale / 2), -(cam.y * TILE - h / scale / 2));
  g.drawImage(floor, 0, 0);
  for (const b of bodies) drawBody(g, b.x * TILE, b.y * TILE, TILE, rosterEntry(b.victim)?.color ?? 0, t);
  for (const p of [...players].sort((a, b) => a.y - b.y)) { const r = rosterEntry(p.id); if (r) drawPod(g, p.x * TILE, p.y * TILE, TILE, r, { facing: p.facing, moving: p.moving, walkPhase: t * 4 }); }
  g.drawImage(walls, 0, 0);
  g.restore();
}
