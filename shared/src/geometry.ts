import type { MapDef, Point, Rect } from './map.js';
import { PLAYER_RADIUS } from './constants.js';

export const TILE_WALL = 0;
export const TILE_FLOOR = 1;
export const TILE_PROP = 2; // blocks movement, not sight

export interface Grid { w: number; h: number; cells: Uint8Array; doorAt: Int16Array; doorIds: string[] }

export function buildGrid(map: MapDef): Grid {
  const cells = new Uint8Array(map.width * map.height);
  const doorAt = new Int16Array(map.width * map.height).fill(-1);
  const fill = (rc: Rect, v: number) => {
    for (let y = rc.y; y < rc.y + rc.h; y++) for (let x = rc.x; x < rc.x + rc.w; x++) {
      if (x < 0 || y < 0 || x >= map.width || y >= map.height) throw new Error(`rect out of bounds on ${map.id}`);
      cells[y * map.width + x] = v;
    }
  };
  for (const room of map.rooms) fill(room.rect, TILE_FLOOR);
  for (const p of map.passages) fill(p, TILE_FLOOR);
  for (const s of map.solids) fill(s, TILE_PROP);
  map.doors.forEach((d, i) => {
    for (let y = d.rect.y; y < d.rect.y + d.rect.h; y++) for (let x = d.rect.x; x < d.rect.x + d.rect.w; x++) doorAt[y * map.width + x] = i;
  });
  return { w: map.width, h: map.height, cells, doorAt, doorIds: map.doors.map((d) => d.id) };
}

/** closedDoors: bitset by door index (true = closed). */
export type DoorState = boolean[];

function blocksMove(g: Grid, tx: number, ty: number, closed: DoorState): boolean {
  if (tx < 0 || ty < 0 || tx >= g.w || ty >= g.h) return true;
  const i = ty * g.w + tx;
  if (g.cells[i] !== TILE_FLOOR) return true;
  const d = g.doorAt[i]!;
  return d >= 0 && closed[d] === true;
}

function blocksSight(g: Grid, tx: number, ty: number, closed: DoorState): boolean {
  if (tx < 0 || ty < 0 || tx >= g.w || ty >= g.h) return true;
  const i = ty * g.w + tx;
  if (g.cells[i] === TILE_WALL) return true;
  const d = g.doorAt[i]!;
  return d >= 0 && closed[d] === true;
}

/** Tiles a circle overlaps, as a list of [tx, ty]. */
function overlappedTiles(x: number, y: number, rad: number): Array<[number, number]> {
  const out: Array<[number, number]> = [];
  for (let ty = Math.floor(y - rad); ty <= Math.floor(y + rad); ty++)
    for (let tx = Math.floor(x - rad); tx <= Math.floor(x + rad); tx++) {
      const cx = Math.max(tx, Math.min(x, tx + 1));
      const cy = Math.max(ty, Math.min(y, ty + 1));
      const dx = x - cx, dy = y - cy;
      if (dx * dx + dy * dy < rad * rad) out.push([tx, ty]);
    }
  return out;
}

function collides(g: Grid, x: number, y: number, closed: DoorState, ignore: Set<number>): boolean {
  for (const [tx, ty] of overlappedTiles(x, y, PLAYER_RADIUS)) {
    if (ignore.has(ty * g.w + tx)) continue;
    if (blocksMove(g, tx, ty, closed)) return true;
  }
  return false;
}

/**
 * Deterministic movement with wall sliding. Tiles the player already overlaps are ignored, so a door
 * closing on someone never traps them: they can always walk out of it, but never further into a wall.
 * Identical code runs on the client (prediction) and server (authority).
 */
export function moveWithCollision(g: Grid, pos: Point, dx: number, dy: number, closed: DoorState, noclip: boolean): Point {
  if (noclip) {
    return { x: clamp(pos.x + dx, 0.5, g.w - 0.5), y: clamp(pos.y + dy, 0.5, g.h - 0.5) };
  }
  const ignore = new Set<number>();
  for (const [tx, ty] of overlappedTiles(pos.x, pos.y, PLAYER_RADIUS)) if (blocksMove(g, tx, ty, closed)) ignore.add(ty * g.w + tx);
  const steps = Math.max(1, Math.ceil(Math.max(Math.abs(dx), Math.abs(dy)) / 0.1));
  let x = pos.x, y = pos.y;
  const sx = dx / steps, sy = dy / steps;
  for (let i = 0; i < steps; i++) {
    x = slideAxis(g, x, y, sx, true, closed, ignore);
    y = slideAxis(g, x, y, sy, false, closed, ignore);
  }
  return { x, y };
}

function slideAxis(g: Grid, x: number, y: number, d: number, horizontal: boolean, closed: DoorState, ignore: Set<number>): number {
  if (d === 0) return horizontal ? x : y;
  const base = horizontal ? x : y;
  let lo = 0, hi = 1;
  const test = (f: number) => (horizontal ? collides(g, base + d * f, y, closed, ignore) : collides(g, x, base + d * f, closed, ignore));
  if (!test(1)) return base + d;
  for (let k = 0; k < 6; k++) {
    const mid = (lo + hi) / 2;
    if (test(mid)) hi = mid; else lo = mid;
  }
  return base + d * lo;
}

const clamp = (v: number, a: number, b: number) => Math.max(a, Math.min(b, v));

/** Distance a ray travels before hitting a sight-blocking tile (Amanatides–Woo DDA). */
export function castRay(g: Grid, ox: number, oy: number, angle: number, maxDist: number, closed: DoorState): number {
  const dx = Math.cos(angle), dy = Math.sin(angle);
  let tx = Math.floor(ox), ty = Math.floor(oy);
  const stepX = dx > 0 ? 1 : -1, stepY = dy > 0 ? 1 : -1;
  const tDeltaX = dx === 0 ? Infinity : Math.abs(1 / dx);
  const tDeltaY = dy === 0 ? Infinity : Math.abs(1 / dy);
  let tMaxX = dx === 0 ? Infinity : (dx > 0 ? tx + 1 - ox : ox - tx) * tDeltaX;
  let tMaxY = dy === 0 ? Infinity : (dy > 0 ? ty + 1 - oy : oy - ty) * tDeltaY;
  let t = 0;
  while (t < maxDist) {
    if (tMaxX < tMaxY) { t = tMaxX; tMaxX += tDeltaX; tx += stepX; } else { t = tMaxY; tMaxY += tDeltaY; ty += stepY; }
    if (t >= maxDist) return maxDist;
    if (blocksSight(g, tx, ty, closed)) return t;
  }
  return maxDist;
}

/** True when b is within `range` of a and nothing opaque lies between them. */
export function canSee(g: Grid, a: Point, b: Point, range: number, closed: DoorState): boolean {
  const dx = b.x - a.x, dy = b.y - a.y;
  const dist = Math.hypot(dx, dy);
  if (dist > range) return false;
  if (dist < 1e-6) return true;
  return castRay(g, a.x, a.y, Math.atan2(dy, dx), dist, closed) >= dist - 1e-6;
}

export function dist(a: Point, b: Point): number { return Math.hypot(a.x - b.x, a.y - b.y); }

export function roomAt(map: MapDef, p: Point): string | null {
  for (const room of map.rooms) {
    const rc = room.rect;
    if (p.x >= rc.x && p.x < rc.x + rc.w && p.y >= rc.y && p.y < rc.y + rc.h) return room.id;
  }
  return null;
}

/** Normalise an input vector to length ≤ 1, rejecting NaN/Infinity. */
export function sanitizeInput(dx: number, dy: number): { dx: number; dy: number } {
  if (!Number.isFinite(dx) || !Number.isFinite(dy)) return { dx: 0, dy: 0 };
  const len = Math.hypot(dx, dy);
  if (len > 1) return { dx: dx / len, dy: dy / len };
  return { dx, dy };
}
