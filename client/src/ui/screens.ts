import {
  COLORS, HATS, PETS, MAPS, SETTING_LABELS, CODE_REGEX, MIN_PLAYERS, maxMimicsFor,
  type GameSettings, type LobbyPlayer,
} from '@driftwatch/shared';
import { h, toast } from './dom.js';
import { portrait, drawPod, drawPet } from '../render/character.js';
import { store, type ChatLine } from '../store.js';
import { sfx } from '../audio/sfx.js';
import { api, type Net } from '../net.js';
import { session } from '../session.js';
import { clock } from '../clock.js';

export interface Screen { el: HTMLElement; update(): void; destroy?(): void }

// ======================================================================= name entry
export function nameScreen(onDone: () => void): Screen {
  const input = h('input', { maxlength: 10, placeholder: 'Your name', value: localStorage.getItem('dw.name') ?? '', autofocus: true });
  const err = h('div.err');
  const go = h('button.btn.primary', { onclick: submit }, 'Continue');
  async function submit() {
    const name = input.value.trim();
    if (!name || name.length > 10) { err.textContent = 'Pick a name of 1–10 characters.'; return; }
    go.disabled = true; err.textContent = '';
    try { await session.createGuest(name); localStorage.setItem('dw.name', name); onDone(); }
    catch (e) { err.textContent = (e as Error).message; go.disabled = false; }
  }
  input.onkeydown = (e) => { if (e.key === 'Enter') void submit(); };
  const el = h('div.menu', null,
    h('div', null, h('div.title', null, 'DRIFTWATCH'), h('div.subtitle', null, 'Someone aboard is not who they seem.')),
    h('div.menu-col.panel', { style: 'padding:26px' }, h('h2', null, 'Who are you?'), input, err, go));
  setTimeout(() => input.focus());
  return { el, update() {} };
}

// ======================================================================= main menu
export function menuScreen(net: Net, openAccount: () => void): Screen {
  const code = h('input.codebox', { maxlength: 6, placeholder: 'CODE', spellcheck: false, autocomplete: 'off' });
  const codeErr = h('div.err');
  code.oninput = () => { code.value = code.value.toUpperCase().replace(/[^A-Z0-9]/g, ''); codeErr.textContent = ''; };
  const join = () => {
    const c = code.value.trim().toUpperCase();
    if (!CODE_REGEX.test(c)) { codeErr.textContent = c.length !== 6 ? 'Codes are 6 characters long.' : 'Codes never contain I, O, 0 or 1.'; return; }
    sfx.click(); net.send({ t: 'lobby.join', code: c });
  };
  code.onkeydown = (e) => { if (e.key === 'Enter') join(); };
  const list = h('div.lobbylist');
  const who = h('div.muted');
  let lastList = '';
  const el = h('div.menu', null,
    h('div', null, h('div.title', null, 'DRIFTWATCH'), h('div.subtitle', null, 'Hidden saboteurs. Failing systems. One emergency beacon.'), h('div', { style: 'margin-top:26px' }, who)),
    h('div.menu-col', null,
      h('div.panel', { style: 'padding:16px;display:flex;flex-direction:column;gap:10px' },
        h('div.row', null,
          h('button.btn.primary', { onclick: () => { sfx.click(); net.send({ t: 'lobby.create', isPublic: false }); } }, 'Host Private'),
          h('button.btn', { onclick: () => { sfx.click(); net.send({ t: 'lobby.create', isPublic: true }); } }, 'Host Public')),
        h('div.row', null, code, h('button.btn', { onclick: join, style: 'flex:0 0 110px' }, 'Join')), codeErr),
      h('div.panel', null, h('div', { style: 'padding:12px 14px 0;font-weight:800' }, 'Public Lobbies'), list),
      h('div.row', null, h('button.btn.small', { onclick: openAccount }, 'Account & Stats'))));
  net.send({ t: 'lobbies.subscribe' });
  return {
    el,
    update() {
      who.textContent = `Playing as ${store.name}${store.username ? ` (@${store.username})` : ' (guest)'}`;
      const key = JSON.stringify(store.lobbies);
      if (key === lastList) return;
      lastList = key;
      list.replaceChildren(...(store.lobbies.length ? store.lobbies.map((l) => h('div.lobbyrow', { onclick: () => { sfx.click(); net.send({ t: 'lobby.join', code: l.code }); } },
        h('div', null, h('div', { style: 'font-weight:800' }, `${l.hostName}'s lobby`), h('div.muted', { style: 'font-size:13px' }, `${MAPS[l.map].name} · ${l.mimics} Mimic${l.mimics > 1 ? 's' : ''}`)),
        h('div', null, `${l.players}/${l.maxPlayers}`),
        h('div.muted', { style: 'font-family:monospace' }, l.code))) : [h('div.empty', null, 'No public lobbies right now.', h('br'), 'Host one and invite your crew.')]));
    },
    destroy() { net.send({ t: 'lobbies.unsubscribe' }); },
  };
}

// ======================================================================= account modal
export function accountModal(close: () => void): HTMLElement {
  const body = h('div', { style: 'display:flex;flex-direction:column;gap:10px' });
  const err = h('div.err');
  const tabs = h('div.tabs');
  const show = (tab: 'account' | 'stats' | 'history') => {
    tabs.querySelectorAll('button').forEach((b) => b.classList.toggle('active', b.dataset.tab === tab));
    err.textContent = '';
    if (tab === 'account') renderAccount(); else if (tab === 'stats') void renderStats(); else void renderHistory();
  };
  for (const [t, label] of [['account', 'Account'], ['stats', 'Stats'], ['history', 'History']] as const) tabs.append(h('button.btn.small', { 'data-tab': t, onclick: () => show(t) }, label));

  function renderAccount() {
    const name = h('input', { value: store.name, maxlength: 10 });
    const rename = h('button.btn.small', { onclick: async () => { try { const r = await api<{ name: string }>('/api/session/name', { body: { name: name.value }, token: session.token }); store.name = r.name; toast('Name updated.', 'info'); } catch (e) { err.textContent = (e as Error).message; } } }, 'Save name');
    const nodes: Node[] = [h('div', null, 'Display name'), h('div', { style: 'display:flex;gap:8px' }, name, rename)];
    if (store.username) nodes.push(h('div.muted', null, `Signed in as @${store.username}. Your stats are saved to this account.`), h('button.btn.small.danger', { onclick: () => { session.clear(); location.reload(); } }, 'Sign out'));
    else {
      const u = h('input', { placeholder: 'username', maxlength: 16 });
      const p = h('input', { placeholder: 'password (8+ characters)', type: 'password', maxlength: 128 });
      nodes.push(h('div.muted', null, 'Guests can play freely. An account keeps stats and settings presets.'), u, p,
        h('div', { style: 'display:flex;gap:8px' },
          h('button.btn.small.primary', { onclick: async () => { try { await api('/api/register', { body: { username: u.value, password: p.value }, token: session.token }); toast('Account created.', 'info'); location.reload(); } catch (e) { err.textContent = (e as Error).message; } } }, 'Create account'),
          h('button.btn.small', { onclick: async () => { try { await session.login(u.value, p.value, store.name); location.reload(); } catch (e) { err.textContent = (e as Error).message; } } }, 'Sign in')));
    }
    body.replaceChildren(...nodes);
  }
  async function renderStats() {
    body.replaceChildren(h('div.spinner'));
    try {
      const { stats } = await api<{ stats: Record<string, number> | null }>('/api/stats', { token: session.token });
      if (!stats) { body.replaceChildren(h('div.empty', null, 'Create an account to track stats.')); return; }
      const rows: Array<[string, string]> = [['Games played', 'games_played'], ['Crew games / wins', ''], ['Mimic games / wins', ''], ['Eliminations', 'kills'], ['Tasks completed', 'tasks_completed'], ['Times ejected', 'times_ejected'], ['Bodies reported', 'bodies_reported'], ['Emergencies called', 'emergencies_called']];
      body.replaceChildren(...rows.map(([label, key]) => h('div.setrow', null, h('span', null, label), h('b', null,
        label.startsWith('Crew') ? `${stats.crew_games} / ${stats.crew_wins}` : label.startsWith('Mimic') ? `${stats.mimic_games} / ${stats.mimic_wins}` : String(stats[key] ?? 0)))));
    } catch (e) { body.replaceChildren(h('div.err', null, (e as Error).message)); }
  }
  async function renderHistory() {
    body.replaceChildren(h('div.spinner'));
    try {
      const { matches } = await api<{ matches: Array<{ id: string; map: 'kelp' | 'ridge'; started_at: string; role: string; won: boolean | null; end_reason: string; kills: number; tasks_completed: number; tasks_assigned: number }> }>('/api/history', { token: session.token });
      if (!matches.length) { body.replaceChildren(h('div.empty', null, 'No finished matches yet.')); return; }
      body.replaceChildren(h('div', { style: 'max-height:320px;overflow:auto;display:flex;flex-direction:column;gap:6px' }, ...matches.map((m) => h('div.lobbyrow', { style: 'cursor:default' },
        h('div', null, h('b', { style: `color:${m.won ? '#7ff0c5' : '#ff5d5d'}` }, m.won ? 'Victory' : 'Defeat'), ` · ${m.role === 'mimic' ? 'Mimic' : 'Crew'} · ${MAPS[m.map].name}`),
        h('div.muted', null, m.role === 'mimic' ? `${m.kills} elim.` : `${m.tasks_completed}/${m.tasks_assigned} tasks`),
        h('div.muted', { style: 'font-size:12px' }, new Date(m.started_at).toLocaleDateString())))));
    } catch (e) { body.replaceChildren(h('div.err', null, (e as Error).message)); }
  }
  const modal = h('div.modal-back', { onclick: (e: MouseEvent) => { if (e.target === modal) close(); } },
    h('div.modal.panel', null, h('div', { style: 'display:flex;justify-content:space-between;align-items:center' }, h('h2', null, 'Account'), h('button.btn.small', { onclick: close }, 'Close')), tabs, body, err));
  show('account');
  return modal;
}

// ======================================================================= lobby
type SettingSpec = { key: keyof GameSettings; kind: 'bool' } | { key: keyof GameSettings; kind: 'enum'; options: readonly string[]; labels?: Record<string, string> } | { key: keyof GameSettings; kind: 'num'; min: number; max: number; step: number; unit?: string };

const SPECS: SettingSpec[] = [
  { key: 'map', kind: 'enum', options: ['kelp', 'ridge'], labels: { kelp: 'Kelp Station', ridge: 'Ridge Outpost' } },
  { key: 'mimicCount', kind: 'num', min: 1, max: 3, step: 1 },
  { key: 'maxPlayers', kind: 'num', min: 4, max: 15, step: 1 },
  { key: 'confirmEjects', kind: 'bool' },
  { key: 'anonymousVotes', kind: 'bool' },
  { key: 'visualTasks', kind: 'bool' },
  { key: 'taskBarUpdates', kind: 'enum', options: ['always', 'meetings', 'never'], labels: { always: 'Always', meetings: 'Meetings', never: 'Never' } },
  { key: 'emergencyMeetings', kind: 'num', min: 0, max: 9, step: 1 },
  { key: 'emergencyCooldown', kind: 'num', min: 0, max: 60, step: 5, unit: 's' },
  { key: 'discussionTime', kind: 'num', min: 0, max: 120, step: 15, unit: 's' },
  { key: 'votingTime', kind: 'num', min: 15, max: 300, step: 15, unit: 's' },
  { key: 'playerSpeed', kind: 'num', min: 0.5, max: 3, step: 0.25, unit: 'x' },
  { key: 'crewVision', kind: 'num', min: 0.25, max: 5, step: 0.25, unit: 'x' },
  { key: 'mimicVision', kind: 'num', min: 0.25, max: 5, step: 0.25, unit: 'x' },
  { key: 'killCooldown', kind: 'num', min: 10, max: 60, step: 2.5, unit: 's' },
  { key: 'killDistance', kind: 'enum', options: ['short', 'normal', 'long'], labels: { short: 'Short', normal: 'Normal', long: 'Long' } },
  { key: 'commonTasks', kind: 'num', min: 0, max: 2, step: 1 },
  { key: 'longTasks', kind: 'num', min: 0, max: 3, step: 1 },
  { key: 'shortTasks', kind: 'num', min: 0, max: 5, step: 1 },
];

function fmtSetting(spec: SettingSpec, v: unknown): string {
  if (spec.kind === 'bool') return v ? 'On' : 'Off';
  if (spec.kind === 'enum') return spec.labels?.[String(v)] ?? String(v);
  const n = v as number;
  return `${Number.isInteger(n) ? n : n.toFixed(spec.step < 0.5 ? 2 : 1).replace(/0$/, '')}${spec.unit ?? ''}`;
}

export function chatPanel(net: Net, filter: (c: ChatLine) => boolean, canSend: () => string | null): { el: HTMLElement; update(): void } {
  const log = h('div.chatlog');
  const input = h('input', { maxlength: 100, placeholder: 'Type a message…' });
  const form = h('form.chatform', { onsubmit: (e: Event) => { e.preventDefault(); const t = input.value.trim(); if (!t) return; net.send({ t: 'chat', text: t }); input.value = ''; } }, input, h('button.btn.small', { type: 'submit' }, 'Send'));
  input.onkeydown = (e) => e.stopPropagation();
  let n = -1;
  return {
    el: h('div.chat.panel', null, log, form),
    update() {
      const block = canSend();
      input.disabled = block !== null; input.placeholder = block ?? 'Type a message…';
      const lines = store.chat.filter(filter);
      if (lines.length === n) return;
      n = lines.length;
      const atBottom = log.scrollTop + log.clientHeight >= log.scrollHeight - 30;
      log.replaceChildren(...lines.map((c) => {
        const row = h('div.chatmsg', null, h('div.dot', { style: `background:${COLORS[c.color]!.body}` }), h('div', null, h('div.who', null, c.name), h('div.body', null, c.text)));
        if (c.channel === 'ghost') row.classList.add('ghost');
        return row;
      }));
      if (atBottom) log.scrollTop = log.scrollHeight;
    },
  };
}

export function lobbyScreen(net: Net): Screen {
  const codeEl = h('div.code', { title: 'Click to copy' });
  codeEl.onclick = () => { void navigator.clipboard?.writeText(store.lobby!.code).then(() => toast('Code copied.', 'info')); };
  const vis = h('button.btn.small');
  const players = h('div.players.panel');
  const dock = h('canvas', { width: 600, height: 520 });
  const startBar = h('div.startbar');
  const settings = h('div.settings.panel');
  const cosmetics = h('div.cosmetics.panel');
  const chat = chatPanel(net, (c) => c.channel === 'lobby', () => null);
  const el = h('div.lobby', null,
    h('div.col', null, h('div.codecard.panel', null, h('div.muted', null, 'LOBBY CODE'), codeEl, h('div', { style: 'display:flex;gap:6px;justify-content:center;margin-top:8px' }, vis, h('button.btn.small.danger', { onclick: () => net.send({ t: 'lobby.leave' }) }, 'Leave'))), players),
    h('div.col', null, h('div.dock.panel', { style: 'flex:1' }, dock, startBar), cosmetics),
    h('div.col', null, settings, h('div', { style: 'height:250px;display:flex' }, chat.el)));
  chat.el.style.flex = '1';

  let lastKey = '', lastCount = -1, lastTick = -1;
  const g = dock.getContext('2d')!;
  let raf = 0;
  const drawDock = (now: number) => {
    const L = store.lobby; if (!L) return;
    g.fillStyle = '#122633'; g.fillRect(0, 0, 600, 520);
    for (let y = 0; y < 520; y += 40) for (let x = 0; x < 600; x += 40) { g.fillStyle = (x + y) % 80 ? '#173141' : '#152c3a'; g.fillRect(x, y, 40, 40); }
    g.fillStyle = '#0c1a24'; g.fillRect(0, 0, 600, 90); g.fillStyle = '#2d4556'; g.fillRect(0, 84, 600, 6);
    for (let i = 0; i < 4; i++) { g.fillStyle = '#0a2230'; g.beginPath(); g.arc(90 + i * 140, 44, 26, 0, Math.PI * 2); g.fill(); g.strokeStyle = '#2c5b6b'; g.lineWidth = 4; g.stroke(); g.fillStyle = `rgba(79,209,197,${0.15 + 0.1 * Math.sin(now / 900 + i)})`; g.beginPath(); g.arc(90 + i * 140, 44, 22, 0, Math.PI * 2); g.fill(); }
    const ps = L.players;
    ps.forEach((p, i) => {
      const cols = Math.min(5, ps.length), row = Math.floor(i / 5), col = i % 5;
      const x = 300 + (col - (Math.min(cols, ps.length - row * 5) - 1) / 2) * 105, y = 220 + row * 120;
      const t = now / 1000 + i;
      drawPet(g, p.pet, x - 45, y + 2, 80, t);
      drawPod(g, x, y + Math.sin(t * 2) * 2, 80, p, { facing: x < 300 ? 1 : -1, alpha: p.connected ? 1 : 0.4 });
      g.font = 'bold 15px "Trebuchet MS", Verdana, "DejaVu Sans", sans-serif'; g.textAlign = 'center'; g.lineWidth = 4; g.strokeStyle = '#000a'; g.strokeText(p.name, x, y - 92); g.fillStyle = p.isHost ? '#ffc857' : '#fff'; g.fillText(p.name, x, y - 92);
    });
    raf = requestAnimationFrame(drawDock);
  };
  raf = requestAnimationFrame(drawDock);

  function rebuild() {
    const L = store.lobby!;
    const me = L.players.find((p) => p.id === store.sessionId);
    const isHost = L.hostId === store.sessionId;
    const locked = !isHost || L.phase !== 'lobby';
    codeEl.textContent = L.code;
    vis.textContent = L.isPublic ? 'Public' : 'Private';
    vis.disabled = locked;
    vis.onclick = () => net.send({ t: 'lobby.visibility', isPublic: !L.isPublic });
    players.replaceChildren(h('div', { style: 'font-weight:800;padding:2px 4px 6px' }, `Players ${L.players.length}/${L.settings.maxPlayers}`),
      ...L.players.map((p: LobbyPlayer) => h('div.prow', null, portrait(p, 40),
        h('div', { class: p.connected ? '' : 'off' }, p.name, p.isHost ? ' ' : '', p.isHost ? h('span.tag', null, 'HOST') : null, !p.connected ? h('span.muted', { style: 'font-size:12px' }, ' reconnecting…') : null),
        isHost && p.id !== store.sessionId && L.phase !== 'ended' ? h('div.acts', null,
          h('button.btn.small', { onclick: () => net.send({ t: 'lobby.kick', target: p.id, ban: false }) }, 'Kick'),
          h('button.btn.small.danger', { onclick: () => net.send({ t: 'lobby.kick', target: p.id, ban: true }) }, 'Ban')) : h('span'))));

    settings.replaceChildren(h('div', { style: 'font-weight:800;margin-bottom:4px' }, isHost ? 'Game Settings' : 'Game Settings (host only)'),
      ...SPECS.map((spec) => {
        const v = L.settings[spec.key];
        const patch = (nv: unknown) => net.send({ t: 'lobby.settings', patch: { [spec.key]: nv } });
        let prev: unknown = null, next: unknown = null;
        if (spec.kind === 'bool') { prev = next = !v; }
        else if (spec.kind === 'enum') { const i = spec.options.indexOf(v as string); prev = spec.options[(i - 1 + spec.options.length) % spec.options.length]; next = spec.options[(i + 1) % spec.options.length]; }
        else { const n = v as number; prev = n - spec.step >= spec.min - 1e-9 ? Math.round((n - spec.step) * 100) / 100 : null; next = n + spec.step <= spec.max + 1e-9 ? Math.round((n + spec.step) * 100) / 100 : null; }
        return h('div.setrow', null, h('span', null, SETTING_LABELS[spec.key]), h('div.ctl', null,
          h('button', { disabled: locked || prev === null, onclick: () => patch(prev) }, '‹'), h('span.val', null, fmtSetting(spec, v)), h('button', { disabled: locked || next === null, onclick: () => patch(next) }, '›')));
      }));

    if (me) {
      const taken = new Set(L.players.filter((p) => p.id !== me.id).map((p) => p.color));
      const canEdit = L.phase === 'lobby' || L.phase === 'countdown';
      const set = (c: number, hat: typeof me.hat, pet: typeof me.pet) => { if (canEdit) net.send({ t: 'lobby.cosmetics', color: c, hat, pet }); };
      cosmetics.replaceChildren(
        h('div.swatches', null, ...COLORS.map((c) => { const s = h('div.swatch', { title: c.name + (taken.has(c.id) ? ' (taken)' : ''), style: `background:${c.body}`, onclick: () => { if (!taken.has(c.id)) set(c.id, me.hat, me.pet); } }); if (c.id === me.color) s.classList.add('sel'); if (taken.has(c.id)) s.classList.add('taken'); return s; })),
        h('div.chips', null, h('span.muted', { style: 'font-size:12px;margin-right:4px' }, 'Hat'), ...HATS.map((x) => { const b = h('button.chip', { onclick: () => set(me.color, x, me.pet) }, x); if (x === me.hat) b.classList.add('sel'); return b; })),
        h('div.chips', null, h('span.muted', { style: 'font-size:12px;margin-right:4px' }, 'Pet'), ...PETS.map((x) => { const b = h('button.chip', { onclick: () => set(me.color, me.hat, x) }, x); if (x === me.pet) b.classList.add('sel'); return b; })));
    }
  }

  return {
    el,
    update() {
      const L = store.lobby; if (!L) return;
      const key = JSON.stringify([L.players, L.settings, L.hostId, L.isPublic, L.phase]);
      if (key !== lastKey) { lastKey = key; rebuild(); }
      if (lastCount >= 0 && L.players.length !== lastCount) (L.players.length > lastCount ? sfx.join : sfx.leave)();
      lastCount = L.players.length;
      // start bar: countdown or start button
      const isHost = L.hostId === store.sessionId;
      const connected = L.players.filter((p) => p.connected).length;
      if (L.phase === 'countdown' && L.countdownEndsAt) {
        const left = Math.max(0, Math.ceil((L.countdownEndsAt - clock.now()) / 1000));
        if (left !== lastTick) { lastTick = left; if (left > 0) sfx.countdown(); }
        const cd = startBar.querySelector('.countdown');
        if (!cd || cd.textContent !== String(left)) { startBar.dataset.sig = ''; startBar.replaceChildren(h('div.countdown', null, String(left)), ...(isHost ? [h('button.btn.small', { onclick: () => net.send({ t: 'lobby.cancelStart' }) }, 'Cancel')] : [])); }
      } else {
        lastTick = -1;
        const reason = connected < MIN_PLAYERS ? `Waiting for players… ${connected}/${MIN_PLAYERS}` : L.settings.mimicCount > maxMimicsFor(connected) ? `Too many Mimics for ${connected} players` : null;
        const sig = `${isHost}|${reason}|${L.phase}`;
        if (startBar.dataset.sig !== sig) {
          startBar.dataset.sig = sig;
          startBar.replaceChildren(L.phase === 'ended' ? h('div.muted', null, 'Returning from the last match…')
            : isHost ? h('button.btn.primary', { disabled: !!reason, onclick: () => { sfx.click(); net.send({ t: 'lobby.start' }); } }, reason ?? 'START')
            : h('div.panel', { style: 'padding:8px 14px' }, reason ?? 'Waiting for the host to start…'));
        }
      }
      chat.update();
    },
    destroy() { cancelAnimationFrame(raf); },
  };
}
