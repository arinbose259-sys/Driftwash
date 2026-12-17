import type { MinigameId } from '@driftwatch/shared';
import { sfx } from '../audio/sfx.js';

export interface MgApi {
  /** Report success. The client waits out any remaining server minimum before sending. */
  complete(): void;
}
type Mount = (root: HTMLElement, api: MgApi) => () => void;

const el = <K extends keyof HTMLElementTagNameMap>(tag: K, css = '', html = ''): HTMLElementTagNameMap[K] => {
  const e = document.createElement(tag); if (css) e.style.cssText = css; if (html) e.innerHTML = html; return e;
};
const shuffle = <T,>(a: T[]): T[] => { const b = [...a]; for (let i = b.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [b[i], b[j]] = [b[j]!, b[i]!]; } return b; };

function canvasMg(root: HTMLElement, w: number, h: number): { c: HTMLCanvasElement; g: CanvasRenderingContext2D; pos(e: PointerEvent): { x: number; y: number } } {
  const c = el('canvas', `width:${w}px;height:${h}px;border-radius:14px;background:#0a161f;touch-action:none`);
  c.width = w; c.height = h; root.append(c);
  const g = c.getContext('2d')!;
  const pos = (e: PointerEvent) => { const r = c.getBoundingClientRect(); return { x: ((e.clientX - r.left) / r.width) * w, y: ((e.clientY - r.top) / r.height) * h }; };
  return { c, g, pos };
}

function loop(fn: (t: number) => void): () => void {
  let raf = 0; const f = (t: number) => { fn(t); raf = requestAnimationFrame(f); }; raf = requestAnimationFrame(f);
  return () => cancelAnimationFrame(raf);
}

// ------------------------------------------------------------------ swipe: slide the badge at an even speed
const swipe: Mount = (root, api) => {
  const note = el('div', '', 'Drag the badge through the reader in one smooth motion.'); note.className = 'note';
  const { c, g, pos } = canvasMg(root, 560, 260);
  root.append(note);
  let x = 40, dragging = false, start = 0, done = false, msg = '';
  const stop = loop(() => {
    g.clearRect(0, 0, 560, 260);
    g.fillStyle = '#1d3340'; g.fillRect(20, 120, 520, 60); g.fillStyle = '#0a161f'; g.fillRect(20, 146, 520, 8);
    g.fillStyle = done ? '#7ff0c5' : msg ? '#ff5d5d' : '#4fd1c5'; g.font = 'bold 22px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; g.textAlign = 'center';
    g.fillText(done ? 'ACCEPTED' : msg || 'READY', 280, 70);
    g.fillStyle = '#e9e1cf'; g.fillRect(x - 50, 100, 100, 66); g.fillStyle = '#3f6fd8'; g.fillRect(x - 40, 110, 30, 36); g.fillStyle = '#6b7a8c'; g.fillRect(x, 114, 40, 6); g.fillRect(x, 126, 30, 6);
  });
  c.onpointerdown = (e) => { if (done) return; const p = pos(e); if (Math.abs(p.x - x) < 55) { dragging = true; start = performance.now(); msg = ''; c.setPointerCapture(e.pointerId); } };
  c.onpointermove = (e) => { if (dragging) x = Math.max(40, Math.min(520, pos(e).x)); };
  c.onpointerup = () => {
    if (!dragging) return; dragging = false;
    const dt = performance.now() - start;
    if (x < 510) msg = 'INCOMPLETE SWIPE'; else if (dt < 500) msg = 'TOO FAST'; else if (dt > 1500) msg = 'TOO SLOW'; else { done = true; sfx.taskStep(); api.complete(); return; }
    sfx.taskFail(); x = 40;
  };
  return stop;
};

// ------------------------------------------------------------------ wires: connect matching colours
const wires: Mount = (root, api) => {
  const cols = ['#ef6f5e', '#f4b63f', '#3f6fd8', '#8a6cf0'];
  const right = shuffle([0, 1, 2, 3]);
  const { c, g, pos } = canvasMg(root, 520, 380);
  const done: (number | null)[] = [null, null, null, null];
  let drag: { from: number; x: number; y: number } | null = null;
  const L = (i: number) => ({ x: 50, y: 70 + i * 80 }), R = (i: number) => ({ x: 470, y: 70 + i * 80 });
  const stop = loop(() => {
    g.clearRect(0, 0, 520, 380);
    g.lineCap = 'round';
    done.forEach((ri, li) => { if (ri === null) return; g.strokeStyle = cols[li]!; g.lineWidth = 12; g.beginPath(); g.moveTo(L(li).x, L(li).y); g.lineTo(R(ri).x, R(ri).y); g.stroke(); });
    if (drag) { g.strokeStyle = cols[drag.from]!; g.lineWidth = 12; g.beginPath(); g.moveTo(L(drag.from).x, L(drag.from).y); g.lineTo(drag.x, drag.y); g.stroke(); }
    for (let i = 0; i < 4; i++) { for (const [p, ci] of [[L(i), i], [R(i), right[i]!]] as const) { g.fillStyle = cols[ci]!; g.fillRect(p.x - 26, p.y - 16, 52, 32); g.strokeStyle = '#0006'; g.lineWidth = 2; g.strokeRect(p.x - 26, p.y - 16, 52, 32); } }
  });
  c.onpointerdown = (e) => { const p = pos(e); for (let i = 0; i < 4; i++) if (done[i] === null && Math.hypot(p.x - L(i).x, p.y - L(i).y) < 34) { drag = { from: i, ...p }; c.setPointerCapture(e.pointerId); } };
  c.onpointermove = (e) => { if (drag) Object.assign(drag, pos(e)); };
  c.onpointerup = (e) => {
    if (!drag) return; const p = pos(e);
    for (let i = 0; i < 4; i++) if (Math.hypot(p.x - R(i).x, p.y - R(i).y) < 34 && right[i] === drag.from) { done[drag.from] = i; sfx.taskStep(); }
    drag = null;
    if (done.every((d) => d !== null)) api.complete();
  };
  return stop;
};

// ------------------------------------------------------------------ dials: turn three dials to their marks
const dials: Mount = (root, api) => {
  const { c, g, pos } = canvasMg(root, 540, 260);
  const target = [0, 1, 2].map(() => Math.random() * Math.PI * 2);
  const ang = target.map((t) => t + Math.PI * (0.6 + Math.random() * 0.8));
  const locked = [false, false, false];
  let drag = -1, lastA = 0;
  const cx = (i: number) => 100 + i * 170;
  const stop = loop(() => {
    g.clearRect(0, 0, 540, 260);
    for (let i = 0; i < 3; i++) {
      g.fillStyle = '#1d3340'; g.beginPath(); g.arc(cx(i), 130, 70, 0, Math.PI * 2); g.fill();
      g.strokeStyle = '#ffc857'; g.lineWidth = 6; g.beginPath(); g.arc(cx(i), 130, 76, target[i]! - 0.12, target[i]! + 0.12); g.stroke();
      g.strokeStyle = locked[i] ? '#7ff0c5' : '#e7f3f5'; g.lineWidth = 8; g.lineCap = 'round';
      g.beginPath(); g.moveTo(cx(i), 130); g.lineTo(cx(i) + Math.cos(ang[i]!) * 58, 130 + Math.sin(ang[i]!) * 58); g.stroke();
    }
  });
  const angleAt = (i: number, p: { x: number; y: number }) => Math.atan2(p.y - 130, p.x - cx(i));
  c.onpointerdown = (e) => { const p = pos(e); for (let i = 0; i < 3; i++) if (!locked[i] && Math.hypot(p.x - cx(i), p.y - 130) < 75) { drag = i; lastA = angleAt(i, p); c.setPointerCapture(e.pointerId); } };
  c.onpointermove = (e) => { if (drag < 0) return; const a = angleAt(drag, pos(e)); let d = a - lastA; if (d > Math.PI) d -= Math.PI * 2; if (d < -Math.PI) d += Math.PI * 2; ang[drag]! += d; ang[drag] = ang[drag]! + 0; lastA = a; };
  c.onpointerup = () => {
    if (drag < 0) return;
    let diff = Math.abs(((ang[drag]! - target[drag]!) % (Math.PI * 2) + Math.PI * 3) % (Math.PI * 2) - Math.PI);
    if (diff < 0.12) { locked[drag] = true; ang[drag] = target[drag]!; sfx.taskStep(); diff = 0; }
    drag = -1;
    if (locked.every(Boolean)) api.complete();
  };
  return stop;
};

// ------------------------------------------------------------------ antenna: match the waveform
const antenna: Mount = (root, api) => {
  const { c, g } = canvasMg(root, 560, 240);
  const target = 0.15 + Math.random() * 0.7;
  const slider = el('input'); slider.type = 'range'; slider.min = '0'; slider.max = '1000'; slider.value = String(Math.round((target > 0.5 ? 0.05 : 0.95) * 1000)); slider.style.width = '520px';
  root.append(slider);
  let held = 0, done = false, last = performance.now();
  const stop = loop((now) => {
    const v = Number(slider.value) / 1000;
    const ok = Math.abs(v - target) < 0.025;
    held = ok ? held + (now - last) : 0; last = now;
    if (held > 900 && !done) { done = true; slider.disabled = true; sfx.taskStep(); api.complete(); }
    g.clearRect(0, 0, 560, 240);
    for (const [f, col, w] of [[target, '#ffc857', 3], [v, ok ? '#7ff0c5' : '#4fd1c5', 5]] as const) {
      g.strokeStyle = col; g.lineWidth = w; g.beginPath();
      for (let x = 0; x <= 560; x += 4) { const y = 120 + Math.sin(x * (0.01 + f * 0.05) + now / 300) * 60; x ? g.lineTo(x, y) : g.moveTo(x, y); }
      g.stroke();
    }
  });
  return stop;
};

// ------------------------------------------------------------------ sort: tap samples in ascending order
const sort: Mount = (root, api) => {
  const grid = el('div', 'display:grid;grid-template-columns:repeat(4,90px);gap:14px');
  const order = shuffle([1, 2, 3, 4, 5, 6, 7, 8]);
  let next = 1;
  for (const n of order) {
    const b = el('button', 'height:90px;border-radius:16px;font-size:30px;font-weight:900;background:#1d3340;color:#e7f3f5;border:3px solid #2c5b6b', String(n));
    b.onclick = () => {
      if (n === next) { b.style.background = '#2b8f88'; b.disabled = true; next++; sfx.taskStep(); if (next > 8) api.complete(); }
      else { sfx.taskFail(); next = 1; grid.querySelectorAll('button').forEach((x) => { (x as HTMLButtonElement).disabled = false; (x as HTMLButtonElement).style.background = '#1d3340'; }); }
    };
    grid.append(b);
  }
  root.append(el('div', '', '<span class="note">Tap the samples from 1 to 8.</span>'), grid);
  return () => undefined;
};

// ------------------------------------------------------------------ purge: flick debris into the drain
const purge: Mount = (root, api) => {
  const { c, g, pos } = canvasMg(root, 520, 360);
  const bits = Array.from({ length: 7 }, () => ({ x: 80 + Math.random() * 360, y: 60 + Math.random() * 180, vx: 0, vy: 0, gone: false, r: 14 + Math.random() * 10 }));
  let drag: (typeof bits)[number] | null = null, prev = { x: 0, y: 0 };
  const stop = loop(() => {
    g.clearRect(0, 0, 520, 360);
    g.fillStyle = '#112530'; g.beginPath(); g.arc(260, 190, 170, 0, Math.PI * 2); g.fill();
    g.fillStyle = '#05090d'; g.fillRect(200, 330, 120, 30);
    for (const b of bits) {
      if (b.gone) continue;
      if (b !== drag) { b.x += b.vx; b.y += b.vy; b.vx *= 0.95; b.vy = b.vy * 0.95 + 0.15; }
      if (b.y > 330 && b.x > 200 && b.x < 320) { b.gone = true; sfx.taskStep(); if (bits.every((x) => x.gone)) api.complete(); continue; }
      b.x = Math.max(b.r, Math.min(520 - b.r, b.x)); if (b.y > 340 - b.r && !(b.x > 200 && b.x < 320)) { b.y = 340 - b.r; b.vy *= -0.4; }
      g.fillStyle = '#6a8f4a'; g.beginPath(); g.arc(b.x, b.y, b.r, 0, Math.PI * 2); g.fill();
    }
  });
  c.onpointerdown = (e) => { const p = pos(e); drag = bits.find((b) => !b.gone && Math.hypot(b.x - p.x, b.y - p.y) < b.r + 8) ?? null; prev = p; if (drag) c.setPointerCapture(e.pointerId); };
  c.onpointermove = (e) => { if (!drag) return; const p = pos(e); drag.vx = p.x - prev.x; drag.vy = p.y - prev.y; drag.x = p.x; drag.y = p.y; prev = p; };
  c.onpointerup = () => { drag = null; };
  root.append(el('div', '', '<span class="note">Drag every clump into the drain.</span>'));
  return stop;
};

// ------------------------------------------------------------------ pressure: release in the green band
const pressure: Mount = (root, api) => {
  const { c, g } = canvasMg(root, 260, 300);
  const btn = el('button', '', 'HOLD TO BLEED'); btn.className = 'btn primary';
  root.append(btn);
  let level = 0, holding = false, done = false, last = performance.now();
  const lo = 0.62, hi = 0.74;
  const stop = loop((now) => {
    const dt = (now - last) / 1000; last = now;
    if (!done) level = holding ? Math.min(1, level + dt * 0.45) : Math.max(0, level - dt * 0.6);
    g.clearRect(0, 0, 260, 300);
    g.fillStyle = '#1d3340'; g.fillRect(100, 20, 60, 260);
    g.fillStyle = 'rgba(127,240,197,.35)'; g.fillRect(100, 20 + 260 * (1 - hi), 60, 260 * (hi - lo));
    g.fillStyle = done ? '#7ff0c5' : level > hi ? '#ff5d5d' : '#4fd1c5'; g.fillRect(104, 20 + 260 * (1 - level), 52, 260 * level);
  });
  btn.onpointerdown = () => { holding = true; };
  btn.onpointerup = btn.onpointerleave = () => {
    if (!holding) return; holding = false;
    if (level >= lo && level <= hi && !done) { done = true; btn.disabled = true; sfx.taskStep(); api.complete(); } else if (level > 0.05) { sfx.taskFail(); level = 0; }
  };
  return stop;
};

// ------------------------------------------------------------------ timed holds / progress tasks
function timed(label: string, verb: string, ms: number, hold: boolean): Mount {
  return (root, api) => {
    const bar = el('div', 'width:480px;height:34px;border-radius:17px;background:#0a161f;border:3px solid #2c5b6b;overflow:hidden');
    const fill = el('div', 'height:100%;width:0;background:linear-gradient(90deg,#3fbfae,#7ff0c5)'); bar.append(fill);
    const btn = el('button', '', verb); btn.className = 'btn primary';
    root.append(el('div', '', `<span class="note">${label}</span>`), bar, btn);
    let p = 0, active = false, done = false, last = performance.now();
    const stop = loop((now) => {
      const dt = now - last; last = now;
      if (active && !done) { p = Math.min(1, p + dt / ms); if (p >= 1) { done = true; btn.disabled = true; btn.textContent = 'DONE'; api.complete(); } }
      fill.style.width = `${p * 100}%`;
    });
    if (hold) { btn.onpointerdown = () => { active = true; }; btn.onpointerup = btn.onpointerleave = () => { active = false; }; }
    else btn.onclick = () => { active = true; btn.disabled = true; };
    return stop;
  };
}

// ------------------------------------------------------------------ lever: pull and keep it down
const lever: Mount = (root, api) => timed('Pull the flush lever and hold it down.', 'HOLD LEVER', 2600, true)(root, api);
const scan: Mount = (root, api) => {
  const off = timed('Stand still on the scanner pad.', 'BEGIN SCAN', 9600, false)(root, api);
  return off;
};

export const MINIGAMES: Record<MinigameId, { title: string; mount: Mount }> = {
  swipe: { title: 'Swipe Badge', mount: swipe },
  wires: { title: 'Reroute Power', mount: wires },
  dials: { title: 'Calibrate Dials', mount: dials },
  antenna: { title: 'Align Antenna', mount: antenna },
  sort: { title: 'Sort Samples', mount: sort },
  purge: { title: 'Purge Filter', mount: purge },
  pressure: { title: 'Bleed Valve', mount: pressure },
  lever: { title: 'Flush', mount: lever },
  scan: { title: 'Bio Scan', mount: scan },
  fuel_fetch: { title: 'Fill Fuel Can', mount: timed('Hold to fill the can.', 'HOLD TO FILL', 2600, true) },
  fuel_pour: { title: 'Pour Fuel', mount: timed('Hold to pour into the intake.', 'HOLD TO POUR', 2600, true) },
  download: { title: 'Download Data', mount: timed('Copy the data to your tablet.', 'DOWNLOAD', 7600, false) },
  upload: { title: 'Upload Data', mount: timed('Send the data to the surface.', 'UPLOAD', 7600, false) },
};
