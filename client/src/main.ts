import { TICK_MS, type ServerMsg } from '@driftwatch/shared';
import { Net } from './net.js';
import { apply, latestSnap, store } from './store.js';
import { session } from './session.js';
import { clock } from './clock.js';
import { drawWorld, predict, reconcile, stepLocal } from './render/world.js';
import { accountModal, lobbyScreen, menuScreen, nameScreen, type Screen } from './ui/screens.js';
import { gameScreen } from './ui/game.js';
import { h, toast } from './ui/dom.js';
import { setAlarm, setMusic, sfx, unlockAudio } from './audio/sfx.js';

// ------------------------------------------------------------------ fixed 16:9 stage, scaled to fit
const stage = document.getElementById('stage')!;
const fit = () => { const s = Math.min(window.innerWidth / 1280, window.innerHeight / 720); stage.style.transform = `scale(${s})`; };
window.addEventListener('resize', fit); fit();

const ui = document.getElementById('ui')!;
const overlay = document.getElementById('overlay')!;
const banner = document.getElementById('netbanner')!;
const canvas = document.getElementById('world') as HTMLCanvasElement;
const ctx = canvas.getContext('2d')!;

const net = new Net(() => session.token);
let screen: (Screen & { kind: string }) | null = null;
let game: ReturnType<typeof gameScreen> | null = null;

net.onStatus = (s) => {
  banner.hidden = s === 'open' || !session.token;
  banner.replaceChildren(s === 'replaced'
    ? h('div', { style: 'text-align:center' }, 'Driftwatch is open in another tab.', h('br'), h('button.btn', { style: 'margin-top:14px', onclick: () => net.reconnectNow() }, 'Use this tab'))
    : s === 'closed' ? h('div', null, 'Session expired.') : h('div', { style: 'text-align:center' }, h('div.spinner'), 'Reconnecting…'));
  if (s === 'closed') { session.clear(); route(); }
};

// ------------------------------------------------------------------ sound + side effects keyed off server messages
let prevDoors = 0, prevSabotage: string | null = null;
net.on((m: ServerMsg) => {
  clock.offset = net.offset;
  apply(m);
  switch (m.t) {
    case 'error': toast(m.message); if (m.code === 'UNAUTHORIZED') { session.clear(); route(); } break;
    case 'lobby.left': if (m.reason !== 'left') toast(m.reason === 'banned' ? 'You were banned from that lobby.' : m.reason === 'kicked' ? 'You were removed from the lobby.' : 'The lobby closed.'); break;
    case 'snap': {
      reconcile(m);
      if (m.closedDoors.length > prevDoors) sfx.door();
      prevDoors = m.closedDoors.length;
      const crit = m.sabotage?.endsAt ? m.sabotage.kind : null;
      setAlarm(!!crit && store.game?.phase === 'playing');
      prevSabotage = m.sabotage?.kind ?? null;
      break;
    }
    case 'event': if (m.kind === 'fixed') sfx.fixed(); else if (m.kind === 'vent') sfx.vent(); break;
    case 'task.result': if (m.ok) { const t = latestSnap()?.tasks?.find((x) => x.id === m.taskId); (t && t.stage + 1 >= t.stages.length ? sfx.taskDone : sfx.taskStep)(); } else if (m.reason) { sfx.taskFail(); toast(m.reason); } break;
    case 'phase': if (m.phase !== 'playing') setAlarm(false); if (m.phase === 'reveal' || m.phase === 'meeting') predict.ready = false; break;
    case 'game.start': predict.ready = false; predict.pending = []; break;
  }
  route();
});
void prevSabotage;

// ------------------------------------------------------------------ routing: exactly one screen, chosen only from server state
function route(): void {
  const kind = !session.token ? 'name' : !store.sessionId ? 'boot' : store.game ? 'game' : store.lobby ? 'lobby' : 'menu';
  if (screen?.kind === kind) return;
  screen?.destroy?.(); screen?.el.remove(); screen = null; game = null;
  setMusic(kind === 'menu' || kind === 'lobby' || kind === 'name');
  if (kind === 'name') screen = { kind, ...nameScreen(() => { net.connect(); route(); }) };
  else if (kind === 'boot') screen = { kind, el: h('div.fullscreen', null, h('div.spinner'), h('div.muted', null, 'Connecting to the station…')), update() {} };
  else if (kind === 'menu') screen = { kind, ...menuScreen(net, () => { const m = accountModal(() => m.remove()); overlay.append(m); }) };
  else if (kind === 'lobby') screen = { kind, ...lobbyScreen(net) };
  else { game = gameScreen(net); screen = { kind, ...game }; }
  ui.append(screen.el);
  screen.update();
}

// ------------------------------------------------------------------ input: keyboard (WASD/arrows) or hold the mouse to walk toward the pointer
const keys = new Set<string>();
let mouse: { x: number; y: number } | null = null;
window.addEventListener('keydown', (e) => {
  unlockAudio();
  if ((e.target as HTMLElement).tagName === 'INPUT') return;
  keys.add(e.key.toLowerCase());
  game?.key(e);
});
window.addEventListener('keyup', (e) => keys.delete(e.key.toLowerCase()));
window.addEventListener('blur', () => { keys.clear(); mouse = null; });
window.addEventListener('pointerdown', () => unlockAudio(), { capture: true });
canvas.addEventListener('pointerdown', (e) => { mouse = stagePoint(e); canvas.setPointerCapture(e.pointerId); });
canvas.addEventListener('pointermove', (e) => { if (mouse) mouse = stagePoint(e); });
canvas.addEventListener('pointerup', () => { mouse = null; });
function stagePoint(e: PointerEvent) { const r = canvas.getBoundingClientRect(); return { x: ((e.clientX - r.left) / r.width) * 1280, y: ((e.clientY - r.top) / r.height) * 720 }; }

function inputVector(): { dx: number; dy: number } {
  if (!game || game.panelOpen()) return { dx: 0, dy: 0 };
  let dx = 0, dy = 0;
  if (keys.has('w') || keys.has('arrowup')) dy -= 1;
  if (keys.has('s') || keys.has('arrowdown')) dy += 1;
  if (keys.has('a') || keys.has('arrowleft')) dx -= 1;
  if (keys.has('d') || keys.has('arrowright')) dx += 1;
  if (!dx && !dy && mouse) { const vx = mouse.x - 640, vy = mouse.y - 360 + 30; const len = Math.hypot(vx, vy); if (len > 24) { dx = vx / len; dy = vy / len; } }
  return { dx, dy };
}

let stepAlt = false, lastStep = 0;
setInterval(() => {
  const g = store.game; const snap = latestSnap();
  if (!g || !snap || !game) return;
  const { dx, dy } = inputVector();
  stepLocal(dx, dy, (m) => net.send(m));
  if ((dx || dy) && g.phase === 'playing' && !snap.you.inVent && performance.now() - lastStep > 300) {
    lastStep = performance.now(); stepAlt = !stepAlt;
    if (snap.you.alive) sfx.step(stepAlt); else sfx.ghostStep();
  }
}, TICK_MS);

// ------------------------------------------------------------------ frame loop
function frame(): void {
  if (store.game && latestSnap()) drawWorld(ctx, clock.now(), game?.highlights() ?? { stations: [], ducts: [] });
  else { ctx.fillStyle = '#04080c'; ctx.fillRect(0, 0, 1280, 720); }
  screen?.update();
  requestAnimationFrame(frame);
}

if (session.token) net.connect();
route();
requestAnimationFrame(frame);
