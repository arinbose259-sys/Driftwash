import { COLORS, type Hat, type Pet } from '@driftwatch/shared';

export interface Look { color: number; hat: Hat; pet: Pet }

/**
 * Draws a Driftwatch "pod": a round body with two eyes that look the way it faces, a stalk with a
 * glowing bulb, and two stubby feet that alternate while walking. Origin = the pod's feet centre.
 * `s` is pixels per tile.
 */
export function drawPod(g: CanvasRenderingContext2D, x: number, y: number, s: number, look: Look, o: { facing?: 1 | -1; walkPhase?: number; moving?: boolean; ghost?: boolean; alpha?: number; t?: number } = {}): void {
  const col = COLORS[look.color] ?? COLORS[0];
  const facing = o.facing ?? 1;
  const r = s * 0.36;
  const bob = o.moving ? Math.abs(Math.sin((o.walkPhase ?? 0) * Math.PI)) * s * 0.05 : 0;
  g.save();
  g.translate(x, y);
  g.globalAlpha = (o.alpha ?? 1) * (o.ghost ? 0.55 : 1);
  const cy = -r - s * 0.08 - bob;

  if (!o.ghost) {
    // shadow
    g.fillStyle = 'rgba(0,0,0,.28)';
    g.beginPath(); g.ellipse(0, 0, r * 0.9, r * 0.28, 0, 0, Math.PI * 2); g.fill();
    // feet
    const step = o.moving ? Math.sin((o.walkPhase ?? 0) * Math.PI * 2) * s * 0.07 : 0;
    g.fillStyle = col.shade;
    for (const [fx, off] of [[-0.42, step], [0.42, -step]] as const) {
      g.beginPath(); g.ellipse(fx * r + off * facing, -s * 0.04, r * 0.32, r * 0.2, 0, 0, Math.PI * 2); g.fill();
    }
  } else {
    // ghosts trail a wisp instead of feet
    const t = o.t ?? 0;
    g.fillStyle = col.body;
    g.beginPath();
    g.moveTo(-r * 0.7, cy + r * 0.4);
    g.quadraticCurveTo(-r * 0.3 + Math.sin(t * 4) * r * 0.2, cy + r * 1.6, r * 0.1, cy + r * 1.9);
    g.quadraticCurveTo(r * 0.3, cy + r * 1.2, r * 0.7, cy + r * 0.4);
    g.fill();
  }

  // stalk + bulb (drawn behind the hat)
  const stalkTop = cy - r * 1.55;
  g.strokeStyle = col.shade; g.lineWidth = Math.max(1.5, s * 0.04); g.lineCap = 'round';
  g.beginPath(); g.moveTo(-facing * r * 0.1, cy - r * 0.9); g.quadraticCurveTo(-facing * r * 0.45, cy - r * 1.3, -facing * r * 0.25, stalkTop); g.stroke();
  const glow = g.createRadialGradient(-facing * r * 0.25, stalkTop, 0, -facing * r * 0.25, stalkTop, r * 0.5);
  glow.addColorStop(0, 'rgba(255,220,120,.9)'); glow.addColorStop(1, 'rgba(255,220,120,0)');
  g.fillStyle = glow; g.beginPath(); g.arc(-facing * r * 0.25, stalkTop, r * 0.5, 0, Math.PI * 2); g.fill();
  g.fillStyle = '#ffe28a'; g.beginPath(); g.arc(-facing * r * 0.25, stalkTop, r * 0.17, 0, Math.PI * 2); g.fill();

  // body: radial shading for a soft, round look
  const grad = g.createRadialGradient(-r * 0.35, cy - r * 0.4, r * 0.15, 0, cy, r * 1.05);
  grad.addColorStop(0, lighten(col.body, 0.25)); grad.addColorStop(0.7, col.body); grad.addColorStop(1, col.shade);
  g.fillStyle = grad;
  g.beginPath(); g.arc(0, cy, r, 0, Math.PI * 2); g.fill();
  g.strokeStyle = 'rgba(8,16,24,.85)'; g.lineWidth = Math.max(1.5, s * 0.035); g.stroke();
  // belly band
  g.fillStyle = 'rgba(255,255,255,.12)';
  g.beginPath(); g.ellipse(0, cy + r * 0.45, r * 0.62, r * 0.24, 0, 0, Math.PI * 2); g.fill();

  // eyes look toward facing
  const ex = facing * r * 0.18;
  for (const side of [-1, 1]) {
    const px = ex + side * r * 0.32, py = cy - r * 0.12;
    g.fillStyle = '#fbfdff'; g.beginPath(); g.ellipse(px, py, r * 0.2, r * 0.25, 0, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#0d1b26'; g.beginPath(); g.arc(px + facing * r * 0.07, py + r * 0.03, r * 0.1, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#fff'; g.beginPath(); g.arc(px + facing * r * 0.1, py - r * 0.04, r * 0.035, 0, Math.PI * 2); g.fill();
  }

  drawHat(g, look.hat, 0, cy - r * 0.82, r, facing);
  g.restore();
}

function drawHat(g: CanvasRenderingContext2D, hat: Hat, x: number, y: number, r: number, facing: number): void {
  g.save(); g.translate(x, y); g.lineWidth = Math.max(1, r * 0.08); g.strokeStyle = '#0b1520';
  switch (hat) {
    case 'beanie':
      g.fillStyle = '#d9534f'; g.beginPath(); g.arc(0, r * 0.15, r * 0.6, Math.PI, 0); g.fill(); g.stroke();
      g.fillStyle = '#f5f5f5'; g.fillRect(-r * 0.62, r * 0.08, r * 1.24, r * 0.2);
      g.beginPath(); g.arc(0, -r * 0.48, r * 0.14, 0, Math.PI * 2); g.fill(); break;
    case 'tophat':
      g.fillStyle = '#1d1f26'; g.fillRect(-r * 0.62, r * 0.05, r * 1.24, r * 0.16); g.fillRect(-r * 0.38, -r * 0.75, r * 0.76, r * 0.82);
      g.fillStyle = '#7e2d40'; g.fillRect(-r * 0.38, -r * 0.12, r * 0.76, r * 0.14); break;
    case 'crown':
      g.fillStyle = '#ffcc33'; g.beginPath(); g.moveTo(-r * 0.5, r * 0.15); g.lineTo(-r * 0.5, -r * 0.35); g.lineTo(-r * 0.25, -r * 0.08); g.lineTo(0, -r * 0.45);
      g.lineTo(r * 0.25, -r * 0.08); g.lineTo(r * 0.5, -r * 0.35); g.lineTo(r * 0.5, r * 0.15); g.closePath(); g.fill(); g.stroke(); break;
    case 'propeller':
      g.fillStyle = '#3b7dd8'; g.beginPath(); g.arc(0, r * 0.15, r * 0.55, Math.PI, 0); g.fill(); g.stroke();
      g.fillStyle = '#ffd43b'; g.fillRect(-r * 0.05, -r * 0.55, r * 0.1, r * 0.2);
      g.fillStyle = '#e8590c'; g.beginPath(); g.ellipse(0, -r * 0.56, r * 0.55, r * 0.09, 0, 0, Math.PI * 2); g.fill(); break;
    case 'flower':
      for (let i = 0; i < 5; i++) { const a = (i / 5) * Math.PI * 2; g.fillStyle = '#ff8fc7'; g.beginPath(); g.arc(facing * r * 0.3 + Math.cos(a) * r * 0.16, Math.sin(a) * r * 0.16, r * 0.13, 0, Math.PI * 2); g.fill(); }
      g.fillStyle = '#ffd43b'; g.beginPath(); g.arc(facing * r * 0.3, 0, r * 0.1, 0, Math.PI * 2); g.fill(); break;
    case 'headphones':
      g.strokeStyle = '#2a2d35'; g.lineWidth = r * 0.12; g.beginPath(); g.arc(0, r * 0.6, r * 0.72, Math.PI * 1.1, Math.PI * 1.9); g.stroke();
      g.fillStyle = '#e03131'; for (const sx of [-1, 1]) { g.beginPath(); g.ellipse(sx * r * 0.74, r * 0.62, r * 0.14, r * 0.24, 0, 0, Math.PI * 2); g.fill(); } break;
    case 'chef':
      g.fillStyle = '#f8f9fa'; g.fillRect(-r * 0.4, -r * 0.1, r * 0.8, r * 0.28);
      for (const [cx, cy, rr] of [[-0.25, -0.25, 0.28], [0.25, -0.25, 0.28], [0, -0.45, 0.3]] as const) { g.beginPath(); g.arc(cx * r, cy * r, rr * r, 0, Math.PI * 2); g.fill(); } break;
    case 'antlers':
      g.strokeStyle = '#8b5e34'; g.lineWidth = r * 0.1;
      for (const sx of [-1, 1]) { g.beginPath(); g.moveTo(sx * r * 0.3, r * 0.15); g.lineTo(sx * r * 0.5, -r * 0.45); g.moveTo(sx * r * 0.42, -r * 0.2); g.lineTo(sx * r * 0.7, -r * 0.3); g.stroke(); } break;
    default: break;
  }
  g.restore();
}

/** Small companion that trails behind its owner. Origin = ground point. */
export function drawPet(g: CanvasRenderingContext2D, pet: Pet, x: number, y: number, s: number, t: number, ghost = false): void {
  if (pet === 'none') return;
  g.save(); g.translate(x, y); g.globalAlpha = ghost ? 0.45 : 1;
  const r = s * 0.14;
  if (pet === 'drone') {
    const h = -s * 0.5 + Math.sin(t * 5) * s * 0.05;
    g.fillStyle = 'rgba(0,0,0,.2)'; g.beginPath(); g.ellipse(0, 0, r, r * 0.3, 0, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#c9d6df'; g.beginPath(); g.arc(0, h, r, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#4fd1c5'; g.beginPath(); g.arc(0, h, r * 0.45, 0, Math.PI * 2); g.fill();
    g.strokeStyle = '#8899a6'; g.lineWidth = 2; g.beginPath(); g.moveTo(-r * 1.6, h - r); g.lineTo(r * 1.6, h - r); g.stroke();
  } else if (pet === 'jelly') {
    const h = -s * 0.42 + Math.sin(t * 3) * s * 0.06;
    g.fillStyle = 'rgba(255,150,220,.8)'; g.beginPath(); g.arc(0, h, r, Math.PI, 0); g.fill();
    g.strokeStyle = 'rgba(255,150,220,.7)'; g.lineWidth = 2;
    for (let i = -1; i <= 1; i++) { g.beginPath(); g.moveTo(i * r * 0.5, h); g.quadraticCurveTo(i * r * 0.5 + Math.sin(t * 6 + i) * 3, h + r, i * r * 0.5, h + r * 1.6); g.stroke(); }
  } else {
    g.fillStyle = '#e8590c'; g.beginPath(); g.ellipse(0, -r * 0.7, r * 1.1, r * 0.7, 0, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#fff'; for (const sx of [-1, 1]) { g.beginPath(); g.arc(sx * r * 0.35, -r * 1.45, r * 0.22, 0, Math.PI * 2); g.fill(); }
    g.strokeStyle = '#e8590c'; g.lineWidth = 2; for (const sx of [-1, 1]) { g.beginPath(); g.arc(sx * r * 1.25, -r * 0.9, r * 0.35, 0, Math.PI * 1.3); g.stroke(); }
  }
  g.restore();
}

/** A downed pod: tipped over with X eyes and rising bubbles. Origin = ground centre. */
export function drawBody(g: CanvasRenderingContext2D, x: number, y: number, s: number, color: number, t: number): void {
  const col = COLORS[color] ?? COLORS[0];
  const r = s * 0.36;
  g.save(); g.translate(x, y);
  g.fillStyle = 'rgba(0,0,0,.3)'; g.beginPath(); g.ellipse(0, 0, r * 1.3, r * 0.4, 0, 0, Math.PI * 2); g.fill();
  g.fillStyle = col.body; g.strokeStyle = 'rgba(8,16,24,.85)'; g.lineWidth = Math.max(1.5, s * 0.035);
  g.beginPath(); g.ellipse(0, -r * 0.45, r * 1.15, r * 0.62, 0.12, 0, Math.PI * 2); g.fill(); g.stroke();
  g.strokeStyle = '#0d1b26'; g.lineWidth = Math.max(1.5, s * 0.04);
  for (const ex of [-0.38, 0.22]) {
    const cx = ex * r, cy = -r * 0.55, d = r * 0.12;
    g.beginPath(); g.moveTo(cx - d, cy - d); g.lineTo(cx + d, cy + d); g.moveTo(cx + d, cy - d); g.lineTo(cx - d, cy + d); g.stroke();
  }
  g.fillStyle = 'rgba(180,230,255,.55)';
  for (let i = 0; i < 3; i++) {
    const ph = (t * 0.6 + i / 3) % 1;
    g.beginPath(); g.arc(Math.sin((t + i) * 2) * r * 0.4, -r - ph * s * 0.9, r * 0.08 * (1 - ph * 0.5), 0, Math.PI * 2); g.fill();
  }
  g.restore();
}

/** Renders a portrait into a small canvas element (used in lobby rows, meeting cards and chat). */
export function portrait(look: Look, size = 48, ghost = false): HTMLCanvasElement {
  const c = document.createElement('canvas');
  const dpr = window.devicePixelRatio || 1;
  c.width = size * dpr; c.height = size * dpr;
  c.style.width = `${size}px`; c.style.height = `${size}px`;
  const g = c.getContext('2d')!;
  g.scale(dpr, dpr);
  drawPod(g, size / 2, size * 0.98, size * 0.95, look, { ghost });
  return c;
}

function lighten(hex: string, amt: number): string {
  const n = parseInt(hex.slice(1), 16);
  const f = (v: number) => Math.round(v + (255 - v) * amt);
  return `rgb(${f(n >> 16)},${f((n >> 8) & 255)},${f(n & 255)})`;
}
