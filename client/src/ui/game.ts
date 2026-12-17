import {
  COLORS, INTERACT_RANGE, KILL_DISTANCES, LIGHT_SWITCH_COUNT, REPORT_RANGE, stationPoint,
  type MapDef, type SabotageKind,
} from '@driftwatch/shared';
import { h, iconBtn, fmtTime } from './dom.js';
import { portrait, drawPod } from '../render/character.js';
import { latestSnap, rosterEntry, store } from '../store.js';
import { mapCache, nearStation, predict, drawCameraFeed, TILE } from '../render/world.js';
import { MINIGAMES } from '../minigames/index.js';
import { sfx } from '../audio/sfx.js';
import { clock } from '../clock.js';
import type { Net } from '../net.js';
import { chatPanel, type Screen } from './screens.js';

const EMERGENCY_RANGE = 2.6;
const ROLE_NAME = { crew: 'Crew', mimic: 'Mimic' } as const;
const REASONS: Record<string, string> = {
  tasks: 'The crew finished every task.', votes: 'Every Mimic was ejected.', kills: 'The Mimics outnumbered the crew.',
  sabotage: 'The station failed before the crew could fix it.', mimics_left: 'The Mimics abandoned the station.', crew_left: 'Too many crew abandoned the station.',
};

export type Target =
  | { kind: 'task'; taskId: string; station: string } | { kind: 'fix'; station: string } | { kind: 'emergency' }
  | { kind: 'console'; console: 'monitors' | 'ops'; station: string };

/** Everything the Use button could do right now, nearest first. Mirrors the server's checks; the server still decides. */
export function useTarget(): Target | null {
  const g = store.game; const snap = latestSnap();
  if (!g || !snap || g.phase !== 'playing' || snap.you.inVent) return null;
  const { map } = mapCache(g.map);
  const me = { x: predict.x, y: predict.y };
  const cands: Array<{ d: number; t: Target }> = [];
  const add = (station: string, t: Target, range = INTERACT_RANGE) => { const p = stationPoint(map, station); const d = Math.hypot(p.x - me.x, p.y - me.y); if (d <= range) cands.push({ d, t }); };
  if (g.role === 'crew' && snap.tasks) for (const t of snap.tasks) if (!t.done) add(t.stages[t.stage]!.station, { kind: 'task', taskId: t.id, station: t.stages[t.stage]!.station });
  if (snap.you.alive) {
    const s = snap.sabotage;
    if (s) {
      const sab = map.sabotage;
      const st = s.kind === 'lights' ? [sab.lights] : s.kind === 'comms' ? [sab.comms] : s.kind === 'reactor' ? sab.reactor : sab.hull.filter((_, i) => !s.hullDone?.[i]);
      for (const id of st) add(id, { kind: 'fix', station: id });
    }
    const de = Math.hypot(map.emergency.x - me.x, map.emergency.y - me.y);
    if (de <= EMERGENCY_RANGE) cands.push({ d: de, t: { kind: 'emergency' } });
    add(map.monitors, { kind: 'console', console: 'monitors', station: map.monitors });
    add(map.ops, { kind: 'console', console: 'ops', station: map.ops }, 2.4);
  }
  cands.sort((a, b) => a.d - b.d);
  return cands[0]?.t ?? null;
}

function nearestBody(): string | null {
  const snap = latestSnap(); if (!snap || !snap.you.alive) return null;
  let best: string | null = null, bd = REPORT_RANGE;
  for (const b of snap.bodies) { const d = Math.hypot(b.x - predict.x, b.y - predict.y); if (d <= bd) { bd = d; best = b.id; } }
  return best;
}
function nearestVictim(): string | null {
  const g = store.game!; const snap = latestSnap()!;
  let best: string | null = null, bd: number = KILL_DISTANCES[g.settings.killDistance];
  for (const p of snap.players) { if (p.ghost || g.mimics.includes(p.id)) continue; const d = Math.hypot(p.x - predict.x, p.y - predict.y); if (d <= bd) { bd = d; best = p.id; } }
  return best;
}
function nearestDuct(): string | null {
  const g = store.game!; const { map } = mapCache(g.map);
  return map.ducts.find((d) => Math.hypot(d.x + 0.5 - predict.x, d.y + 0.5 - predict.y) <= INTERACT_RANGE)?.id ?? null;
}

// ======================================================================= the in-game screen
export function gameScreen(net: Net): Screen & { key(e: KeyboardEvent): void; panelOpen(): boolean; highlights(): { stations: string[]; ducts: string[] } } {
  const el = h('div', { style: 'position:absolute;inset:0;pointer-events:none' });
  const hudTasks = h('div.hud-tasks.panel', { style: 'pointer-events:auto' });
  const actions = h('div.hud-actions', { style: 'pointer-events:auto' });
  const top = h('div.hud-top', { style: 'pointer-events:auto' });
  const alarm = h('div.alarm');
  const redpulse = h('div.redpulse');
  const hint = h('div.rolehint');
  const layer = h('div', { style: 'position:absolute;inset:0;pointer-events:none' });
  el.append(redpulse, hudTasks, actions, top, alarm, hint, layer);
  let sheet: { el: HTMLElement; kind: string; update?(): void; destroy?(): void } | null = null;
  let fullscreen: { el: HTMLElement; kind: string; update?(): void; destroy?(): void } | null = null;

  const useBtn = iconBtn('use', 'use', 'USE', 'E', () => doUse());
  const reportBtn = iconBtn('report', 'report', 'REPORT', 'R', () => { const b = nearestBody(); if (b) net.send({ t: 'report', body: b }); });
  const killBtn = iconBtn('kill', 'kill', 'KILL', 'Q', () => { const v = nearestVictim(); if (v) net.send({ t: 'kill', target: v }); });
  const sabBtn = iconBtn('sabotage', 'sabotage', 'SABOTAGE', 'F', () => openSheet('sabotage'));
  const ventBtn = iconBtn('vent', 'vent', 'DUCT', 'V', () => { const s = latestSnap(); if (s?.you.inVent) net.send({ t: 'vent.exit' }); else if (nearestDuct()) net.send({ t: 'vent.enter' }); });
  const mapBtn = h('button.btn.small', { onclick: () => openSheet('map') }, 'Map (Tab)');
  top.append(mapBtn);

  function doUse(): void {
    const t = useTarget(); if (!t) return;
    sfx.click();
    if (t.kind === 'task') net.send({ t: 'task.open', taskId: t.taskId });
    else if (t.kind === 'fix') net.send({ t: 'fix.open', station: t.station });
    else if (t.kind === 'emergency') net.send({ t: 'emergency' });
    else { net.send({ t: 'console.open', kind: t.console }); }
  }

  function closeSheet(): void {
    if (!sheet) return;
    const k = sheet.kind;
    sheet.destroy?.(); sheet.el.remove(); sheet = null;
    if (k === 'task') net.send({ t: 'task.close' });
    if (k === 'fix') net.send({ t: 'fix.close' });
    if (k === 'monitors' || k === 'ops') net.send({ t: 'console.close' });
  }
  function mountSheet(kind: string, content: HTMLElement, extra: { update?(): void; destroy?(): void } = {}): void {
    if (sheet) { sheet.destroy?.(); sheet.el.remove(); }
    const back = h('div.sheet-back', { style: 'pointer-events:auto' }, h('div.sheet.panel', null, h('button.close', { onclick: () => { sfx.click(); closeSheet(); } }, '✕'), content));
    layer.append(back);
    sheet = { el: back, kind, ...extra };
  }
  function openSheet(kind: 'map' | 'sabotage'): void {
    const g = store.game; if (!g || g.phase !== 'playing') return;
    if (sheet?.kind === kind) { closeSheet(); return; }
    if (sheet && sheet.kind !== 'map' && sheet.kind !== 'sabotage') return;
    if (kind === 'sabotage' && g.role !== 'mimic') return;
    const m = minimap(kind, net);
    mountSheet(kind, m.el, m);
  }

  // ---------------------------------------------------------------- panels driven by server state
  function syncPanels(): void {
    const g = store.game!; const snap = latestSnap();
    if (g.task && sheet?.kind !== 'task') {
      const mg = MINIGAMES[g.task.minigame];
      const def = mapCache(g.map).map.tasks.find((t) => t.id === g.task!.taskId)!;
      const minMs = def.stages[g.task.stage]!.minMs;
      const startedAt = g.task.startedAt, taskId = g.task.taskId;
      const box = h('div.mg', null, h('h3', null, mg.title));
      let sent = false, timer = 0;
      const stop = mg.mount(box, {
        complete: () => {
          if (sent) return; sent = true;
          const wait = Math.max(0, startedAt + minMs + 60 - clock.now());
          timer = window.setTimeout(() => net.send({ t: 'task.complete', taskId }), wait);
        },
      });
      mountSheet('task', box, { destroy: () => { stop(); clearTimeout(timer); } });
    } else if (!g.task && sheet?.kind === 'task') { sheet.destroy?.(); sheet.el.remove(); sheet = null; }

    if (g.fix && sheet?.kind !== 'fix') { const f = fixPanel(g.fix.kind, g.fix.station, g.fix.code, net); mountSheet('fix', f.el, f); }
    else if (!g.fix && sheet?.kind === 'fix') { sheet.destroy?.(); sheet.el.remove(); sheet = null; }

    const con = snap?.you.console ?? null;
    if (con && sheet?.kind !== con) { const c = con === 'monitors' ? monitorsPanel() : minimap('ops', net); mountSheet(con, c.el, c); }
    else if (!con && (sheet?.kind === 'monitors' || sheet?.kind === 'ops')) { sheet.destroy?.(); sheet.el.remove(); sheet = null; }

    if (sheet && (sheet.kind === 'map' || sheet.kind === 'sabotage') && g.phase !== 'playing') closeSheet();
  }

  // ---------------------------------------------------------------- full-screen sequences
  function syncFullscreen(): void {
    const g = store.game!;
    let want: string | null = null;
    if (g.gameover) want = 'gameover';
    else if (g.phase === 'reveal') want = 'reveal';
    else if (g.phase === 'meeting' && g.meeting) want = 'meeting';
    else if (g.phase === 'ejection' && g.ejection) want = 'ejection';
    else if (g.killedBy && performance.now() - g.killedAt < 1800) want = 'killed';
    if (fullscreen?.kind === want) { fullscreen.update?.(); return; }
    if (fullscreen) { fullscreen.destroy?.(); fullscreen.el.remove(); fullscreen = null; }
    if (!want) return;
    const view = want === 'reveal' ? revealView() : want === 'meeting' ? meetingView(net) : want === 'ejection' ? ejectionView() : want === 'killed' ? killedView() : gameoverView();
    view.el.style.pointerEvents = 'auto';
    el.append(view.el);
    fullscreen = { kind: want, ...view };
  }

  let lastTaskSig = '';
  return {
    el,
    panelOpen: () => sheet !== null || (fullscreen !== null && fullscreen.kind !== 'killed'),
    highlights() {
      const t = useTarget(); const g = store.game;
      return { stations: t && 'station' in t ? [t.station] : [], ducts: g?.role === 'mimic' && latestSnap()?.you.alive ? [nearestDuct()].filter((x): x is string => !!x) : [] };
    },
    key(e: KeyboardEvent) {
      const g = store.game; if (!g) return;
      const k = e.key.toLowerCase();
      if (k === 'escape') { closeSheet(); return; }
      if (fullscreen && fullscreen.kind !== 'killed') return;
      if (k === 'tab') { e.preventDefault(); openSheet('map'); }
      else if (sheet && sheet.kind !== 'map' && sheet.kind !== 'sabotage') return;
      else if (k === 'e' || k === ' ') { if (!useBtn.disabled) doUse(); }
      else if (k === 'r') { if (!reportBtn.disabled) reportBtn.click(); }
      else if (k === 'q') { if (!killBtn.disabled) killBtn.click(); }
      else if (k === 'f') { if (!sabBtn.disabled) sabBtn.click(); }
      else if (k === 'v') { if (!ventBtn.disabled) ventBtn.click(); }
    },
    update() {
      const g = store.game; const snap = latestSnap(); if (!g) return;
      syncFullscreen();
      if (!snap) return;
      syncPanels();
      sheet?.update?.();
      const now = clock.now();
      const playing = g.phase === 'playing';
      // action buttons
      const btns = g.role === 'mimic' && snap.you.alive ? [sabBtn, ventBtn, useBtn, killBtn, reportBtn] : g.role === 'mimic' ? [sabBtn, useBtn] : snap.you.alive ? [useBtn, reportBtn] : [useBtn];
      if (actions.childElementCount !== btns.length || btns.some((b, i) => actions.children[i] !== b)) actions.replaceChildren(...btns);
      useBtn.disabled = !playing || !useTarget();
      reportBtn.disabled = !playing || !snap.you.alive || snap.you.inVent !== null || !nearestBody();
      if (g.role === 'mimic') {
        const cd = snap.you.killReadyAt - now;
        killBtn.disabled = !playing || cd > 0 || !!snap.you.inVent || !nearestVictim();
        setCd(killBtn, playing && cd > 0 ? fmtTime(cd) : null);
        const scd = snap.you.sabotageReadyAt - now;
        sabBtn.disabled = !playing;
        setCd(sabBtn, playing && scd > 0 && !snap.sabotage ? fmtTime(scd) : null);
        ventBtn.disabled = !playing || !snap.you.alive || (!snap.you.inVent && !nearestDuct());
        ventBtn.querySelector('span')!.textContent = snap.you.inVent ? 'EXIT' : 'DUCT';
      }
      // task list
      const tasksSig = JSON.stringify([snap.tasks, snap.taskBar, snap.sabotage?.kind, g.role, snap.you.alive]);
      if (tasksSig !== lastTaskSig) {
        lastTaskSig = tasksSig;
        const { map } = mapCache(g.map);
        const roomName = (id: string) => map.rooms.find((r) => r.id === id)?.name ?? '';
        const bar = snap.taskBar === null ? null : h('div', null, h('div.muted', { style: 'font-size:12px;margin-bottom:3px' }, 'TOTAL TASKS COMPLETED'), h('div.taskbar', null, h('div', { style: `width:${(snap.taskBar * 100).toFixed(2)}%` })));
        const header = g.role === 'mimic' ? h('div', { style: 'color:var(--mimic);font-weight:800' }, 'Sabotage and eliminate the crew.', h('br'), h('span.muted', { style: 'font-weight:400' }, 'Fake tasks:')) : !snap.you.alive ? h('div.muted', null, 'You are a ghost. Finish your tasks to help the crew.') : null;
        const alert = snap.sabotage ? h('div.alert', null, sabotageLabel(snap.sabotage.kind)) : null;
        const list = snap.tasks === null ? h('div.alert', null, 'Comms are down — task list unavailable.')
          : h('div.tasklist', null, ...snap.tasks.map((t) => {
            const st = t.stages[Math.min(t.stage, t.stages.length - 1)]!;
            const row = h('div.t', null, `${roomName(st.room)}: ${t.name}${t.stages.length > 1 ? ` (${t.stage}/${t.stages.length})` : ''}`);
            if (t.done) row.classList.add('done'); else if (t.stage > 0) row.classList.add('partial');
            return row;
          }));
        hudTasks.replaceChildren(...([bar, header, alert, list].filter((x) => x !== null) as HTMLElement[]));
      }
      // alarm
      const crit = snap.sabotage && snap.sabotage.endsAt ? snap.sabotage : null;
      alarm.textContent = crit ? `${crit.kind === 'reactor' ? 'CORE MELTDOWN' : 'HULL BREACH'} IN ${fmtTime(crit.endsAt! - now)}` : '';
      alarm.style.display = crit && playing ? '' : 'none';
      redpulse.style.display = crit && playing ? '' : 'none';
      hint.textContent = !snap.you.alive ? 'Ghost — walk through walls, finish tasks, chat with other ghosts' : snap.you.inVent ? 'In a duct — click an arrow on the map to move, V to exit' : '';
    },
    destroy() { closeSheet(); fullscreen?.destroy?.(); },
  };
}

function setCd(b: HTMLButtonElement, text: string | null): void {
  let cd = b.querySelector('.cd');
  if (!text) { cd?.remove(); return; }
  if (!cd) { cd = h('div.cd'); b.append(cd); }
  if (cd.textContent !== text) cd.textContent = text;
}

const sabotageLabel = (k: SabotageKind) => ({ lights: 'Fix the lights (Generator panel)!', comms: 'Restore comms!', reactor: 'Seal the core — two crew needed!', hull: 'Patch the hull — enter both keypads!' }[k]);

// ======================================================================= map / sabotage / ops minimap
function minimap(kind: 'map' | 'sabotage' | 'ops', net: Net): { el: HTMLElement; update(): void } {
  const g = store.game!; const { map } = mapCache(g.map);
  const S = Math.min(1080 / map.width, 560 / map.height);
  const c = h('canvas', { width: Math.round(map.width * S), height: Math.round(map.height * S) });
  const ctx = c.getContext('2d')!;
  const wrap = h('div', { style: 'position:relative' }, c);
  const title = h('h3', { style: 'margin-bottom:8px;color:var(--teal)' }, kind === 'sabotage' ? 'Sabotage' : kind === 'ops' ? 'Ops Map — live crew locations' : map.name);
  const overlay = h('div', { style: 'position:absolute;inset:0;pointer-events:none' });
  wrap.append(overlay);
  const btns: Array<{ b: HTMLButtonElement; ready: () => number; active?: () => boolean }> = [];
  if (kind === 'sabotage') {
    const sab = map.sabotage;
    const sp = (id: string) => stationPoint(map, id);
    const add = (label: string, at: { x: number; y: number }, send: () => void, ready: () => number) => {
      const b = h('button.btn.small.danger', { style: `position:absolute;left:${at.x * S - 40}px;top:${at.y * S - 16}px;pointer-events:auto;width:80px`, onclick: () => { send(); } }, label);
      overlay.append(b); btns.push({ b, ready });
    };
    const global = () => latestSnap()!.you.sabotageReadyAt;
    add('Lights', sp(sab.lights), () => net.send({ t: 'sabotage', kind: 'lights' }), global);
    add('Comms', sp(sab.comms), () => net.send({ t: 'sabotage', kind: 'comms' }), global);
    add('Core', sp(sab.reactor[0]), () => net.send({ t: 'sabotage', kind: 'reactor' }), global);
    add('Hull', sp(sab.hull[0]), () => net.send({ t: 'sabotage', kind: 'hull' }), global);
    for (const r of map.rooms.filter((x) => x.hasDoors)) add('Doors', { x: r.rect.x + r.rect.w / 2, y: r.rect.y + r.rect.h / 2 + 1.2 }, () => net.send({ t: 'sabotage.door', room: r.id }), () => latestSnap()!.you.doorReadyAt[r.id] ?? 0);
  }
  const draw = () => {
    const snap = latestSnap(); if (!snap) return;
    ctx.fillStyle = '#071017'; ctx.fillRect(0, 0, c.width, c.height);
    const { grid } = mapCache(g.map);
    for (let y = 0; y < grid.h; y++) for (let x = 0; x < grid.w; x++) if (grid.cells[y * grid.w + x]) { ctx.fillStyle = '#20404f'; ctx.fillRect(x * S, y * S, S + 0.5, S + 0.5); }
    ctx.font = `bold ${Math.round(S * 0.9)}px "Trebuchet MS", Verdana, sans-serif`; ctx.textAlign = 'center';
    for (const r of map.rooms) { ctx.fillStyle = '#9fc4cf'; ctx.fillText(r.name, (r.rect.x + r.rect.w / 2) * S, (r.rect.y + 1.4) * S); }
    for (const id of snap.closedDoors) { const d = map.doors.find((x) => x.id === id)!; ctx.fillStyle = '#ffc857'; ctx.fillRect(d.rect.x * S, d.rect.y * S, d.rect.w * S, d.rect.h * S); }
    if (kind === 'map' && g.role === 'crew' && snap.tasks) for (const t of snap.tasks) if (!t.done) { const p = stationPoint(map, t.stages[t.stage]!.station); ctx.fillStyle = '#ffc857'; ctx.beginPath(); ctx.arc(p.x * S, p.y * S, S * 0.45, 0, Math.PI * 2); ctx.fill(); }
    if (snap.sabotage) {
      const sab = map.sabotage; const s = snap.sabotage;
      const ids = s.kind === 'lights' ? [sab.lights] : s.kind === 'comms' ? [sab.comms] : s.kind === 'reactor' ? sab.reactor : sab.hull;
      for (const id of ids) { const p = stationPoint(map, id); ctx.fillStyle = Math.floor(performance.now() / 400) % 2 ? '#ff4f6d' : '#7a1a2a'; ctx.beginPath(); ctx.arc(p.x * S, p.y * S, S * 0.7, 0, Math.PI * 2); ctx.fill(); }
    }
    if (kind === 'ops') {
      if (snap.opsCounts === null || snap.opsCounts === undefined) { ctx.fillStyle = '#ff5d5d'; ctx.font = 'bold 30px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; ctx.fillText('COMMS DOWN', c.width / 2, c.height / 2); }
      else for (const r of map.rooms) {
        const n = snap.opsCounts[r.id] ?? 0;
        for (let i = 0; i < n; i++) { ctx.fillStyle = '#e7f3f5'; ctx.beginPath(); ctx.arc((r.rect.x + r.rect.w / 2 + (i - (n - 1) / 2) * 1.1) * S, (r.rect.y + r.rect.h / 2) * S, S * 0.42, 0, Math.PI * 2); ctx.fill(); }
      }
    }
    // duct travel arrows
    if (snap.you.inVent) {
      const cur = map.ducts.find((d) => d.id === snap.you.inVent)!;
      overlay.querySelectorAll('.ductgo').forEach((x) => x.remove());
      for (const l of cur.links) { const d = map.ducts.find((x) => x.id === l)!; const b = h('button.btn.small.ductgo', { style: `position:absolute;left:${(d.x + 0.5) * S - 18}px;top:${(d.y + 0.5) * S - 16}px;pointer-events:auto`, onclick: () => net.send({ t: 'vent.move', to: l }) }, '➜'); overlay.append(b); }
    }
    const me = rosterEntry(store.sessionId ?? '');
    if (me && kind !== 'ops') { ctx.fillStyle = COLORS[me.color]!.body; ctx.strokeStyle = '#fff'; ctx.lineWidth = 2; ctx.beginPath(); ctx.arc(predict.x * S, predict.y * S, S * 0.6, 0, Math.PI * 2); ctx.fill(); ctx.stroke(); }
    const now = clock.now();
    for (const { b, ready } of btns) { const left = ready() - now; const blocked = left > 0 || (!!snap.sabotage && !b.textContent!.startsWith('Doors')); b.disabled = blocked; b.title = left > 0 ? `${fmtTime(left)}s` : ''; }
  };
  return { el: h('div', null, title, wrap), update: draw };
}

// ======================================================================= monitors
function monitorsPanel(): { el: HTMLElement; update(): void } {
  const g = store.game!; const { map } = mapCache(g.map);
  const W = 480, H = 270;
  const feeds = map.cameras.map((cam) => {
    const c = h('canvas', { width: W, height: H, style: 'border-radius:10px;border:3px solid #2c5b6b;background:#000' });
    return { cam, c, ctx: c.getContext('2d')! };
  });
  const el = h('div', null, h('h3', { style: 'color:var(--teal);margin-bottom:8px' }, 'Monitors'), h('div', { style: 'display:grid;grid-template-columns:1fr 1fr;gap:10px' },
    ...feeds.map((f) => h('div', { style: 'position:relative' }, f.c, h('div', { style: 'position:absolute;left:10px;top:6px;font-weight:800;text-shadow:0 1px 3px #000' }, f.cam.label)))));
  return {
    el,
    update() {
      const snap = latestSnap(); if (!snap) return;
      for (const f of feeds) {
        if (!snap.monitorFeeds) {
          // static while comms are down
          const img = f.ctx.createImageData(W / 4, H / 4);
          for (let i = 0; i < img.data.length; i += 4) { const v = Math.random() * 255; img.data[i] = img.data[i + 1] = img.data[i + 2] = v; img.data[i + 3] = 255; }
          f.ctx.putImageData(img, 0, 0); f.ctx.drawImage(f.c, 0, 0, W / 4, H / 4, 0, 0, W, H);
          continue;
        }
        const feed = snap.monitorFeeds[f.cam.id] ?? { players: [], bodies: [] };
        drawCameraFeed(f.ctx, f.cam, feed.players, feed.bodies, W, H, 0.55);
        f.ctx.fillStyle = 'rgba(80,255,200,.05)'; for (let y = (performance.now() / 20) % 4; y < H; y += 4) f.ctx.fillRect(0, y, W, 1);
      }
    },
  };
}

// ======================================================================= sabotage fixes
function fixPanel(kind: SabotageKind, station: string, code: string | undefined, net: Net): { el: HTMLElement; update(): void; destroy(): void } {
  const box = h('div.mg');
  let update = () => {};
  let destroy = () => {};
  if (kind === 'lights') {
    const row = h('div', { style: 'display:flex;gap:22px' });
    const sw = Array.from({ length: LIGHT_SWITCH_COUNT }, (_, i) => { const b = h('button', { style: 'width:64px;height:130px;border-radius:14px;border:3px solid #2c5b6b;font-size:28px;font-weight:900;color:#fff', onclick: () => { sfx.click(); net.send({ t: 'fix.lightSwitch', index: i }); } }); row.append(b); return b; });
    box.append(h('h3', null, 'Light Panel'), h('div.note', null, 'Flip every switch up.'), row);
    update = () => { const s = latestSnap()?.sabotage?.lightSwitches; if (!s) return; s.forEach((up, i) => { sw[i]!.style.background = up ? '#2b8f88' : '#5a1a22'; sw[i]!.textContent = up ? '▲' : '▼'; }); };
  } else if (kind === 'comms') {
    const target = 0.15 + Math.random() * 0.7;
    const slider = h('input', { type: 'range', min: 0, max: 1000, value: String(Math.round((target > 0.5 ? 0.05 : 0.95) * 1000)), style: 'width:500px' });
    const read = h('div', { style: 'font-size:34px;font-weight:900;font-family:monospace' });
    let held = 0, sent = false, last = performance.now();
    box.append(h('h3', null, 'Comms Tuner'), h('div.note', null, `Tune to ${(88 + target * 20).toFixed(1)} MHz and hold.`), read, slider);
    update = () => {
      const now = performance.now(); const v = Number(slider.value) / 1000;
      read.textContent = `${(88 + v * 20).toFixed(1)} MHz`;
      const ok = Math.abs(v - target) < 0.02; read.style.color = ok ? '#7ff0c5' : '#e7f3f5';
      held = ok ? held + (now - last) : 0; last = now;
      if (held > 1300 && !sent) { sent = true; net.send({ t: 'fix.comms' }); }
    };
  } else if (kind === 'reactor') {
    const map = mapCache(store.game!.map).map;
    const idx = map.sabotage.reactor.indexOf(station);
    const pad = h('div', { style: 'width:220px;height:220px;border-radius:30px;background:#13303d;border:4px solid #4fd1c5;display:grid;place-items:center;font-size:20px;font-weight:900;touch-action:none' }, 'PRESS & HOLD');
    const status = h('div.note');
    let holding = false;
    const set = (v: boolean) => { if (holding === v) return; holding = v; net.send({ t: 'fix.hold', held: v }); pad.style.background = v ? '#2b8f88' : '#13303d'; };
    pad.onpointerdown = (e) => { pad.setPointerCapture(e.pointerId); set(true); };
    pad.onpointerup = pad.onpointercancel = () => set(false);
    box.append(h('h3', null, `Core Seal ${idx === 0 ? 'A' : 'B'}`), pad, status);
    update = () => { const held = latestSnap()?.sabotage?.reactorHeld; if (held) status.textContent = `Seal A: ${held[0] ? 'HELD' : 'open'} · Seal B: ${held[1] ? 'HELD' : 'open'} — both must be held at once`; };
    destroy = () => { if (holding) net.send({ t: 'fix.hold', held: false }); };
  } else {
    const disp = h('div', { style: 'font-size:40px;font-family:monospace;letter-spacing:10px;min-height:52px;background:#05090d;padding:4px 18px;border-radius:10px' });
    let entry = '';
    const pad = h('div', { style: 'display:grid;grid-template-columns:repeat(3,70px);gap:8px' });
    const press = (k: string) => {
      sfx.click();
      if (k === 'C') entry = ''; else if (k === 'OK') { if (entry.length === 5) net.send({ t: 'fix.keypad', code: entry }); entry = ''; } else if (entry.length < 5) entry += k;
      disp.textContent = entry || ' ';
    };
    for (const k of ['1', '2', '3', '4', '5', '6', '7', '8', '9', 'C', '0', 'OK']) pad.append(h('button.btn', { onclick: () => press(k) }, k));
    box.append(h('h3', null, 'Hull Keypad'), h('div', { style: 'display:flex;gap:30px;align-items:center' },
      h('div', { style: 'background:#ffe680;color:#3a2e00;padding:18px;border-radius:6px;transform:rotate(-4deg);font-weight:900;font-size:22px;box-shadow:0 6px 14px #0008' }, 'TODAY\'S CODE', h('br'), code ?? '-----'),
      h('div', { style: 'display:flex;flex-direction:column;gap:10px;align-items:center' }, disp, pad)));
    disp.textContent = ' ';
  }
  return { el: box, update, destroy };
}

// ======================================================================= reveal / meeting / ejection / killed / game over
function lineup(ids: string[], height = 300): HTMLCanvasElement {
  const c = h('canvas', { width: 1280, height });
  const g = c.getContext('2d')!;
  const n = ids.length;
  ids.forEach((id, i) => {
    const r = rosterEntry(id); if (!r) return;
    const x = 640 + (i - (n - 1) / 2) * Math.min(150, 1100 / Math.max(1, n)); const s = i === Math.floor(n / 2) ? 150 : 120;
    drawPod(g, x, height - 30, s, r, { facing: x < 640 ? 1 : -1 });
    g.font = 'bold 20px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; g.textAlign = 'center'; g.fillStyle = '#fff'; g.fillText(r.name, x, height - 30 - s * 1.25);
  });
  return c;
}

function revealView(): { el: HTMLElement } {
  const g = store.game!;
  sfx.reveal();
  const crew = g.role === 'crew';
  const others = crew ? g.roster.map((r) => r.id) : g.mimics;
  const me = store.sessionId!;
  const ordered = [...others.filter((x) => x !== me).slice(0, Math.floor((others.length - 1) / 2)), me, ...others.filter((x) => x !== me).slice(Math.floor((others.length - 1) / 2))];
  return { el: h('div.fullscreen', null,
    h('div.big', { style: `color:${crew ? 'var(--crew)' : 'var(--mimic)'}` }, ROLE_NAME[g.role].toUpperCase()),
    h('div.typed', { style: 'font-size:22px;color:#cfe3ea' }, crew ? `There ${g.settings.mimicCount === 1 ? 'is 1 Mimic' : `are ${g.settings.mimicCount} Mimics`} aboard.` : 'Blend in. Eliminate the crew. Sabotage the station.'),
    lineup(ordered)) };
}

function meetingView(net: Net): { el: HTMLElement; update(): void } {
  const g = store.game!; const m0 = g.meeting!;
  (m0.reason === 'body' ? sfx.bodyFound : sfx.emergency)();
  const grid = h('div.vgrid');
  const timer = h('div.timer');
  const skip = h('button.btn', { onclick: () => pick('skip') }, 'Skip Vote');
  const skipTally = h('div', { style: 'display:flex;gap:3px' });
  const intro = h('div.intro');
  let pending: string | null = null;
  const chat = chatPanel(net, (c) => c.channel === 'meeting' || c.channel === 'ghost', () => {
    const m = store.game?.meeting; const meAlive = latestSnap()?.you.alive ?? true;
    if (!m || m.stage === 'intro') return 'Wait for the meeting to start…';
    if (m.stage === 'results' && meAlive) return 'Voting has ended.';
    return null;
  });
  const el = h('div.meeting', null,
    h('div.tablet.panel', null, h('header', null, h('h2', null, 'Who is the Mimic?'), timer), grid, h('div.skiprow', null, skip, skipTally)),
    h('div', { style: 'display:flex;flex-direction:column' }, chat.el), intro);
  chat.el.style.flex = '1';
  const vr = rosterEntry(m0.bodyVictim ?? '');
  intro.append(h('div', { style: 'text-align:center' },
    h('div.big', { style: `color:${m0.reason === 'body' ? 'var(--amber)' : 'var(--red)'}` }, m0.reason === 'body' ? 'BODY FOUND' : 'EMERGENCY'),
    h('div', { style: 'display:flex;justify-content:center;gap:30px;align-items:center;margin-top:20px' },
      portrait(rosterEntry(m0.caller) ?? { color: 0, hat: 'none', pet: 'none' }, 120),
      vr ? h('div', { style: 'font-size:22px' }, `reported ${vr.name}`) : h('div', { style: 'font-size:22px' }, 'called a meeting'))));
  function pick(target: string) {
    const m = store.game?.meeting; const snap = latestSnap();
    if (!m || m.stage !== 'voting' || m.myVote || !(snap?.you.alive ?? false)) return;
    pending = pending === target ? null : target; sfx.click(); lastSig = '';
  }
  let lastSig = '', lastVoted = 0;
  return {
    el,
    update() {
      const m = store.game?.meeting; if (!m) return;
      const now = clock.now();
      intro.style.display = m.stage === 'intro' ? '' : 'none';
      timer.textContent = m.stage === 'discussion' ? `Voting begins in ${fmtTime(m.stageEndsAt - now)}s` : m.stage === 'voting' ? `Voting ends in ${fmtTime(m.stageEndsAt - now)}s` : m.stage === 'results' ? `Proceeding in ${fmtTime(m.stageEndsAt - now)}s` : '';
      if (m.voted.length > lastVoted) sfx.vote();
      lastVoted = m.voted.length;
      if (m.myVote) pending = null;
      const meAlive = latestSnap()?.you.alive ?? true;
      const sig = JSON.stringify([m.stage, m.voted, m.myVote, m.results, pending, store.game!.roster]);
      if (sig === lastSig) { chat.update(); return; }
      lastSig = sig;
      const canVote = m.stage === 'voting' && !m.myVote && meAlive;
      skip.disabled = !canVote;
      skip.textContent = pending === 'skip' ? 'Confirm Skip?' : 'Skip Vote';
      if (pending === 'skip') skip.onclick = () => { net.send({ t: 'vote', target: 'skip' }); pending = null; }; else skip.onclick = () => pick('skip');
      const dot = (voter: string) => h('div.vote-dot', { style: `background:${voter === '?' ? '#8a9aa6' : COLORS[rosterEntry(voter)?.color ?? 0]!.body}` });
      skipTally.replaceChildren(...(m.results?.skips ?? []).map(dot));
      grid.replaceChildren(...store.game!.roster.map((r) => {
        const card = h('div.vcard', null, portrait(r, 56, !r.alive),
          h('div', null, h('div.name', null, r.name), r.id === m.caller ? h('div.megaphone', null, m.reason === 'body' ? 'reported' : 'called meeting') : null, !r.connected ? h('div.muted', { style: 'font-size:12px' }, 'disconnected') : null),
          pending === r.id ? h('div.confirm', null, h('button.btn.small.primary', { onclick: (e: Event) => { e.stopPropagation(); net.send({ t: 'vote', target: r.id }); pending = null; } }, '✓'), h('button.btn.small', { onclick: (e: Event) => { e.stopPropagation(); pending = null; lastSig = ''; } }, '✗'))
            : m.voted.includes(r.id) && m.stage !== 'results' ? h('div.voted', null, 'VOTED') : h('span'),
          m.results ? h('div.tally', null, ...(m.results.votes[r.id] ?? []).map(dot)) : null);
        if (!r.alive) card.classList.add('dead');
        if (r.id === store.sessionId) card.classList.add('me');
        if (canVote && r.alive) { card.classList.add('clickable'); card.onclick = () => pick(r.id); }
        if (m.results?.ejected === r.id) card.style.borderColor = 'var(--red)';
        return card;
      }));
      chat.update();
    },
  };
}

function ejectionView(): { el: HTMLElement; update(): void; destroy(): void } {
  const e = store.game!.ejection!;
  sfx.eject();
  const c = h('canvas', { width: 1280, height: 720, style: 'position:absolute;inset:0' });
  const text = h('div.typed', { style: 'position:absolute;top:300px;width:100%;text-align:center;text-shadow:0 2px 8px #000' });
  const sub = h('div.typed', { style: 'position:absolute;top:350px;width:100%;text-align:center;font-size:22px;color:#cfe3ea' });
  const el = h('div.fullscreen', null, c, text, sub);
  const g = c.getContext('2d')!;
  const start = performance.now();
  const who = e.ejected ? rosterEntry(e.ejected) : null;
  const bubbles = Array.from({ length: 70 }, () => ({ x: Math.random() * 1280, y: Math.random() * 720, r: 1 + Math.random() * 4, s: 20 + Math.random() * 60 }));
  let raf = 0;
  const frame = () => {
    const t = (performance.now() - start) / 1000;
    const grad = g.createLinearGradient(0, 0, 0, 720); grad.addColorStop(0, '#0b2a3a'); grad.addColorStop(1, '#010407');
    g.fillStyle = grad; g.fillRect(0, 0, 1280, 720);
    for (const b of bubbles) { b.y -= b.s / 60; if (b.y < -10) { b.y = 730; b.x = Math.random() * 1280; } g.fillStyle = 'rgba(160,220,255,.25)'; g.beginPath(); g.arc(b.x + Math.sin(t + b.x) * 4, b.y, b.r, 0, Math.PI * 2); g.fill(); }
    for (let i = 0; i < 5; i++) { g.fillStyle = `rgba(120,200,255,${0.03 + i * 0.01})`; g.beginPath(); g.moveTo(200 + i * 230 + Math.sin(t * 0.5 + i) * 40, 0); g.lineTo(260 + i * 230, 0); g.lineTo(160 + i * 230 + Math.sin(t * 0.3 + i) * 80, 720); g.lineTo(100 + i * 230, 720); g.fill(); }
    if (who) {
      g.save(); g.translate(640 + Math.sin(t * 0.8) * 60, -80 + t * 130); g.rotate(t * 0.7);
      drawPod(g, 0, 40, 110, who, { facing: 1 }); g.restore();
    }
    const chars = Math.floor(Math.max(0, t - 1.2) * 22);
    text.textContent = e.text.slice(0, chars);
    sub.textContent = e.subtext && chars > e.text.length + 8 ? e.subtext.slice(0, chars - e.text.length - 8) : '';
    raf = requestAnimationFrame(frame);
  };
  raf = requestAnimationFrame(frame);
  return { el, update() {}, destroy() { cancelAnimationFrame(raf); } };
}

function killedView(): { el: HTMLElement; update(): void } {
  const g = store.game!;
  sfx.kill();
  const by = rosterEntry(g.killedBy ?? ''); const me = rosterEntry(store.sessionId ?? '');
  const el = h('div.fullscreen', { style: 'background:radial-gradient(circle,#4a0b14,#050102)' },
    h('div', { style: 'display:flex;gap:120px;align-items:center' },
      by ? portrait(by, 220) : h('span'), h('div', { style: 'font-size:90px;color:#ff4f6d;font-weight:900' }, '✶'), me ? portrait(me, 220, true) : h('span')),
    h('div.typed', null, 'You were eliminated.'));
  return { el, update() {} };
}

function gameoverView(): { el: HTMLElement; update(): void } {
  const g = store.game!; const go = g.gameover!;
  const won = go.winner === g.role;
  (won ? sfx.victory : sfx.defeat)();
  const winners = go.roster.filter((r) => go.roles[r.id] === go.winner).map((r) => r.id);
  const el = h('div.fullscreen', { style: `background:radial-gradient(circle at 50% 70%, ${won ? '#0f3a3a' : '#3a0f18'}, #04080c)` },
    h('div.big', { style: `color:${won ? 'var(--teal)' : 'var(--red)'}` }, won ? 'VICTORY' : 'DEFEAT'),
    h('div.typed', { style: 'font-size:24px' }, `${go.winner === 'crew' ? 'Crew' : 'Mimics'} win — ${REASONS[go.reason] ?? ''}`),
    lineup(winners),
    h('div.muted', null, `The Mimic${go.roster.filter((r) => go.roles[r.id] === 'mimic').length > 1 ? 's were' : ' was'}: ${go.roster.filter((r) => go.roles[r.id] === 'mimic').map((r) => r.name).join(', ')}`),
    h('div.muted', { style: 'font-size:14px' }, 'Returning to the lobby…'));
  return { el, update() {} };
}

void TILE;
export type { MapDef };
