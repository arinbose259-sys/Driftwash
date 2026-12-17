#!/usr/bin/env bash
# Driftwatch — the whole project in one file.
# Run:  bash driftwatch.sh
# It creates a "driftwatch" folder with every source file, then see driftwatch/README.md.
set -euo pipefail
mkdir -p driftwatch && cd driftwatch

cat > '.dockerignore' <<'__DRIFTWATCH_END_OF_FILE__'
node_modules
**/node_modules
**/dist
.env
.git
__DRIFTWATCH_END_OF_FILE__
cat > '.env.example' <<'__DRIFTWATCH_END_OF_FILE__'
DATABASE_URL=postgres://driftwatch:driftwatch@localhost:5432/driftwatch
PORT=8080
# Comma-separated origins allowed to open WebSocket connections (empty = same-origin + localhost dev)
ALLOWED_ORIGINS=
__DRIFTWATCH_END_OF_FILE__
cat > '.gitignore' <<'__DRIFTWATCH_END_OF_FILE__'
node_modules
dist
.env
*.log
.pgdata
__DRIFTWATCH_END_OF_FILE__
cat > 'Dockerfile' <<'__DRIFTWATCH_END_OF_FILE__'
# Driftwatch game server (also serves the built client if present).
FROM node:22-slim AS build
WORKDIR /app
COPY package.json package-lock.json tsconfig.base.json ./
COPY shared/package.json shared/
COPY server/package.json server/
COPY client/package.json client/
RUN npm ci
COPY shared shared
COPY server server
COPY client client
RUN npm run build -w shared && npm run build -w server && npm run build -w client

FROM node:22-slim
ENV NODE_ENV=production
WORKDIR /app
COPY package.json package-lock.json ./
COPY shared/package.json shared/
COPY server/package.json server/
COPY client/package.json client/
RUN npm ci --omit=dev --workspace server --workspace shared
COPY --from=build /app/shared/dist shared/dist
COPY --from=build /app/server/dist server/dist
COPY --from=build /app/server/migrations server/migrations
COPY --from=build /app/client/dist client/dist
EXPOSE 8080
USER node
CMD ["node", "server/dist/index.js"]
__DRIFTWATCH_END_OF_FILE__
cat > 'README.md' <<'__DRIFTWATCH_END_OF_FILE__'
# Driftwatch

An original real-time multiplayer social-deduction game for the browser. A crew of round "pods" keeps an
undersea research station running. Hidden among them, **Mimics** eliminate crew, sabotage systems and
slip through ducts. Crew win by finishing every task or ejecting every Mimic. Mimics win by matching
the crew's numbers or by letting a critical sabotage run out.

Two maps (**Kelp Station**, **Ridge Outpost**), 13 task minigames, 4 sabotages plus door locks, ducts,
security monitors, an ops map, body reports, emergency meetings, voting and ejections.

---

## Quick start (local)

Requirements: Node 22+, PostgreSQL 16 (or Docker).

```bash
docker compose up -d postgres          # or point DATABASE_URL at your own Postgres
cp .env.example .env
npm install
npm run build -w shared
```

Development (two terminals, with hot reload):

```bash
DATABASE_URL=postgres://driftwatch:driftwatch@localhost:5432/driftwatch npm run dev:server   # :8080, migrates on boot
npm run dev:client                                                                           # :5173, proxies /api and /ws
```

Open http://localhost:5173 in four or more tabs or browsers (each browser profile is one player; a second tab in
the *same* profile takes over that player's seat).

Production-style (one process serves the API, WebSocket and built client):

```bash
npm run build
DATABASE_URL=... npm start             # http://localhost:8080
```

Tests (the integration suite needs a reachable Postgres at `DATABASE_URL`):

```bash
npm test
```

## Controls

| Action | Key |
|---|---|
| Move | WASD / arrow keys, or hold the mouse toward a direction |
| Use (task, fix, button, console) | E or Space |
| Report body | R |
| Kill (Mimic) | Q |
| Sabotage map (Mimic) | F |
| Enter/exit duct (Mimic) | V; click arrows on the map to travel |
| Map | Tab |
| Close panel | Esc |

---

## Architecture

```
shared/   Types, protocol (zod-validated), settings schema, maps, collision + line-of-sight. Used by both sides.
server/   Node + ws + pg. HTTP API, WebSocket gateway, room manager, authoritative game simulation.
client/   Vite + TypeScript, canvas world renderer + DOM UI. No framework.
deploy/   Firebase Hosting config and locked-down Firebase rules.
```

### Server

- **`net/gateway.ts`**: One WebSocket per session (a newer tab replaces the older one). Every message is parsed by
  the zod `ClientMsgSchema`, with a 4 KB size cap. Per-connection token buckets cap movement (40/s), actions (15/s)
  and chat (~1/s); repeat offenders are disconnected. Origins are allow-listed (`ALLOWED_ORIGINS`).
- **`game/manager.ts`**: Lobby code index, public lobby list (pushed to subscribers on change) and a drift-corrected
  30 Hz tick loop over all rooms.
- **`game/room.ts`**: Lobby lifecycle. **Every lobby mutation (join, leave, kick/ban, cosmetics, settings, start)
  runs through a per-room serial queue and commits to Postgres *before* it changes memory**, so concurrent requests
  can never interleave or leave the two out of step. Also handles host transfer, reconnect grace (30 s in a lobby,
  60 s in a game), the start countdown and the game-over → lobby return.
- **`game/game.ts`**: The authoritative simulation: synchronous and deterministic, with an injected clock and RNG.
  Clients only send intent (an input vector, "open task X", "vote Y"); the server validates role, phase, range,
  line of sight, cooldowns and timing for every action.

### Networking model

- **Movement:** The client sends a sequenced input vector every tick and predicts locally using the *same*
  `moveWithCollision` function as the server. Each snapshot carries `lastSeq`; the client rewinds to the server's
  position and replays unacknowledged inputs (reconciliation). The server meters inputs with a credit system, so
  flooding inputs cannot make anyone faster.
- **Other players** are interpolated 100 ms behind the newest snapshot.
- **Per-viewer snapshots:** The server sends each player only what they are allowed to see. Players outside their
  vision or line of sight, ghosts (to the living), Mimics inside ducts, other players' tasks and the hull code are
  never transmitted, so a modified client cannot reveal them.
- **Hidden information:** The living learn about a death only at the next meeting; the roster each player receives
  reflects that. The Mimic list is sent only to Mimics.
- **Timers:** Use server epoch times plus an NTP-style clock offset, so countdowns agree across clients.
- **Reconnection:** The session token lives in `localStorage`. The client reconnects with exponential backoff, and
  the server resumes the seat with a full re-sync (role, phase, meeting, ejection). Joining by the same code again
  also resumes.

### Game rules implemented

- **Roles:** Random Mimic assignment, capped by player count (≤6 players: 1, ≤8: 2, otherwise 3).
- **Kills:** Range (short/normal/long), line of sight, cooldown (10 s at round start, full after each meeting).
  The attacker lands on the victim's spot and a body is left behind.
- **Reports and meetings:** Reporting needs range plus line of sight. The emergency button has per-player uses and
  a cooldown, and is disabled during critical sabotage. A body report during a critical sabotage averts it.
- **Meeting flow:** Intro → discussion (no voting) → voting → results → ejection screen. Voting closes early once
  every connected living player has voted. Ties or a skip majority eject no one. Optional anonymous votes and
  confirm-ejects ("X was a Mimic. N Mimics remain.").
- **Leaving during a vote:** Votes *for* a departed player are voided and their casters can vote again.
- **Sabotage:**
  - Lights: server-held switch states that several players can flip together; crew vision is cut to 25%.
  - Comms: hides the task list, monitors and the ops map from crew.
  - Core meltdown (40 s): two *different* players must hold both seals at the same moment.
  - Hull breach (35 s): enter the server-issued code at both keypads.
  - Door locks: per room, 10 s, with a 30 s per-room cooldown.
  - Closing doors never trap anyone standing in the doorway.
- **Tasks:** Common, long and short tasks, including multi-stage tasks. Visual tasks (bio scan, lever) are visible
  to others when enabled. The server enforces proximity and a minimum duration per stage. Ghost crew can still
  finish tasks. The task bar can update always, only at meetings, or never. A departing crewmate's tasks leave
  the bar.
- **Ghosts:** Pass through walls, are seen only by other ghosts, and have a ghost-only chat.
- **Wins:** Tasks, all Mimics out, parity, critical sabotage timeout, Mimics leaving, crew leaving. Each is checked
  after every relevant event.

---

## Database

PostgreSQL, with migrations in `server/migrations` applied automatically at boot (and via `npm run db:migrate`).
Each migration runs in a transaction under an advisory lock.

| Table | Purpose and key constraints |
|---|---|
| `users` | Optional accounts. Case-insensitive unique username; scrypt password hash. |
| `sessions` | One per browser identity (guest or account). Stores only the SHA-256 of the token; name length 1–10. |
| `settings_presets` | Per-account saved settings; unique `(user_id, name)`. |
| `lobbies` | 6-character code limited by a CHECK to the unambiguous alphabet. **Partial unique index: a code is unique among live lobbies**, so closed lobbies free their code. `closed` ⇔ `closed_at` set; a live lobby must have a host. |
| `lobby_members` | Partial unique indexes: one live seat per session per lobby, **one live owner per colour per lobby**, **one live lobby per session**. |
| `lobby_removals` | Kick and ban records; at most one ban per session per lobby; nobody can remove themselves. |
| `matches` | **At most one running match per lobby** (partial unique). A finished match has an end reason; only an aborted match lacks a winner. |
| `match_players` | Per-player outcome. Unique colour per match; only Mimics have kills; only crew complete tasks; completed ≤ assigned; ejected ⇒ died. |
| `match_events` | Append-only, gap-free per-match log `(match_id, seq)`: kills, reports, votes, sabotage, tasks and more. |
| `chat_messages` | Lobby, meeting and ghost channels. A lobby message has no match and vice versa; length 1–100. |
| `user_stats` | Account totals. CHECKs keep wins ≤ games and games = crew games + Mimic games. |

### Consistency model

- **Lobby operations** are database-first and transactional. Joins lock the lobby row, so capacity and colour
  assignment are serialized even under concurrent joins.
- **Match start** inserts the match, its players and the lobby status change in one transaction.
- **Match end** writes the result, every player's outcome, every account's stats, the remaining events and the
  lobby reopen in **one transaction**, so stats can never be half-applied.
- **Live game state** (positions at 30 Hz, cooldowns) is authoritative in the room's process memory. A single
  thread processes each room's commands in order, so there are no races within a room. Persisting every position
  to SQL would add latency without adding correctness. In-game events are written to `match_events` in order,
  in batches about once a second, and re-queued if a write fails.

---

## Publishing

The game needs a **long-running server for WebSockets plus a PostgreSQL database**. Firebase Hosting can serve
the static client, but neither it nor Cloud Functions can hold WebSocket connections. The recommended setup:

1. **Database:** Cloud SQL for PostgreSQL 16 (or any managed Postgres: Neon, Supabase, RDS).
2. **Game server:** Cloud Run, using the included `Dockerfile`:

   ```bash
   gcloud run deploy driftwatch-server --source . --region us-central1 \
     --set-env-vars DATABASE_URL=postgres://USER:PASS@HOST:5432/driftwatch,ALLOWED_ORIGINS=https://YOUR-PROJECT.web.app \
     --session-affinity --min-instances 1 --max-instances 1 --timeout 3600
   ```

   Keep `max-instances 1` (see limitations below). `--timeout 3600` lets WebSocket connections live up to an hour.
   The container alone is a complete deployment: it serves the client too.
3. **Optional, Firebase Hosting for the client:** Build the client pointing WebSockets straight at Cloud Run,
   because Hosting rewrites do not proxy WebSockets:

   ```bash
   VITE_WS_URL=wss://driftwatch-server-XXXX.a.run.app/ws npm run build -w client
   cd deploy/firebase && firebase deploy --only hosting,firestore:rules,storage
   ```

   `deploy/firebase/firebase.json` rewrites `/api/**` to the Cloud Run service.
   `firestore.rules` and `storage.rules` **deny all access**. Driftwatch keeps no data in Firebase, and this stops
   the project's default Firestore or Storage from ever being used as an open database.

## Known limitations

- **Single process:** Rooms live in memory in one server process. A restart ends live games; the server closes
  them out cleanly in the database at boot. Running several instances would need routing by lobby code, which is
  not implemented.
- **Minigames:** A task's puzzle is solved in the browser. The server enforces the location and minimum time for
  each stage, but cannot verify the puzzle itself.
- **Kill range:** Checked against current server positions. There is no latency rewind.
- **Accounts:** No password reset or email verification.
- **Browsers:** Verified in Chromium at 1280×720. Touch play (drag to walk) exists but has not been tuned for
  phones.
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client'
cat > 'client/index.html' <<'__DRIFTWATCH_END_OF_FILE__'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Driftwatch</title>
  <link rel="icon" href="/favicon.svg" />
  <link rel="stylesheet" href="/src/style.css" />
</head>
<body>
  <div id="frame">
    <div id="stage">
      <canvas id="world" width="1280" height="720"></canvas>
      <div id="ui"></div>
      <div id="overlay"></div>
      <div id="toasts"></div>
      <div id="netbanner" hidden></div>
    </div>
  </div>
  <script type="module" src="/src/main.ts"></script>
</body>
</html>
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client'
cat > 'client/package.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "name": "@driftwatch/client",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "scripts": { "dev": "vite", "build": "vite build", "preview": "vite preview" },
  "dependencies": { "@driftwatch/shared": "1.0.0" },
  "devDependencies": { "typescript": "^5.9.0", "vite": "^7.1.0" }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/public'
cat > 'client/public/favicon.svg' <<'__DRIFTWATCH_END_OF_FILE__'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><circle cx="16" cy="18" r="11" fill="#2fb5a6"/><circle cx="12" cy="16" r="3" fill="#fff"/><circle cx="20" cy="16" r="3" fill="#fff"/><circle cx="12.6" cy="16.4" r="1.4" fill="#10202c"/><circle cx="20.6" cy="16.4" r="1.4" fill="#10202c"/><line x1="16" y1="7" x2="16" y2="2" stroke="#10202c" stroke-width="1.6"/><circle cx="16" cy="2.5" r="2" fill="#ffd66b"/></svg>
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/audio'
cat > 'client/src/audio/sfx.ts' <<'__DRIFTWATCH_END_OF_FILE__'
// All sound is synthesised live with WebAudio — original cues, no samples.

let ctx: AudioContext | null = null;
let master: GainNode | null = null;
let musicGain: GainNode | null = null;
let alarm: { stop(): void } | null = null;
let music: { stop(): void } | null = null;

export function unlockAudio(): void {
  if (ctx) { void ctx.resume(); return; }
  ctx = new AudioContext();
  master = ctx.createGain(); master.gain.value = 0.55; master.connect(ctx.destination);
  musicGain = ctx.createGain(); musicGain.gain.value = 0.22; musicGain.connect(master);
}

function tone(freq: number, dur: number, o: { type?: OscillatorType; vol?: number; at?: number; slide?: number; dest?: AudioNode } = {}): void {
  if (!ctx || !master) return;
  const t = ctx.currentTime + (o.at ?? 0);
  const osc = ctx.createOscillator();
  const g = ctx.createGain();
  osc.type = o.type ?? 'sine';
  osc.frequency.setValueAtTime(freq, t);
  if (o.slide) osc.frequency.exponentialRampToValueAtTime(o.slide, t + dur);
  g.gain.setValueAtTime(0.0001, t);
  g.gain.exponentialRampToValueAtTime(o.vol ?? 0.3, t + 0.012);
  g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
  osc.connect(g); g.connect(o.dest ?? master);
  osc.start(t); osc.stop(t + dur + 0.02);
}

function noise(dur: number, o: { vol?: number; at?: number; freq?: number; q?: number } = {}): void {
  if (!ctx || !master) return;
  const t = ctx.currentTime + (o.at ?? 0);
  const buf = ctx.createBuffer(1, Math.max(1, Math.floor(ctx.sampleRate * dur)), ctx.sampleRate);
  const d = buf.getChannelData(0);
  for (let i = 0; i < d.length; i++) d[i] = Math.random() * 2 - 1;
  const src = ctx.createBufferSource(); src.buffer = buf;
  const f = ctx.createBiquadFilter(); f.type = 'bandpass'; f.frequency.value = o.freq ?? 1200; f.Q.value = o.q ?? 1;
  const g = ctx.createGain();
  g.gain.setValueAtTime(o.vol ?? 0.3, t); g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
  src.connect(f); f.connect(g); g.connect(master);
  src.start(t);
}

export const sfx = {
  click: () => tone(660, 0.06, { type: 'triangle', vol: 0.15 }),
  hover: () => tone(880, 0.03, { type: 'sine', vol: 0.05 }),
  join: () => { tone(523, 0.12, { type: 'triangle' }); tone(784, 0.16, { type: 'triangle', at: 0.08 }); },
  leave: () => { tone(523, 0.12, { type: 'triangle' }); tone(349, 0.18, { type: 'triangle', at: 0.08 }); },
  step: (alt: boolean) => noise(0.05, { vol: 0.07, freq: alt ? 520 : 440, q: 3 }),
  ghostStep: () => tone(1200 + Math.random() * 300, 0.08, { vol: 0.02 }),
  countdown: () => tone(880, 0.12, { type: 'square', vol: 0.08 }),
  taskStep: () => tone(988, 0.07, { type: 'triangle', vol: 0.18 }),
  taskDone: () => { [659, 784, 1047].forEach((f, i) => tone(f, 0.18, { type: 'triangle', at: i * 0.07, vol: 0.22 })); },
  taskFail: () => tone(220, 0.2, { type: 'sawtooth', vol: 0.12, slide: 160 }),
  kill: () => { noise(0.35, { vol: 0.5, freq: 300, q: 0.7 }); tone(140, 0.5, { type: 'sawtooth', vol: 0.35, slide: 45 }); tone(1800, 0.25, { type: 'square', vol: 0.08, slide: 400, at: 0.05 }); },
  bodyFound: () => { [0, 0.22, 0.44].forEach((at) => tone(740, 0.18, { type: 'square', vol: 0.18, at, slide: 520 })); },
  emergency: () => { for (let i = 0; i < 4; i++) { tone(600, 0.14, { type: 'square', vol: 0.16, at: i * 0.3 }); tone(900, 0.14, { type: 'square', vol: 0.16, at: i * 0.3 + 0.15 }); } },
  vote: () => { tone(392, 0.1, { type: 'triangle', vol: 0.2 }); tone(523, 0.12, { type: 'triangle', at: 0.07, vol: 0.2 }); },
  reveal: () => { tone(110, 1.6, { type: 'sawtooth', vol: 0.12 }); noise(1.4, { vol: 0.12, freq: 200, q: 0.5 }); },
  eject: () => { noise(1.8, { vol: 0.2, freq: 260, q: 0.6 }); tone(300, 2.2, { vol: 0.1, slide: 60 }); },
  vent: () => { noise(0.18, { vol: 0.3, freq: 2400, q: 2 }); tone(180, 0.15, { type: 'square', vol: 0.12, slide: 90 }); },
  door: () => { noise(0.25, { vol: 0.25, freq: 180, q: 1 }); tone(90, 0.3, { type: 'square', vol: 0.1 }); },
  fixed: () => { tone(523, 0.12, { type: 'triangle' }); tone(659, 0.12, { type: 'triangle', at: 0.1 }); tone(1047, 0.25, { type: 'triangle', at: 0.2 }); },
  victory: () => { [523, 659, 784, 1047, 1319].forEach((f, i) => tone(f, 0.5, { type: 'triangle', at: i * 0.14, vol: 0.2 })); },
  defeat: () => { [440, 415, 392, 262].forEach((f, i) => tone(f, 0.6, { type: 'sawtooth', at: i * 0.28, vol: 0.12 })); },
};

/** Two-tone wail while a critical sabotage runs. */
export function setAlarm(on: boolean): void {
  if (!on) { alarm?.stop(); alarm = null; return; }
  if (alarm || !ctx || !master) return;
  const osc = ctx.createOscillator(); const g = ctx.createGain(); const lfo = ctx.createOscillator(); const lfoGain = ctx.createGain();
  osc.type = 'square'; osc.frequency.value = 520; lfo.frequency.value = 1.4; lfoGain.gain.value = 160;
  lfo.connect(lfoGain); lfoGain.connect(osc.frequency);
  g.gain.value = 0.05; osc.connect(g); g.connect(master);
  osc.start(); lfo.start();
  alarm = { stop: () => { osc.stop(); lfo.stop(); } };
}

/** Slow ambient pad for menus and the lobby: a deep drone with a drifting fifth. */
export function setMusic(on: boolean): void {
  if (!on) { music?.stop(); music = null; return; }
  if (music || !ctx || !musicGain) return;
  const oscs = [55, 82.4, 110.0, 164.8].map((f, i) => {
    const o = ctx!.createOscillator(); const g = ctx!.createGain();
    o.type = i % 2 ? 'triangle' : 'sine'; o.frequency.value = f; o.detune.value = (i - 1.5) * 4;
    g.gain.value = 0.25 / (i + 1);
    const lfo = ctx!.createOscillator(); const lg = ctx!.createGain(); lfo.frequency.value = 0.05 + i * 0.03; lg.gain.value = 0.08 / (i + 1);
    lfo.connect(lg); lg.connect(g.gain);
    o.connect(g); g.connect(musicGain!); o.start(); lfo.start();
    return [o, lfo];
  }).flat();
  music = { stop: () => oscs.forEach((o) => o.stop()) };
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/clock.ts' <<'__DRIFTWATCH_END_OF_FILE__'
/** Server-synchronised clock. The Net layer keeps `offset` updated from ping samples. */
export const clock = { offset: 0, now: () => Date.now() + clock.offset };
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/main.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/minigames'
cat > 'client/src/minigames/index.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/net.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import type { ClientMsg, ServerMsg } from '@driftwatch/shared';

type Listener = (m: ServerMsg) => void;

/**
 * WebSocket wrapper: automatic reconnection with capped exponential backoff, hello-on-open, and an
 * NTP-style clock offset so server timestamps (timers, cooldowns) render exactly.
 */
export class Net {
  private ws: WebSocket | null = null;
  private listeners = new Set<Listener>();
  private retry = 0;
  private pingTimer: number | null = null;
  private samples: Array<{ rtt: number; offset: number }> = [];
  offset = 0; // serverNow ≈ Date.now() + offset
  rtt = 0;
  status: 'connecting' | 'open' | 'closed' | 'replaced' = 'connecting';
  onStatus: (s: Net['status']) => void = () => undefined;

  constructor(private token: () => string | null) {}

  connect(): void {
    const tok = this.token();
    if (!tok) return;
    this.setStatus('connecting');
    const proto = location.protocol === 'https:' ? 'wss' : 'ws';
    const url = (import.meta.env.VITE_WS_URL as string | undefined) ?? `${proto}://${location.host}/ws`;
    const ws = new WebSocket(url);
    this.ws = ws;
    ws.onopen = () => {
      this.retry = 0;
      ws.send(JSON.stringify({ t: 'hello', token: tok } satisfies ClientMsg));
      this.ping();
      this.pingTimer = window.setInterval(() => this.ping(), 2000);
    };
    ws.onmessage = (ev) => {
      const m = JSON.parse(ev.data as string) as ServerMsg;
      if (m.t === 'welcome') { this.offset = m.serverNow - Date.now(); this.setStatus('open'); }
      if (m.t === 'pong') this.onPong(m.c, m.s);
      for (const l of this.listeners) l(m);
    };
    ws.onclose = (ev) => {
      if (this.pingTimer) clearInterval(this.pingTimer);
      this.ws = null;
      if (ev.code === 4002) { this.setStatus('replaced'); return; } // opened in another tab: do not fight it
      if (ev.code === 4001) { this.setStatus('closed'); return; } // bad token: the app will re-auth
      this.setStatus('connecting');
      const delay = Math.min(8000, 300 * 2 ** this.retry++) + Math.random() * 200;
      window.setTimeout(() => this.connect(), delay);
    };
  }

  private setStatus(s: Net['status']): void { this.status = s; this.onStatus(s); }

  private ping(): void { this.send({ t: 'ping', c: Date.now() }); }
  private onPong(c: number, s: number): void {
    const now = Date.now();
    const rtt = now - c;
    this.samples.push({ rtt, offset: s - (c + rtt / 2) });
    if (this.samples.length > 8) this.samples.shift();
    const best = [...this.samples].sort((a, b) => a.rtt - b.rtt)[0]!; // lowest-latency sample is the most accurate
    this.offset = best.offset;
    this.rtt = rtt;
  }

  serverNow(): number { return Date.now() + this.offset; }

  send(m: ClientMsg): void { if (this.ws?.readyState === WebSocket.OPEN) this.ws.send(JSON.stringify(m)); }
  on(l: Listener): () => void { this.listeners.add(l); return () => this.listeners.delete(l); }
  reconnectNow(): void { this.ws?.close(); if (!this.ws) this.connect(); }
}

export async function api<T>(path: string, opts: { method?: string; body?: unknown; token?: string | null } = {}): Promise<T> {
  const base = (import.meta.env.VITE_API_URL as string | undefined) ?? '';
  const res = await fetch(`${base}${path}`, {
    method: opts.method ?? (opts.body ? 'POST' : 'GET'),
    headers: { ...(opts.body ? { 'content-type': 'application/json' } : {}), ...(opts.token ? { authorization: `Bearer ${opts.token}` } : {}) },
    body: opts.body ? JSON.stringify(opts.body) : undefined,
  });
  const j = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error((j as { error?: string }).error ?? `Request failed (${res.status})`);
  return j as T;
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/render'
cat > 'client/src/render/character.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/render'
cat > 'client/src/render/world.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/session.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { api } from './net.js';

const KEY = 'dw.token';

/** Holds the opaque session token in localStorage so a reload or a dropped connection resumes the same seat. */
export const session = {
  get token(): string | null { return localStorage.getItem(KEY); },
  async createGuest(name: string): Promise<void> {
    const r = await api<{ token: string }>('/api/session', { body: { name } });
    localStorage.setItem(KEY, r.token);
  },
  async login(username: string, password: string, name: string): Promise<void> {
    const r = await api<{ token: string }>('/api/login', { body: { username, password, name } });
    localStorage.setItem(KEY, r.token);
  },
  clear(): void { localStorage.removeItem(KEY); },
};
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/store.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import type {
  EjectionView, EndReason, GameSettings, LobbyState, LobbySummary, MeetingView, Phase, Role, RosterEntry, Snapshot, ServerMsg, MinigameId, SabotageKind,
} from '@driftwatch/shared';

export interface ChatLine { channel: 'lobby' | 'meeting' | 'ghost'; from: string; name: string; color: number; text: string; at: number }

/** Everything the client knows, exactly as the server last said it. Views only read from here. */
export interface Store {
  sessionId: string | null;
  name: string;
  username: string | null;
  lobbies: LobbySummary[];
  lobby: LobbyState | null;
  chat: ChatLine[];
  game: null | {
    role: Role;
    mimics: string[];
    roster: RosterEntry[];
    map: GameSettings['map'];
    settings: GameSettings;
    phase: Phase;
    phaseEndsAt: number | null;
    snaps: Snapshot[]; // recent snapshots, oldest first
    meeting: MeetingView | null;
    ejection: EjectionView | null;
    gameover: { winner: Role; reason: EndReason; roles: Record<string, Role>; roster: RosterEntry[] } | null;
    task: { taskId: string; stage: number; minigame: MinigameId; startedAt: number } | null;
    fix: { station: string; kind: SabotageKind; code?: string } | null;
    killedBy: string | null;
    killedAt: number;
    ventEvents: Array<{ duct: string; at: number }>;
  };
}

export const store: Store = { sessionId: null, name: '', username: null, lobbies: [], lobby: null, chat: [], game: null };

export function latestSnap(): Snapshot | null { const s = store.game?.snaps; return s && s.length ? s[s.length - 1]! : null; }

export function rosterEntry(id: string): RosterEntry | undefined {
  return store.game?.roster.find((r) => r.id === id) ?? store.game?.gameover?.roster.find((r) => r.id === id);
}

/** Pure reducer from server messages to the store. Returns the message kind for side-effect hooks. */
export function apply(m: ServerMsg): void {
  switch (m.t) {
    case 'welcome': store.sessionId = m.sessionId; store.name = m.name; store.username = m.username; break;
    case 'lobbies': store.lobbies = m.list; break;
    case 'lobby':
      if (!store.lobby || store.lobby.code !== m.state.code) store.chat = [];
      store.lobby = m.state;
      if (m.state.phase === 'lobby' && store.game && !store.game.gameover) store.game = null;
      break;
    case 'lobby.left': store.lobby = null; store.game = null; store.chat = []; break;
    case 'chat': store.chat.push(m); if (store.chat.length > 200) store.chat.shift(); break;
    case 'game.start': {
      const prev = store.game;
      store.game = {
        role: m.role, mimics: m.mimics, roster: m.roster, map: m.map, settings: m.settings, phase: prev?.phase ?? 'reveal', phaseEndsAt: prev?.phaseEndsAt ?? null,
        snaps: [], meeting: null, ejection: null, gameover: null, task: null, fix: null, killedBy: null, killedAt: 0, ventEvents: [],
      };
      store.chat = store.chat.filter((c) => c.channel === 'lobby');
      break;
    }
    case 'phase':
      if (m.phase === 'lobby') { store.game = null; break; }
      if (!store.game) break;
      store.game.phase = m.phase;
      store.game.phaseEndsAt = m.endsAt;
      if (m.roster.length) store.game.roster = m.roster;
      if (m.phase !== 'meeting') store.game.meeting = null;
      if (m.phase !== 'ejection') store.game.ejection = null;
      if (m.phase === 'meeting' || m.phase === 'ended') { store.game.task = null; store.game.fix = null; }
      if (m.phase === 'playing') store.chat = store.chat.filter((c) => c.channel !== 'meeting');
      break;
    case 'snap':
      if (!store.game) break;
      store.game.snaps.push(m);
      if (store.game.snaps.length > 30) store.game.snaps.shift();
      // server closed it (walked away, killed, sabotage resolved): close locally on the same frame
      if (store.game.task && m.you.activeTask !== store.game.task.taskId) store.game.task = null;
      if (store.game.fix && m.you.activeFix !== store.game.fix.station) store.game.fix = null;
      break;
    case 'meeting': if (store.game) store.game.meeting = m.meeting; break;
    case 'ejection': if (store.game) store.game.ejection = m.ejection; break;
    case 'killed': if (store.game) { store.game.killedBy = m.by; store.game.killedAt = performance.now(); store.game.task = null; store.game.fix = null; } break;
    case 'task.opened': if (store.game) store.game.task = { taskId: m.taskId, stage: m.stage, minigame: m.minigame, startedAt: m.startedAt }; break;
    case 'task.result': if (store.game) store.game.task = null; break;
    case 'fix.opened': if (store.game) store.game.fix = { station: m.station, kind: m.kind, ...(m.code ? { code: m.code } : {}) }; break;
    case 'gameover': if (store.game) { store.game.gameover = { winner: m.winner, reason: m.reason, roles: m.roles, roster: m.roster }; store.game.phase = 'ended'; store.game.task = null; store.game.fix = null; } break;
    case 'event': if (store.game && m.kind === 'vent') store.game.ventEvents.push({ duct: m.detail, at: performance.now() }); break;
    default: break;
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/style.css' <<'__DRIFTWATCH_END_OF_FILE__'
/* Driftwatch — a deep-sea palette: ink navy, teal glass, sodium amber for warnings. */
:root {
  --ink: #0b1622;
  --deep: #10202e;
  --panel: rgba(16, 32, 46, 0.94);
  --panel-edge: #2c5b6b;
  --glass: #1a3444;
  --teal: #4fd1c5;
  --teal-dim: #2b8f88;
  --amber: #ffc857;
  --red: #ff5d5d;
  --crew: #6fe3ff;
  --mimic: #ff4f6d;
  --text: #e7f3f5;
  --muted: #8aa7b2;
  --font: "Trebuchet MS", "Segoe UI", Verdana, "DejaVu Sans", system-ui, sans-serif;
}
* { box-sizing: border-box; }
html, body { margin: 0; height: 100%; background: #04080c; color: var(--text); font-family: var(--font); overflow: hidden; user-select: none; }
#frame { position: fixed; inset: 0; display: grid; place-items: center; }
#stage { position: relative; width: 1280px; height: 720px; transform-origin: center center; background: var(--ink); overflow: hidden; }
#world { position: absolute; inset: 0; display: block; }
#ui, #overlay { position: absolute; inset: 0; pointer-events: none; }
#ui > *, #overlay > * { pointer-events: auto; }
#toasts { position: absolute; top: 18px; left: 50%; transform: translateX(-50%); display: flex; flex-direction: column; gap: 8px; z-index: 50; pointer-events: none; }
.toast { background: var(--panel); border: 2px solid var(--red); padding: 10px 18px; border-radius: 12px; font-size: 16px; animation: toastIn .18s ease-out; }
.toast.info { border-color: var(--teal); }
@keyframes toastIn { from { opacity: 0; transform: translateY(-8px); } }
#netbanner { position: absolute; inset: 0; background: rgba(4, 8, 12, .78); display: grid; place-items: center; font-size: 26px; z-index: 60; }
#netbanner[hidden] { display: none; }
.spinner { width: 46px; height: 46px; border: 5px solid var(--glass); border-top-color: var(--teal); border-radius: 50%; animation: spin 0.9s linear infinite; margin: 0 auto 16px; }
@keyframes spin { to { transform: rotate(360deg); } }

button { font-family: var(--font); cursor: pointer; }
.btn { background: var(--glass); color: var(--text); border: 2px solid var(--panel-edge); border-radius: 12px; padding: 10px 20px; font-size: 18px; font-weight: 700; letter-spacing: .5px; transition: background .12s, border-color .12s, transform .06s; }
.btn:hover:not(:disabled) { background: #22475a; border-color: var(--teal); }
.btn:active:not(:disabled) { transform: translateY(1px); }
.btn:disabled { opacity: .4; cursor: not-allowed; }
.btn.primary { background: var(--teal-dim); border-color: var(--teal); }
.btn.primary:hover:not(:disabled) { background: #36a69e; }
.btn.danger { border-color: var(--red); }
.btn.small { font-size: 14px; padding: 6px 12px; border-radius: 9px; }
input, select { font-family: var(--font); background: var(--deep); color: var(--text); border: 2px solid var(--panel-edge); border-radius: 10px; padding: 9px 12px; font-size: 18px; outline: none; }
input:focus, select:focus { border-color: var(--teal); }
.panel { background: var(--panel); border: 2px solid var(--panel-edge); border-radius: 18px; box-shadow: 0 10px 40px rgba(0,0,0,.45); }
h1, h2, h3 { margin: 0; }
.muted { color: var(--muted); }
.err { color: var(--red); min-height: 22px; font-size: 15px; }

/* ---------- menu ---------- */
.menu { position: absolute; inset: 0; display: grid; grid-template-columns: 1fr 1fr; align-items: center; padding: 0 80px; background: radial-gradient(ellipse at 30% 40%, #173646 0%, #0b1622 60%, #060c12 100%); }
.title { font-size: 76px; font-weight: 900; letter-spacing: 4px; color: var(--teal); text-shadow: 0 4px 0 #0e4a4a, 0 0 30px rgba(79,209,197,.35); }
.subtitle { font-size: 20px; color: var(--muted); margin-top: 6px; }
.menu-col { display: flex; flex-direction: column; gap: 14px; width: 420px; justify-self: end; }
.menu-col .row { display: flex; gap: 10px; }
.menu-col .row > * { flex: 1; }
.codebox { text-transform: uppercase; letter-spacing: 6px; font-size: 26px; text-align: center; font-weight: 800; }
.lobbylist { height: 300px; overflow-y: auto; display: flex; flex-direction: column; gap: 8px; padding: 10px; }
.lobbyrow { display: grid; grid-template-columns: 1fr auto auto; gap: 14px; align-items: center; padding: 10px 14px; background: var(--deep); border-radius: 10px; border: 2px solid transparent; cursor: pointer; }
.lobbyrow:hover { border-color: var(--teal); }
.empty { text-align: center; color: var(--muted); padding: 40px 10px; }
.modal-back { position: absolute; inset: 0; background: rgba(2,6,10,.72); display: grid; place-items: center; z-index: 40; }
.modal { padding: 26px 30px; min-width: 460px; display: flex; flex-direction: column; gap: 14px; }
.tabs { display: flex; gap: 8px; }
.tabs .btn.active { border-color: var(--teal); background: #22475a; }

/* ---------- lobby ---------- */
.lobby { position: absolute; inset: 0; display: grid; grid-template-columns: 300px 1fr 330px; gap: 16px; padding: 16px; background: linear-gradient(#0d1b27, #0a141d); }
.lobby .col { display: flex; flex-direction: column; gap: 12px; min-height: 0; }
.codecard { padding: 14px 18px; text-align: center; }
.codecard .code { font-size: 40px; font-weight: 900; letter-spacing: 8px; color: var(--amber); cursor: pointer; }
.players { flex: 1; overflow-y: auto; padding: 10px; display: flex; flex-direction: column; gap: 6px; }
.prow { display: grid; grid-template-columns: 40px 1fr auto; align-items: center; gap: 10px; padding: 4px 8px; border-radius: 10px; background: var(--deep); }
.prow canvas { width: 40px; height: 40px; }
.prow .tag { font-size: 12px; padding: 2px 6px; border-radius: 6px; background: var(--amber); color: #2b1d00; font-weight: 800; }
.prow .off { opacity: .45; }
.prow .acts { display: flex; gap: 4px; }
.dock { position: relative; border-radius: 18px; overflow: hidden; }
.dock canvas { width: 100%; height: 100%; display: block; }
.dock .startbar { position: absolute; left: 0; right: 0; bottom: 16px; display: flex; justify-content: center; gap: 12px; align-items: center; }
.countdown { font-size: 64px; font-weight: 900; color: var(--amber); text-shadow: 0 3px 0 #5a3d00; }
.settings { flex: 1; overflow-y: auto; padding: 12px 14px; display: flex; flex-direction: column; gap: 6px; }
.setrow { display: grid; grid-template-columns: 1fr 150px; align-items: center; gap: 8px; font-size: 15px; }
.setrow .ctl { display: grid; grid-template-columns: 30px 1fr 30px; align-items: center; text-align: center; }
.setrow .ctl button { background: var(--glass); color: var(--text); border: 1px solid var(--panel-edge); border-radius: 7px; height: 26px; font-weight: 900; }
.setrow .ctl button:disabled { opacity: .3; }
.setrow .val { font-weight: 700; }
.cosmetics { padding: 12px; display: flex; flex-direction: column; gap: 10px; }
.swatches { display: grid; grid-template-columns: repeat(8, 1fr); gap: 6px; }
.swatch { width: 30px; height: 30px; border-radius: 50%; border: 3px solid transparent; cursor: pointer; }
.swatch.sel { border-color: #fff; }
.swatch.taken { opacity: .25; cursor: not-allowed; }
.chips { display: flex; flex-wrap: wrap; gap: 5px; }
.chip { font-size: 12px; padding: 4px 8px; border-radius: 8px; background: var(--deep); border: 2px solid var(--panel-edge); color: var(--text); }
.chip.sel { border-color: var(--teal); }

/* ---------- chat ---------- */
.chat { display: flex; flex-direction: column; min-height: 0; padding: 10px; gap: 8px; }
.chatlog { flex: 1; overflow-y: auto; display: flex; flex-direction: column; gap: 6px; font-size: 15px; }
.chatmsg { display: grid; grid-template-columns: 26px 1fr; gap: 8px; align-items: start; }
.chatmsg .dot { width: 22px; height: 22px; border-radius: 50%; margin-top: 2px; }
.chatmsg .who { font-weight: 800; font-size: 13px; color: var(--muted); }
.chatmsg.ghost .who::after { content: " · ghost"; color: #9fb7ff; }
.chatmsg .body { word-break: break-word; }
.chatform { display: flex; gap: 6px; }
.chatform input { flex: 1; min-width: 0; font-size: 15px; padding: 7px 10px; }

/* ---------- HUD ---------- */
.hud-tasks { position: absolute; left: 14px; top: 14px; width: 300px; padding: 10px 12px; font-size: 14px; }
.taskbar { height: 18px; background: #0a141c; border: 2px solid var(--panel-edge); border-radius: 9px; overflow: hidden; margin-bottom: 8px; }
.taskbar > div { height: 100%; background: linear-gradient(90deg, #3fbfae, #7ff0c5); transition: width .4s ease; }
.tasklist .t { padding: 2px 0; }
.tasklist .t.done { color: #7ff0c5; text-decoration: line-through; opacity: .8; }
.tasklist .t.partial { color: var(--amber); }
.tasklist .alert { color: var(--red); font-weight: 800; animation: blink 1s steps(2) infinite; }
@keyframes blink { 50% { opacity: .35; } }
.hud-actions { position: absolute; right: 16px; bottom: 16px; display: grid; grid-template-columns: repeat(3, 96px); gap: 10px; }
.act { width: 96px; height: 96px; border-radius: 22px; border: 3px solid var(--panel-edge); background: var(--panel); color: var(--text); display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 2px; font-size: 13px; font-weight: 800; position: relative; letter-spacing: .5px; }
.act svg { width: 46px; height: 46px; }
.act:disabled { opacity: .32; cursor: default; }
.act.kill:not(:disabled) { border-color: var(--mimic); }
.act.report:not(:disabled) { border-color: var(--amber); }
.act .cd { position: absolute; inset: 0; display: grid; place-items: center; font-size: 40px; font-weight: 900; background: rgba(0,0,0,.45); border-radius: 19px; }
.act .key { position: absolute; top: 4px; right: 7px; font-size: 11px; color: var(--muted); }
.hud-top { position: absolute; right: 16px; top: 14px; display: flex; gap: 8px; }
.alarm { position: absolute; left: 50%; top: 70px; transform: translateX(-50%); font-size: 26px; font-weight: 900; color: var(--red); text-shadow: 0 2px 0 #300; animation: blink 1s steps(2) infinite; pointer-events: none; }
.redpulse { position: absolute; inset: 0; pointer-events: none; box-shadow: inset 0 0 120px 30px rgba(255, 40, 40, .55); animation: pulse 1.2s ease-in-out infinite; }
@keyframes pulse { 50% { box-shadow: inset 0 0 60px 10px rgba(255, 40, 40, .15); } }
.rolehint { position: absolute; left: 50%; bottom: 18px; transform: translateX(-50%); font-size: 14px; color: var(--muted); pointer-events: none; }

/* ---------- full-screen panels (map, sabotage, consoles, minigames) ---------- */
.sheet-back { position: absolute; inset: 0; background: rgba(2, 6, 10, .62); display: grid; place-items: center; z-index: 20; }
.sheet { position: relative; padding: 20px; }
.sheet .close { position: absolute; top: -16px; right: -16px; width: 40px; height: 40px; border-radius: 50%; background: var(--red); color: #fff; border: 3px solid #fff; font-size: 20px; font-weight: 900; z-index: 2; }
.mg { width: 640px; height: 460px; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 16px; }
.mg h3 { font-size: 22px; color: var(--teal); }
.mg .note { color: var(--muted); font-size: 14px; }

/* ---------- meeting ---------- */
.meeting { position: absolute; inset: 0; background: radial-gradient(circle at 50% 30%, #1b3a4c, #08121a); display: grid; grid-template-columns: 1fr 340px; gap: 16px; padding: 22px; }
.tablet { padding: 18px 22px; display: flex; flex-direction: column; gap: 12px; }
.tablet header { display: flex; justify-content: space-between; align-items: center; }
.tablet header h2 { font-size: 30px; color: var(--teal); }
.vgrid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.vcard { display: grid; grid-template-columns: 56px 1fr auto; align-items: center; gap: 10px; padding: 8px 12px; background: var(--deep); border: 3px solid transparent; border-radius: 14px; min-height: 70px; position: relative; }
.vcard.clickable { cursor: pointer; }
.vcard.clickable:hover { border-color: var(--teal); }
.vcard.dead { opacity: .5; }
.vcard.dead::after { content: ""; position: absolute; inset: 8px; background: linear-gradient(45deg, transparent 47%, var(--red) 47%, var(--red) 53%, transparent 53%); pointer-events: none; }
.vcard.me .name { color: var(--amber); }
.vcard .name { font-weight: 800; font-size: 18px; }
.vcard .voted { font-size: 12px; font-weight: 900; color: #2b1d00; background: var(--amber); padding: 2px 6px; border-radius: 6px; }
.vcard .megaphone { font-size: 12px; color: var(--amber); }
.vcard .tally { display: flex; gap: 3px; flex-wrap: wrap; grid-column: 1 / -1; min-height: 0; }
.vote-dot { width: 16px; height: 16px; border-radius: 50%; border: 2px solid #0008; }
.confirm { display: flex; gap: 6px; }
.timer { font-size: 18px; color: var(--muted); }
.skiprow { display: flex; align-items: center; gap: 12px; }
.intro { position: absolute; inset: 0; display: grid; place-items: center; background: rgba(0,0,0,.75); z-index: 30; }
.intro .big { font-size: 84px; font-weight: 900; letter-spacing: 6px; animation: slam .35s cubic-bezier(.2, 1.6, .4, 1); }
@keyframes slam { from { transform: scale(2.4); opacity: 0; } }

/* ---------- reveal / ejection / game over ---------- */
.fullscreen { position: absolute; inset: 0; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 18px; background: #04080c; z-index: 30; }
.fullscreen .big { font-size: 96px; font-weight: 900; letter-spacing: 6px; }
.fullscreen canvas { width: 1280px; height: 360px; }
.typed { font-size: 32px; font-weight: 700; min-height: 44px; }
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/ui'
cat > 'client/src/ui/dom.ts' <<'__DRIFTWATCH_END_OF_FILE__'
/** Tiny DOM helper: h('div.cls#id', {attrs}, ...children). Text children are escaped by construction. */
export function h<K extends keyof HTMLElementTagNameMap>(sel: K | `${K}.${string}` | `${K}#${string}`, attrs: Record<string, unknown> | null = null, ...kids: Array<Node | string | null | undefined | false>): HTMLElementTagNameMap[K] {
  const [tagAndId, ...classes] = sel.split('.');
  const [tag, id] = tagAndId!.split('#');
  const e = document.createElement(tag as K);
  if (id) e.id = id;
  if (classes.length) e.className = classes.join(' ');
  if (attrs) for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k.startsWith('on') && typeof v === 'function') (e as unknown as Record<string, unknown>)[k.toLowerCase()] = v;
    else if (k === 'style') e.style.cssText = String(v);
    else if (k in e && typeof v !== 'string') (e as unknown as Record<string, unknown>)[k] = v;
    else e.setAttribute(k, v === true ? '' : String(v));
  }
  for (const k of kids) if (k !== null && k !== undefined && k !== false) e.append(k);
  return e;
}

export function toast(msg: string, kind: 'error' | 'info' = 'error'): void {
  const box = document.getElementById('toasts')!;
  const t = h('div.toast', null, msg);
  if (kind === 'info') t.classList.add('info');
  box.append(t);
  while (box.children.length > 3) box.firstElementChild!.remove();
  setTimeout(() => t.remove(), 3500);
}

export const ICONS = {
  use: '<svg viewBox="0 0 48 48"><path d="M14 22v-8a4 4 0 0 1 8 0v8m0-4a4 4 0 0 1 8 0v4m0-2a4 4 0 0 1 8 0v10c0 7-5 12-12 12h-2c-5 0-8-2-11-6l-5-8a3 3 0 0 1 5-3l3 3V22" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  report: '<svg viewBox="0 0 48 48"><path d="M8 20h8l16-10v28L16 28H8z" fill="currentColor"/><path d="M36 16c3 2 4 5 4 8s-1 6-4 8" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round"/></svg>',
  kill: '<svg viewBox="0 0 48 48"><circle cx="24" cy="24" r="16" fill="none" stroke="currentColor" stroke-width="3"/><path d="M24 4v12M24 32v12M4 24h12M32 24h12" stroke="currentColor" stroke-width="3"/><circle cx="24" cy="24" r="4" fill="currentColor"/></svg>',
  sabotage: '<svg viewBox="0 0 48 48"><path d="M24 4 44 40H4z" fill="none" stroke="currentColor" stroke-width="3" stroke-linejoin="round"/><path d="M24 17v11" stroke="currentColor" stroke-width="4" stroke-linecap="round"/><circle cx="24" cy="34" r="2.5" fill="currentColor"/></svg>',
  vent: '<svg viewBox="0 0 48 48"><rect x="6" y="12" width="36" height="24" rx="3" fill="none" stroke="currentColor" stroke-width="3"/><path d="M12 19h24M12 24h24M12 29h24" stroke="currentColor" stroke-width="3"/></svg>',
  map: '<svg viewBox="0 0 48 48"><path d="M6 12l12-5 12 5 12-5v29l-12 5-12-5-12 5z" fill="none" stroke="currentColor" stroke-width="3" stroke-linejoin="round"/><path d="M18 7v29M30 12v29" stroke="currentColor" stroke-width="3"/></svg>',
};

export function iconBtn(cls: string, icon: keyof typeof ICONS, label: string, key: string, onClick: () => void): HTMLButtonElement {
  const b = h('button.act', { onclick: onClick });
  b.classList.add(cls);
  b.innerHTML = `${ICONS[icon]}<span>${label}</span><span class="key">${key}</span>`;
  return b;
}

export function fmtTime(ms: number): string { return String(Math.max(0, Math.ceil(ms / 1000))); }
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/ui'
cat > 'client/src/ui/game.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src/ui'
cat > 'client/src/ui/screens.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client/src'
cat > 'client/src/vite-env.d.ts' <<'__DRIFTWATCH_END_OF_FILE__'
/// <reference types="vite/client" />
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client'
cat > 'client/tsconfig.json' <<'__DRIFTWATCH_END_OF_FILE__'
{ "extends": "../tsconfig.base.json", "compilerOptions": { "lib": ["ES2022", "DOM", "DOM.Iterable"], "declaration": false, "noEmit": true }, "include": ["src"] }
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'client'
cat > 'client/vite.config.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { defineConfig } from 'vite';
export default defineConfig({
  server: { port: 5173, proxy: { '/api': 'http://localhost:8080', '/ws': { target: 'ws://localhost:8080', ws: true } } },
  build: { target: 'es2022', outDir: 'dist' },
});
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'deploy/firebase'
cat > 'deploy/firebase/firebase.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "hosting": {
    "public": "../../client/dist",
    "ignore": ["firebase.json", "**/.*"],
    "rewrites": [
      { "source": "/api/**", "run": { "serviceId": "driftwatch-server", "region": "us-central1" } },
      { "source": "**", "destination": "/index.html" }
    ],
    "headers": [
      { "source": "/assets/**", "headers": [{ "key": "Cache-Control", "value": "public, max-age=31536000, immutable" }] },
      { "source": "**", "headers": [{ "key": "X-Content-Type-Options", "value": "nosniff" }, { "key": "Referrer-Policy", "value": "no-referrer" }] }
    ]
  },
  "firestore": { "rules": "firestore.rules" },
  "storage": { "rules": "storage.rules" }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'deploy/firebase'
cat > 'deploy/firebase/firestore.rules' <<'__DRIFTWATCH_END_OF_FILE__'
rules_version = '2';
// Driftwatch stores nothing in Firestore: all game data lives in PostgreSQL behind the game server.
// Deny every client read and write so the project's Firestore can never be used as an open database.
service cloud.firestore {
  match /databases/{database}/documents {
    match /{document=**} {
      allow read, write: if false;
    }
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'deploy/firebase'
cat > 'deploy/firebase/storage.rules' <<'__DRIFTWATCH_END_OF_FILE__'
rules_version = '2';
// Driftwatch does not use Cloud Storage. Deny all client access.
service firebase.storage {
  match /b/{bucket}/o {
    match /{allPaths=**} {
      allow read, write: if false;
    }
  }
}
__DRIFTWATCH_END_OF_FILE__
cat > 'docker-compose.yml' <<'__DRIFTWATCH_END_OF_FILE__'
services:
  postgres:
    image: postgres:16
    environment:
      POSTGRES_USER: driftwatch
      POSTGRES_PASSWORD: driftwatch
      POSTGRES_DB: driftwatch
    ports: ["5432:5432"]
    volumes: ["pgdata:/var/lib/postgresql/data"]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U driftwatch"]
      interval: 2s
      retries: 20
volumes:
  pgdata:
__DRIFTWATCH_END_OF_FILE__
cat > 'package-lock.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "name": "driftwatch",
  "version": "1.0.0",
  "lockfileVersion": 3,
  "requires": true,
  "packages": {
    "": {
      "name": "driftwatch",
      "version": "1.0.0",
      "workspaces": [
        "shared",
        "server",
        "client"
      ]
    },
    "client": {
      "name": "@driftwatch/client",
      "version": "1.0.0",
      "dependencies": {
        "@driftwatch/shared": "1.0.0"
      },
      "devDependencies": {
        "typescript": "^5.9.0",
        "vite": "^7.1.0"
      }
    },
    "node_modules/@driftwatch/client": {
      "resolved": "client",
      "link": true
    },
    "node_modules/@driftwatch/server": {
      "resolved": "server",
      "link": true
    },
    "node_modules/@driftwatch/shared": {
      "resolved": "shared",
      "link": true
    },
    "node_modules/@esbuild/aix-ppc64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/aix-ppc64/-/aix-ppc64-0.28.2.tgz",
      "integrity": "sha512-XExcO+dvLKvVtNTibSTBej1NCAbaGhWn9Ww1ZPx80qsahhPFe/8jgWP0IchNe0F3HwkU7n8ejhH8bjonqht8mQ==",
      "cpu": [
        "ppc64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "aix"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/android-arm": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/android-arm/-/android-arm-0.28.2.tgz",
      "integrity": "sha512-kXXoiPVVGQcnIYGOeaovwOURpniDBpSq4A03qkQ+BMQqtGG6HYap3xne9C1O1yo4TR3qxlCX5IqqmX6fFo2Lqg==",
      "cpu": [
        "arm"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/android-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/android-arm64/-/android-arm64-0.28.2.tgz",
      "integrity": "sha512-5YfKeeI8qWfBZIX+u2xZC3Zlb3Os/gLS2sbEKM+I4ZOcsWmHS2WLysCcQZDAFRslDUU5Oiq44gf6PYN1vGwG5A==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/android-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/android-x64/-/android-x64-0.28.2.tgz",
      "integrity": "sha512-O387ite7SzUyCcy3JQX4P4bLtEA7bLLkx+esve5JHnyYfNTxcVpXZo9jhdB0lTKN44gztELTdU7nS8Nr16Fs1Q==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/darwin-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/darwin-arm64/-/darwin-arm64-0.28.2.tgz",
      "integrity": "sha512-n4KqkOQrraxHJcgjM1RvwbigfQKIKJVpM7xp+KsxiyUSrRdIXnt73VhrPAx0fV44hgfmIVKjxMN9J1t5jySVkw==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "darwin"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/darwin-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/darwin-x64/-/darwin-x64-0.28.2.tgz",
      "integrity": "sha512-uq6suIWYP37qzGddBKPw5QEQPi6HiLGsO7UmkpfyaYNQ3D+rN6w6WfwH+nuqcGXWvawGwxOEroO4YGnFh95azw==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "darwin"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/freebsd-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/freebsd-arm64/-/freebsd-arm64-0.28.2.tgz",
      "integrity": "sha512-n+I0BTSRIoy+d6RPKnEVwql5UwBJolytvY4mAOIEJorKlqgPII8ix6slVVrfZ5Tnj7glIZvloylbB/EJPMWEXw==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "freebsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/freebsd-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/freebsd-x64/-/freebsd-x64-0.28.2.tgz",
      "integrity": "sha512-78XJTJkvPs0kz2w61301PJjXl4g7q3JqiYMZ/M/yVI73EHBrCRTgkhu9oqG7vPqq+a/yadEW8aD+agKlk5xrmg==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "freebsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-arm": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-arm/-/linux-arm-0.28.2.tgz",
      "integrity": "sha512-XlDnu2q5yoqems+xay6wSAcg9DDD7K9RLKZEBOMZm3ckNpJBvOX20tSfby8KfrrhINDyv9V2YVZKY/SpoGJI8w==",
      "cpu": [
        "arm"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-arm64/-/linux-arm64-0.28.2.tgz",
      "integrity": "sha512-pW4AC0P3it8c7do9MVM4p51FzHzdM/TZrerurgRcHJ2WTa1VQ1CIq18xncfpBJw4ojkiZZrKW2yIBWBP92j6Ug==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-ia32": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-ia32/-/linux-ia32-0.28.2.tgz",
      "integrity": "sha512-CYbnj78HsIeA+DhgUKgFCfvNsTHFhMMrinUrMZpDXJXKN8T3XViTZ/+wtHeVxEWY8ewSzTFN+nRmSwO2tZaLUQ==",
      "cpu": [
        "ia32"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-loong64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-loong64/-/linux-loong64-0.28.2.tgz",
      "integrity": "sha512-buwkd8nsph4R+ajRvw0qM5Hja/TXQow3ptzWO2EbG/cqcIkHloRrdlBtQlshyYGTNFvfkfJ5tpPLVkY4DtsPfQ==",
      "cpu": [
        "loong64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-mips64el": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-mips64el/-/linux-mips64el-0.28.2.tgz",
      "integrity": "sha512-ZVykbDyk7519VwiNb9Lcj9m8XM6v5V9uKPvrEMkkEedVewf+0itkhahp4HDpgERXhwLRpWFypsGbG/J8s0QjJA==",
      "cpu": [
        "mips64el"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-ppc64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-ppc64/-/linux-ppc64-0.28.2.tgz",
      "integrity": "sha512-CAXl+Dtd9UUuJd8pKKdwh6MLm3MUMiqMPmhZ3tTSXPqfyQ3vDl6R5hZdZ/kYojK4ofXtdfSv1tFq8XzWx3heNQ==",
      "cpu": [
        "ppc64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-riscv64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-riscv64/-/linux-riscv64-0.28.2.tgz",
      "integrity": "sha512-GeXCej4IQtU1B+QlDV8W/RRvbzI3O/Stss+/bCXv4lZls5WGRtu2a+3JkA3i4qIUlMXpcHebWpF8AkJhATowuA==",
      "cpu": [
        "riscv64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-s390x": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-s390x/-/linux-s390x-0.28.2.tgz",
      "integrity": "sha512-3H1weTYZPxt/WOhByszQZybS9w5lKzUn1FDMsgEChbHWQwHYQQRfBxgCcZvPhjHfKyJjIievvMmEUawJrdY9Dg==",
      "cpu": [
        "s390x"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/linux-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/linux-x64/-/linux-x64-0.28.2.tgz",
      "integrity": "sha512-4xTZr1FUmSoQW4XIWmit3tzQrUTZM+N3P0XV8xROKYF50XfI7xeO90+1bZvNwxIufQ9hDQVRJH5YhgPVF8A/HQ==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/netbsd-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/netbsd-arm64/-/netbsd-arm64-0.28.2.tgz",
      "integrity": "sha512-sSATRjPeDBg3pdgHoQfoYBob11Kk1FGa9lui5RIHZCoCkJa9QKlvl3/vKz2usCmYYjs7ymJR/2Nnsqe+Hjt5nw==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "netbsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/netbsd-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/netbsd-x64/-/netbsd-x64-0.28.2.tgz",
      "integrity": "sha512-lqnzCV+mM0gIADaKihiCg6ifgfU2L3h5E33rNQBN1Y4MaVGnzryzmvvf7UHxprpQdE8hpqLolJ9Rl+SkIRDpyw==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "netbsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/openbsd-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/openbsd-arm64/-/openbsd-arm64-0.28.2.tgz",
      "integrity": "sha512-AL2qJILH7lNjrDmCQDvdxMfAUIv8KMNZOvrwAQ8i8//ntL9FflhOyMJ8OZSMBb8/AWXe3/5v5S20y3zCoZWKoQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "openbsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/openbsd-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/openbsd-x64/-/openbsd-x64-0.28.2.tgz",
      "integrity": "sha512-QtiuPytchRyC4rwUKhexJdQKvDuZ6hWloi3igqPQNUJCS1/v9EiO3UTOXR6A3FoMo4fnAKbWJdqaIwhOzh8qEw==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "openbsd"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/openharmony-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/openharmony-arm64/-/openharmony-arm64-0.28.2.tgz",
      "integrity": "sha512-WkhYDmpTjLvGlScA1rwjRUmhl4k8oXR3cIbtqWmELgU/dFeHHlEllxDvdWcNJV9rbzCexB5vz8gtNewWLgCT7Q==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "openharmony"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/sunos-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/sunos-x64/-/sunos-x64-0.28.2.tgz",
      "integrity": "sha512-GPMSkTOtMnv2U2F8gxe4Io6qmVs+YKyp832Etqqxr0hFngmXQ3rzwytelm3GIn7T4VviRUlf3sOgBOiTdvaf7g==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "sunos"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/win32-arm64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/win32-arm64/-/win32-arm64-0.28.2.tgz",
      "integrity": "sha512-PIhhEkE9uPBleRBrQEJpUn7MBnibZzbGzYWPmY3x+YoVg/95zbjB4CxPPOQ8l5tYYM4mMaCthF8/1DIfBQQyWQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/win32-ia32": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/win32-ia32/-/win32-ia32-0.28.2.tgz",
      "integrity": "sha512-YmJbfTlvU7Sdn9BB+4PRES4oB6pxgS37MAONj+hBr/cpXS1aBPKXxNnDbu+QCWPj0o9dgyxeq79g6c5P8KeuYA==",
      "cpu": [
        "ia32"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@esbuild/win32-x64": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/@esbuild/win32-x64/-/win32-x64-0.28.2.tgz",
      "integrity": "sha512-5ebpxr3nWMzrL/rnUI755Jkuee0bHL/Gq0WTF9lvcpv73wAp5eu8MfBUgWK9bhWvZjj7yX8etf/8tI8Ney695g==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ],
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/@jridgewell/sourcemap-codec": {
      "version": "1.6.0",
      "resolved": "https://registry.npmjs.org/@jridgewell/sourcemap-codec/-/sourcemap-codec-1.6.0.tgz",
      "integrity": "sha512-T7jf+5zgsZHwNJ4lvQ7/aezbyk0nNX+zJVWpmHA7VYsEx7a7qr5Rg5IbtJFqkgze5Y2sruq1RUY8Q837Od7iFw==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/@rollup/rollup-android-arm-eabi": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-android-arm-eabi/-/rollup-android-arm-eabi-4.71.1.tgz",
      "integrity": "sha512-fjrqCsxCK3mDnavo+hryrEbNpQFq2OzxPdYRPbJMnZ6462VKyv2Y+z8fWh/CZq+ET/vFmluDCRn8qkxt3ZpPUQ==",
      "cpu": [
        "arm"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ]
    },
    "node_modules/@rollup/rollup-android-arm64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-android-arm64/-/rollup-android-arm64-4.71.1.tgz",
      "integrity": "sha512-iKhyIycmVFTY0brmT7Ht/LzO4yUQQdKowWI7CXpjGXX4RmD7NpifO158LbEneDuOKVnjXCxbBahuNV/CG+oAdg==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ]
    },
    "node_modules/@rollup/rollup-android-x64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-android-x64/-/rollup-android-x64-4.71.1.tgz",
      "integrity": "sha512-73+KsBIRg5Q7C8G88LV4kyj5ZNKBa7iUim2/GwcsH3rCUIlDQSORU9DfPvjx2NZhVB1fQBoTxrVOUigS3jcjiQ==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "android"
      ]
    },
    "node_modules/@rollup/rollup-darwin-arm64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-darwin-arm64/-/rollup-darwin-arm64-4.71.1.tgz",
      "integrity": "sha512-FHyAoBKingANmbD/b0Wjq9MxK4oy3x2j/0ewMthgyG06A44gb7h+BZIVw34hmSvlJdmjxYUWgHfqYSSzw6fqRQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "darwin"
      ]
    },
    "node_modules/@rollup/rollup-darwin-x64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-darwin-x64/-/rollup-darwin-x64-4.71.1.tgz",
      "integrity": "sha512-wliuy7lnWh/x108qibnsa/5uRLKSFUhglV9AKMl8yHCzTpINbj95QjfJXSzsWhrTQQj8mA82lBRukQazRxv3mA==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "darwin"
      ]
    },
    "node_modules/@rollup/rollup-freebsd-arm64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-freebsd-arm64/-/rollup-freebsd-arm64-4.71.1.tgz",
      "integrity": "sha512-/xJZcBAzP+H60LJ4OjZDvsGUoPsDvGgLsabetXTxyiE7uyPSFEM58A0wCQVIWCBL3093xqQ3WQ+m0tVl4PvdrA==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "freebsd"
      ]
    },
    "node_modules/@rollup/rollup-freebsd-x64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-freebsd-x64/-/rollup-freebsd-x64-4.71.1.tgz",
      "integrity": "sha512-NteDe2ZJQTNr9zGYnHn/RleLshjjlMp0/aaz9T7PTAl3KnDRx42iSXWqRZrDwJds05y9W3XnaqDii8sox/GAVQ==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "freebsd"
      ]
    },
    "node_modules/@rollup/rollup-linux-arm-gnueabihf": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-arm-gnueabihf/-/rollup-linux-arm-gnueabihf-4.71.1.tgz",
      "integrity": "sha512-b3Ac6ceH7MONNLygO0hFACEfm+t4hfquu3Qo9i+Bq34l0Gg1zffBdcut639wx4UhISLnzr+wAN3BmmsWSJcYXw==",
      "cpu": [
        "arm"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-arm-musleabihf": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-arm-musleabihf/-/rollup-linux-arm-musleabihf-4.71.1.tgz",
      "integrity": "sha512-ehe7bdOI3lF+t0A1MBfKmfJeB1MsA/+iu7NIGwijFRxfXHD018sfnpTSczhlejfeD5gor40jmgxveBdoaXxL4w==",
      "cpu": [
        "arm"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-arm64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-arm64-gnu/-/rollup-linux-arm64-gnu-4.71.1.tgz",
      "integrity": "sha512-6Iwen4xKerrzWHUwwyxIERx8YiPce3KXD0buLNrhyx+ErEFBXS7B/c3sMA5q6C2LBy+Qh3G7SgN7wbWgN5QiOQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-arm64-musl": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-arm64-musl/-/rollup-linux-arm64-musl-4.71.1.tgz",
      "integrity": "sha512-NA+pAfbiFwYlME7qE/BHKWht7/y3wCxpkwSmiJ5OW2+Ofux2hY0smWbSye42Dby8CggXHIDzghUfcI3cvjtSbg==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-loong64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-loong64-gnu/-/rollup-linux-loong64-gnu-4.71.1.tgz",
      "integrity": "sha512-uJxkfNn9TprNzxdvn1E/0oaYzpAkeu9EfIGK6wsAiZj13Xc0neV3/pyBfGkXfF/Ay+le7qBjfhSMVk/V15X9Xw==",
      "cpu": [
        "loong64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-loong64-musl": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-loong64-musl/-/rollup-linux-loong64-musl-4.71.1.tgz",
      "integrity": "sha512-Tzs+MKtKCwKcHLw1Sd3iRJxK3Lb2dqjbkhA2BPvTjph/UvRBhUwqOjo3hzLxT7j2gh87f1G72JGP0kD6x4KH6w==",
      "cpu": [
        "loong64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-ppc64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-ppc64-gnu/-/rollup-linux-ppc64-gnu-4.71.1.tgz",
      "integrity": "sha512-b8RrQWKF917qd6tiViqEiIJcEEKHKEoHhaErAwgCdyifYRmAZLG/FWyYGyTas0h6Q1lrU1OuSXqQLL1AzY544g==",
      "cpu": [
        "ppc64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-ppc64-musl": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-ppc64-musl/-/rollup-linux-ppc64-musl-4.71.1.tgz",
      "integrity": "sha512-VVndaQZhb1ZSOuh/GeHqyRVJJ+ThYkLfY+drKgOuN6cMo1HTBcbLp5o5QiOXcIA87OpcHqqSLJjhOwKXaDSPVw==",
      "cpu": [
        "ppc64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-riscv64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-riscv64-gnu/-/rollup-linux-riscv64-gnu-4.71.1.tgz",
      "integrity": "sha512-LehnrnI6x2L3afZPZltECU5TBDLR8SDqJ9HcgC2C9dsdDUZsaQUhcMiihSt0c13NLSmhStgA7ENT/jn1nMG8Kw==",
      "cpu": [
        "riscv64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-riscv64-musl": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-riscv64-musl/-/rollup-linux-riscv64-musl-4.71.1.tgz",
      "integrity": "sha512-20fj2AMKQkY20lD4aS12UndiHHAoruJLRPzeGWAOjXWC7OAMNpXkC3Q1bX9vc2KaoHY7z9URHY0lahp5PEGBTg==",
      "cpu": [
        "riscv64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-s390x-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-s390x-gnu/-/rollup-linux-s390x-gnu-4.71.1.tgz",
      "integrity": "sha512-HyuWTKxamkXkIsl3tubGd+lrxr3popiJ3v96hYBCHLPTbwGymjVD4d/TC5I6K61R9nxX74L92heFu0lub0s6uA==",
      "cpu": [
        "s390x"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-x64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-x64-gnu/-/rollup-linux-x64-gnu-4.71.1.tgz",
      "integrity": "sha512-fY3Xg/5OXMbBVGsVkXfHE5qrVeKOFX02+VXhrU0mYXO2583c4cXYaXYpFLuhNFmuXt2xjff074Vwptb3SrojVg==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-linux-x64-musl": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-linux-x64-musl/-/rollup-linux-x64-musl-4.71.1.tgz",
      "integrity": "sha512-XnU6zgMUGg/Wz17ByU7nvBv2ZZ+ckf4dbjlNHf6VoQGOq/B3/w27KOCE9tAHNdnmV79YnfNpxQc1f8bq34k3Ow==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "linux"
      ]
    },
    "node_modules/@rollup/rollup-openbsd-x64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-openbsd-x64/-/rollup-openbsd-x64-4.71.1.tgz",
      "integrity": "sha512-zXNu7ZFZpjvGblDH2urAm9Ued6wgY7lULgJ6iQQXljIuT96MkR7aouORtKhq873VWoNwzEMfIA3l2aD9fKSJPQ==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "openbsd"
      ]
    },
    "node_modules/@rollup/rollup-openharmony-arm64": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-openharmony-arm64/-/rollup-openharmony-arm64-4.71.1.tgz",
      "integrity": "sha512-qOCv9tnXy1SMLkojF1h4hLTZB02CorS3mKzN+a7/q5g7iqZBdVTXzlDk/6yPzvJdaMmamRGLnc+O5kx9ulmcPQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "openharmony"
      ]
    },
    "node_modules/@rollup/rollup-win32-arm64-msvc": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-win32-arm64-msvc/-/rollup-win32-arm64-msvc-4.71.1.tgz",
      "integrity": "sha512-VDXSfAHbFtFCVAUSxktlj5fjQEjoEfyp4+waR1t/AGV71hJrm/EFT2q2GwExhS7MZ7nFljMPZnld/WBTKBXePQ==",
      "cpu": [
        "arm64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ]
    },
    "node_modules/@rollup/rollup-win32-ia32-msvc": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-win32-ia32-msvc/-/rollup-win32-ia32-msvc-4.71.1.tgz",
      "integrity": "sha512-auU34+gvKT+xKM3Z82q3wpBgQwVsD+XGKt7A66tuLZ126vcmrEDHEKK8ml3OOTGai9bnuqcg8z2jngv9e9nSHw==",
      "cpu": [
        "ia32"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ]
    },
    "node_modules/@rollup/rollup-win32-x64-gnu": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-win32-x64-gnu/-/rollup-win32-x64-gnu-4.71.1.tgz",
      "integrity": "sha512-1/uH2o6WnCEvlNDy58H1bxR6MCFECfBxKPTenBgnVoG5EhC15xjsRYiDri+lnZXdxLMNJ2pSEDH85tML5S9WAA==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ]
    },
    "node_modules/@rollup/rollup-win32-x64-msvc": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/@rollup/rollup-win32-x64-msvc/-/rollup-win32-x64-msvc-4.71.1.tgz",
      "integrity": "sha512-YYcodNoko0rmfbnCZIy5m9TXIHNy1c5AxtQBANLZqvUQCVY5EmV4rZNQes15IIk/xJg9ISV0FVie4IzdWTOe8Q==",
      "cpu": [
        "x64"
      ],
      "dev": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "win32"
      ]
    },
    "node_modules/@types/chai": {
      "version": "5.2.3",
      "resolved": "https://registry.npmjs.org/@types/chai/-/chai-5.2.3.tgz",
      "integrity": "sha512-Mw558oeA9fFbv65/y4mHtXDs9bPnFMZAL/jxdPFUpOHHIXX91mcgEHbS5Lahr+pwZFR8A7GQleRWeI6cGFC2UA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/deep-eql": "*",
        "assertion-error": "^2.0.1"
      }
    },
    "node_modules/@types/deep-eql": {
      "version": "4.0.2",
      "resolved": "https://registry.npmjs.org/@types/deep-eql/-/deep-eql-4.0.2.tgz",
      "integrity": "sha512-c9h9dVVMigMPc4bwTvC5dxqtqJZwQPePsWjPlpSOnojbor6pGqdk541lfA7AqFQr5pB1BRdq0juY9db81BwyFw==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/@types/estree": {
      "version": "1.0.11",
      "resolved": "https://registry.npmjs.org/@types/estree/-/estree-1.0.11.tgz",
      "integrity": "sha512-YBdNe5JcjYR0sPhJW1QIeRCmI11YhYvaRuGCs9+WCeTTb+Yhb2BE2XMe5/wAqF10FK5g3+q1PDhQABfT7aX0gg==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/@types/node": {
      "version": "22.20.8",
      "resolved": "https://registry.npmjs.org/@types/node/-/node-22.20.8.tgz",
      "integrity": "sha512-HIbu2jGjtyPQptTmB/D/rtGXwdz5ZRxQ9AkMJCT/t7jNNg/+91X+pOBGV9/PC1Qt78QXrnptUfkssoDQyWgsAA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "undici-types": "~6.21.0"
      }
    },
    "node_modules/@types/pg": {
      "version": "8.23.1",
      "resolved": "https://registry.npmjs.org/@types/pg/-/pg-8.23.1.tgz",
      "integrity": "sha512-fKVHpikPdg4GKks3JuLEhvwSyvwzF23hnabPy6DD8ljVbC7+6J5dQzdv4arV6jqq57djnMgs1HKBxX4P8aBI3A==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/node": "*",
        "pg-protocol": "*",
        "pg-types": "^2.2.0"
      }
    },
    "node_modules/@types/ws": {
      "version": "8.18.2",
      "resolved": "https://registry.npmjs.org/@types/ws/-/ws-8.18.2.tgz",
      "integrity": "sha512-67MQl+fpWKVTT1NYdnmo3U4sc/xPo/zQBncVnI74qmQa0z/b+1g6iYqNmGCPbxO+zz2aklb08a0oHfegiVd0/w==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/node": "*"
      }
    },
    "node_modules/@vitest/expect": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/expect/-/expect-3.2.7.tgz",
      "integrity": "sha512-E8eBXaKibuvH2pSZErOjdVb5vF4PbKYcrnluBTYxEk1l/VhhwZg1kZQsdtjq+CsF5CFydf2Rdkz7jDHKSisi3w==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/chai": "^5.2.2",
        "@vitest/spy": "3.2.7",
        "@vitest/utils": "3.2.7",
        "chai": "^5.2.0",
        "tinyrainbow": "^2.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/@vitest/mocker": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/mocker/-/mocker-3.2.7.tgz",
      "integrity": "sha512-Trr0hYO9CM3Wj6ksWHRhK9IZpIY6wTMO5u/MqXurMxT57sWBaOPEtP3Oq60ihZuh5JsiagKfz95OcxdEP6dBrA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@vitest/spy": "3.2.7",
        "estree-walker": "^3.0.3",
        "magic-string": "^0.30.17"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      },
      "peerDependencies": {
        "msw": "^2.4.9",
        "vite": "^5.0.0 || ^6.0.0 || ^7.0.0-0"
      },
      "peerDependenciesMeta": {
        "msw": {
          "optional": true
        },
        "vite": {
          "optional": true
        }
      }
    },
    "node_modules/@vitest/pretty-format": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/pretty-format/-/pretty-format-3.2.7.tgz",
      "integrity": "sha512-KUHlwqVu0sRlhCdyPdQ/wBoTfRahjUky1MubOmYw9fWfIZy1gNoHpuaaQBPAaMaVYdQYHJLurzj8ECCj5OwTqA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "tinyrainbow": "^2.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/@vitest/runner": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/runner/-/runner-3.2.7.tgz",
      "integrity": "sha512-sB9y4ovltoQP+WaUPwmSxO9WIg9Ig694Di5PalVPsYHklAdE027mehpWF2SQSVq+k6sFgaivbTjTJwZLSHbedA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@vitest/utils": "3.2.7",
        "pathe": "^2.0.3",
        "strip-literal": "^3.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/@vitest/snapshot": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/snapshot/-/snapshot-3.2.7.tgz",
      "integrity": "sha512-7C+MwShwtBSI5Buwoyg3s/iY1eHL9PKAf+O1wVh/TdnjXUtkoL/9YQtre90i4MtNXM6edP1wJ2zOBpfCyhIS7g==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@vitest/pretty-format": "3.2.7",
        "magic-string": "^0.30.17",
        "pathe": "^2.0.3"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/@vitest/spy": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/spy/-/spy-3.2.7.tgz",
      "integrity": "sha512-Q2eQGI6d2L/hBtZ0qNuKcAGid68XK6cv1xsoaIma6PaJhHPoqcEJhYpXZ/5myCMqkNgtP6UKuBhbc0nHKnrkuQ==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "tinyspy": "^4.0.3"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/@vitest/utils": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/@vitest/utils/-/utils-3.2.7.tgz",
      "integrity": "sha512-x6BDOd7dyo3PFLY3I9/HJ25X/6OurhGXk2/B9gOZNPF7XDVjeBK4k01lQE5uvDpbuheErh91qYuE1E2OEjK3Rw==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@vitest/pretty-format": "3.2.7",
        "loupe": "^3.1.4",
        "tinyrainbow": "^2.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/assertion-error": {
      "version": "2.0.1",
      "resolved": "https://registry.npmjs.org/assertion-error/-/assertion-error-2.0.1.tgz",
      "integrity": "sha512-Izi8RQcffqCeNVgFigKli1ssklIbpHnCYc6AknXGYoB6grJqyeby7jv12JUQgmTAnIDnbck1uxksT4dzN3PWBA==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=12"
      }
    },
    "node_modules/cac": {
      "version": "6.7.14",
      "resolved": "https://registry.npmjs.org/cac/-/cac-6.7.14.tgz",
      "integrity": "sha512-b6Ilus+c3RrdDk+JhLKUAQfzzgLEPy6wcXqS7f/xe1EETvsDP6GORG7SFuOs6cID5YkqchW/LXZbX5bc8j7ZcQ==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=8"
      }
    },
    "node_modules/chai": {
      "version": "5.3.3",
      "resolved": "https://registry.npmjs.org/chai/-/chai-5.3.3.tgz",
      "integrity": "sha512-4zNhdJD/iOjSH0A05ea+Ke6MU5mmpQcbQsSOkgdaUMJ9zTlDTD/GYlwohmIE2u0gaxHYiVHEn1Fw9mZ/ktJWgw==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "assertion-error": "^2.0.1",
        "check-error": "^2.1.1",
        "deep-eql": "^5.0.1",
        "loupe": "^3.1.0",
        "pathval": "^2.0.0"
      },
      "engines": {
        "node": ">=18"
      }
    },
    "node_modules/check-error": {
      "version": "2.1.3",
      "resolved": "https://registry.npmjs.org/check-error/-/check-error-2.1.3.tgz",
      "integrity": "sha512-PAJdDJusoxnwm1VwW07VWwUN1sl7smmC3OKggvndJFadxxDRyFJBX/ggnu/KE4kQAB7a3Dp8f/YXC1FlUprWmA==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">= 16"
      }
    },
    "node_modules/debug": {
      "version": "4.4.3",
      "resolved": "https://registry.npmjs.org/debug/-/debug-4.4.3.tgz",
      "integrity": "sha512-RGwwWnwQvkVfavKVt22FGLw+xYSdzARwm0ru6DhTVA3umU5hZc28V3kO4stgYryrTlLpuvgI9GiijltAjNbcqA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "ms": "^2.1.3"
      },
      "engines": {
        "node": ">=6.0"
      },
      "peerDependenciesMeta": {
        "supports-color": {
          "optional": true
        }
      }
    },
    "node_modules/deep-eql": {
      "version": "5.0.2",
      "resolved": "https://registry.npmjs.org/deep-eql/-/deep-eql-5.0.2.tgz",
      "integrity": "sha512-h5k/5U50IJJFpzfL6nO9jaaumfjO/f2NjK/oYB2Djzm4p9L+3T9qWpZqZ2hAbLPuuYq9wrU08WQyBTL5GbPk5Q==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=6"
      }
    },
    "node_modules/es-module-lexer": {
      "version": "1.7.0",
      "resolved": "https://registry.npmjs.org/es-module-lexer/-/es-module-lexer-1.7.0.tgz",
      "integrity": "sha512-jEQoCwk8hyb2AZziIOLhDqpm5+2ww5uIE6lkO/6jcOCusfk6LhMHpXXfBLXTZ7Ydyt0j4VoUQv6uGNYbdW+kBA==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/esbuild": {
      "version": "0.28.2",
      "resolved": "https://registry.npmjs.org/esbuild/-/esbuild-0.28.2.tgz",
      "integrity": "sha512-HKVLS8dvII+xoKW9kmqxbRKrnWEXfJJr/FZhhJmiqIB0e053QNYFqOBouTMO/k5sID4MvCiUCvv8b9M4h32wIA==",
      "dev": true,
      "hasInstallScript": true,
      "license": "MIT",
      "bin": {
        "esbuild": "bin/esbuild"
      },
      "engines": {
        "node": ">=18"
      },
      "optionalDependencies": {
        "@esbuild/aix-ppc64": "0.28.2",
        "@esbuild/android-arm": "0.28.2",
        "@esbuild/android-arm64": "0.28.2",
        "@esbuild/android-x64": "0.28.2",
        "@esbuild/darwin-arm64": "0.28.2",
        "@esbuild/darwin-x64": "0.28.2",
        "@esbuild/freebsd-arm64": "0.28.2",
        "@esbuild/freebsd-x64": "0.28.2",
        "@esbuild/linux-arm": "0.28.2",
        "@esbuild/linux-arm64": "0.28.2",
        "@esbuild/linux-ia32": "0.28.2",
        "@esbuild/linux-loong64": "0.28.2",
        "@esbuild/linux-mips64el": "0.28.2",
        "@esbuild/linux-ppc64": "0.28.2",
        "@esbuild/linux-riscv64": "0.28.2",
        "@esbuild/linux-s390x": "0.28.2",
        "@esbuild/linux-x64": "0.28.2",
        "@esbuild/netbsd-arm64": "0.28.2",
        "@esbuild/netbsd-x64": "0.28.2",
        "@esbuild/openbsd-arm64": "0.28.2",
        "@esbuild/openbsd-x64": "0.28.2",
        "@esbuild/openharmony-arm64": "0.28.2",
        "@esbuild/sunos-x64": "0.28.2",
        "@esbuild/win32-arm64": "0.28.2",
        "@esbuild/win32-ia32": "0.28.2",
        "@esbuild/win32-x64": "0.28.2"
      }
    },
    "node_modules/estree-walker": {
      "version": "3.0.3",
      "resolved": "https://registry.npmjs.org/estree-walker/-/estree-walker-3.0.3.tgz",
      "integrity": "sha512-7RUKfXgSMMkzt6ZuXmqapOurLGPPfgj6l9uRZ7lRGolvk0y2yocc35LdcxKC5PQZdn2DMqioAQ2NoWcrTKmm6g==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/estree": "^1.0.0"
      }
    },
    "node_modules/expect-type": {
      "version": "1.4.0",
      "resolved": "https://registry.npmjs.org/expect-type/-/expect-type-1.4.0.tgz",
      "integrity": "sha512-KfYbmpRm0VbLjEvVa9yGwCi9GI34xvi7A/HXYWQO65CSD2u3MczUJSuwXKFIxlGsgBQizV9q5J9NHj4VG0n+pA==",
      "dev": true,
      "license": "Apache-2.0",
      "engines": {
        "node": ">=12.0.0"
      }
    },
    "node_modules/fdir": {
      "version": "6.5.0",
      "resolved": "https://registry.npmjs.org/fdir/-/fdir-6.5.0.tgz",
      "integrity": "sha512-tIbYtZbucOs0BRGqPJkshJUYdL+SDH7dVM8gjy+ERp3WAUjLEFJE+02kanyHtwjWOnwrKYBiwAmM0p4kLJAnXg==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=12.0.0"
      },
      "peerDependencies": {
        "picomatch": "^3 || ^4"
      },
      "peerDependenciesMeta": {
        "picomatch": {
          "optional": true
        }
      }
    },
    "node_modules/fsevents": {
      "version": "2.3.3",
      "resolved": "https://registry.npmjs.org/fsevents/-/fsevents-2.3.3.tgz",
      "integrity": "sha512-5xoDfX+fL7faATnagmWPpbFtwh/R77WmMMqqHGS65C3vvB0YHrgF+B1YmZ3441tMj5n63k0212XNoJwzlhffQw==",
      "dev": true,
      "hasInstallScript": true,
      "license": "MIT",
      "optional": true,
      "os": [
        "darwin"
      ],
      "engines": {
        "node": "^8.16.0 || ^10.6.0 || >=11.0.0"
      }
    },
    "node_modules/js-tokens": {
      "version": "9.0.1",
      "resolved": "https://registry.npmjs.org/js-tokens/-/js-tokens-9.0.1.tgz",
      "integrity": "sha512-mxa9E9ITFOt0ban3j6L5MpjwegGz6lBQmM1IJkWeBZGcMxto50+eWdjC/52xDbS2vy0k7vIMK0Fe2wfL9OQSpQ==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/loupe": {
      "version": "3.2.1",
      "resolved": "https://registry.npmjs.org/loupe/-/loupe-3.2.1.tgz",
      "integrity": "sha512-CdzqowRJCeLU72bHvWqwRBBlLcMEtIvGrlvef74kMnV2AolS9Y8xUv1I0U/MNAWMhBlKIoyuEgoJ0t/bbwHbLQ==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/magic-string": {
      "version": "0.30.21",
      "resolved": "https://registry.npmjs.org/magic-string/-/magic-string-0.30.21.tgz",
      "integrity": "sha512-vd2F4YUyEXKGcLHoq+TEyCjxueSeHnFxyyjNp80yg0XV4vUhnDer/lvvlqM/arB5bXQN5K2/3oinyCRyx8T2CQ==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@jridgewell/sourcemap-codec": "^1.5.5"
      }
    },
    "node_modules/ms": {
      "version": "2.1.3",
      "resolved": "https://registry.npmjs.org/ms/-/ms-2.1.3.tgz",
      "integrity": "sha512-6FlzubTLZG3J2a/NVCAleEhjzq5oxgHyaCU9yYXvcLsvoVaHJq/s5xXI6/XXP6tz7R9xAOtHnSO/tXtF3WRTlA==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/nanoid": {
      "version": "3.3.20",
      "resolved": "https://registry.npmjs.org/nanoid/-/nanoid-3.3.20.tgz",
      "integrity": "sha512-uKdg2G3GNCKQn9byYOpxbGqrT2fGO5KRt5J/8b3pok8rT6qxGWF6hxMyJiEYtAf+FVyYuD9hRaDqX5uPFYJ4ZQ==",
      "dev": true,
      "funding": [
        {
          "type": "github",
          "url": "https://github.com/sponsors/ai"
        }
      ],
      "license": "MIT",
      "bin": {
        "nanoid": "bin/nanoid.cjs"
      },
      "engines": {
        "node": "^10 || ^12 || ^13.7 || ^14 || >=15.0.1"
      }
    },
    "node_modules/pathe": {
      "version": "2.0.3",
      "resolved": "https://registry.npmjs.org/pathe/-/pathe-2.0.3.tgz",
      "integrity": "sha512-WUjGcAqP1gQacoQe+OBJsFA7Ld4DyXuUIjZ5cc75cLHvJ7dtNsTugphxIADwspS+AraAUePCKrSVtPLFj/F88w==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/pathval": {
      "version": "2.0.1",
      "resolved": "https://registry.npmjs.org/pathval/-/pathval-2.0.1.tgz",
      "integrity": "sha512-//nshmD55c46FuFw26xV/xFAaB5HF9Xdap7HJBBnrKdAd6/GxDBaNA1870O79+9ueg61cZLSVc+OaFlfmObYVQ==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">= 14.16"
      }
    },
    "node_modules/pg": {
      "version": "8.23.1",
      "resolved": "https://registry.npmjs.org/pg/-/pg-8.23.1.tgz",
      "integrity": "sha512-aL96AHANtWjPLDOLqnhx+ngp9+UK7ETEU8VJrDCGvsSSi/mGLcWYsS6Herg7lmaBJe4uwrfqsa7gTEFaSizDoQ==",
      "license": "MIT",
      "dependencies": {
        "pg-connection-string": "^2.14.1",
        "pg-pool": "^3.14.0",
        "pg-protocol": "^1.16.1",
        "pg-types": "2.2.0",
        "pgpass": "1.0.5"
      },
      "engines": {
        "node": ">= 16.0.0"
      },
      "optionalDependencies": {
        "pg-cloudflare": "^1.4.1"
      },
      "peerDependencies": {
        "pg-native": ">=3.0.1"
      },
      "peerDependenciesMeta": {
        "pg-native": {
          "optional": true
        }
      }
    },
    "node_modules/pg-cloudflare": {
      "version": "1.4.1",
      "resolved": "https://registry.npmjs.org/pg-cloudflare/-/pg-cloudflare-1.4.1.tgz",
      "integrity": "sha512-6PQbsFWZcp9EmJEwy5cGQ2La+AMWpP46lgbb8X+U/XsHIUweYDNCpeuKck5RxL2MdVFi7krbbEi5nX4Zh7JhrQ==",
      "license": "MIT",
      "optional": true
    },
    "node_modules/pg-connection-string": {
      "version": "2.14.1",
      "resolved": "https://registry.npmjs.org/pg-connection-string/-/pg-connection-string-2.14.1.tgz",
      "integrity": "sha512-qR3kGNPBLpCNtz0evbKA0Y/MRFXwSSdT+pTJvYp/bXTcReZbvX1kzF0IyTc1QnxqF7AZbOeBhNL8R5mYQZV/MA==",
      "license": "MIT"
    },
    "node_modules/pg-int8": {
      "version": "1.0.1",
      "resolved": "https://registry.npmjs.org/pg-int8/-/pg-int8-1.0.1.tgz",
      "integrity": "sha512-WCtabS6t3c8SkpDBUlb1kjOs7l66xsGdKpIPZsg4wR+B3+u9UAum2odSsF9tnvxg80h4ZxLWMy4pRjOsFIqQpw==",
      "license": "ISC",
      "engines": {
        "node": ">=4.0.0"
      }
    },
    "node_modules/pg-pool": {
      "version": "3.14.0",
      "resolved": "https://registry.npmjs.org/pg-pool/-/pg-pool-3.14.0.tgz",
      "integrity": "sha512-gKtPkFdQPU3DksooVLi9LsjZxrsBUZIpa+7aVx+LV5pNh0KzP4Zleud2po+ConrxbuXGBJ6Hfer6hdgpIBpBaw==",
      "license": "MIT",
      "peerDependencies": {
        "pg": ">=8.0"
      }
    },
    "node_modules/pg-protocol": {
      "version": "1.16.1",
      "resolved": "https://registry.npmjs.org/pg-protocol/-/pg-protocol-1.16.1.tgz",
      "integrity": "sha512-p9VOFMiHB/ZbJATetbg+99PxssTVSQRnyuPSQ67mN1+1KBOjZaZ83ZQzltnxPhJwSsC3nwVjJ10DVJlerbFzLg==",
      "license": "MIT"
    },
    "node_modules/pg-types": {
      "version": "2.2.0",
      "resolved": "https://registry.npmjs.org/pg-types/-/pg-types-2.2.0.tgz",
      "integrity": "sha512-qTAAlrEsl8s4OiEQY69wDvcMIdQN6wdz5ojQiOy6YRMuynxenON0O5oCpJI6lshc6scgAY8qvJ2On/p+CXY0GA==",
      "license": "MIT",
      "dependencies": {
        "pg-int8": "1.0.1",
        "postgres-array": "~2.0.0",
        "postgres-bytea": "~1.0.0",
        "postgres-date": "~1.0.4",
        "postgres-interval": "^1.1.0"
      },
      "engines": {
        "node": ">=4"
      }
    },
    "node_modules/pgpass": {
      "version": "1.0.5",
      "resolved": "https://registry.npmjs.org/pgpass/-/pgpass-1.0.5.tgz",
      "integrity": "sha512-FdW9r/jQZhSeohs1Z3sI1yxFQNFvMcnmfuj4WBMUTxOrAyLMaTcE1aAMBiTlbMNaXvBCQuVi0R7hd8udDSP7ug==",
      "license": "MIT",
      "dependencies": {
        "split2": "^4.1.0"
      }
    },
    "node_modules/picocolors": {
      "version": "1.1.1",
      "resolved": "https://registry.npmjs.org/picocolors/-/picocolors-1.1.1.tgz",
      "integrity": "sha512-xceH2snhtb5M9liqDsmEw56le376mTZkEX/jEb/RxNFyegNul7eNslCXP9FDj/Lcu0X8KEyMceP2ntpaHrDEVA==",
      "dev": true,
      "license": "ISC"
    },
    "node_modules/picomatch": {
      "version": "4.0.7",
      "resolved": "https://registry.npmjs.org/picomatch/-/picomatch-4.0.7.tgz",
      "integrity": "sha512-qcJu88Q2IWqJsDD529JKMdwGm/dvInW4HvQnRwiH9JtihJvzGOscDtHE3x1pBKeUOTysQ8kVmLnJ2kJu7yhcGA==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=12"
      },
      "funding": {
        "url": "https://github.com/sponsors/jonschlinkert"
      }
    },
    "node_modules/postcss": {
      "version": "8.5.35",
      "resolved": "https://registry.npmjs.org/postcss/-/postcss-8.5.35.tgz",
      "integrity": "sha512-BcO2AITrmcLMT9E6ePMePF2b8zIO3bDQrwcojnCZFncJ0V5cdITS09TOST7mj1wm/lCCMPmwkYUX3kY5zdLifA==",
      "dev": true,
      "funding": [
        {
          "type": "opencollective",
          "url": "https://opencollective.com/postcss/"
        },
        {
          "type": "tidelift",
          "url": "https://tidelift.com/funding/github/npm/postcss"
        },
        {
          "type": "github",
          "url": "https://github.com/sponsors/ai"
        }
      ],
      "license": "MIT",
      "dependencies": {
        "nanoid": "^3.3.20",
        "picocolors": "^1.1.1",
        "source-map-js": "^1.3.0"
      },
      "engines": {
        "node": "^10 || ^12 || >=14"
      }
    },
    "node_modules/postgres-array": {
      "version": "2.0.0",
      "resolved": "https://registry.npmjs.org/postgres-array/-/postgres-array-2.0.0.tgz",
      "integrity": "sha512-VpZrUqU5A69eQyW2c5CA1jtLecCsN2U/bD6VilrFDWq5+5UIEVO7nazS3TEcHf1zuPYO/sqGvUvW62g86RXZuA==",
      "license": "MIT",
      "engines": {
        "node": ">=4"
      }
    },
    "node_modules/postgres-bytea": {
      "version": "1.0.1",
      "resolved": "https://registry.npmjs.org/postgres-bytea/-/postgres-bytea-1.0.1.tgz",
      "integrity": "sha512-5+5HqXnsZPE65IJZSMkZtURARZelel2oXUEO8rH83VS/hxH5vv1uHquPg5wZs8yMAfdv971IU+kcPUczi7NVBQ==",
      "license": "MIT",
      "engines": {
        "node": ">=0.10.0"
      }
    },
    "node_modules/postgres-date": {
      "version": "1.0.7",
      "resolved": "https://registry.npmjs.org/postgres-date/-/postgres-date-1.0.7.tgz",
      "integrity": "sha512-suDmjLVQg78nMK2UZ454hAG+OAW+HQPZ6n++TNDUX+L0+uUlLywnoxJKDou51Zm+zTCjrCl0Nq6J9C5hP9vK/Q==",
      "license": "MIT",
      "engines": {
        "node": ">=0.10.0"
      }
    },
    "node_modules/postgres-interval": {
      "version": "1.2.0",
      "resolved": "https://registry.npmjs.org/postgres-interval/-/postgres-interval-1.2.0.tgz",
      "integrity": "sha512-9ZhXKM/rw350N1ovuWHbGxnGh/SNJ4cnxHiM0rxE4VN41wsg8P8zWn9hv/buK00RP4WvlOyr/RBDiptyxVbkZQ==",
      "license": "MIT",
      "dependencies": {
        "xtend": "^4.0.0"
      },
      "engines": {
        "node": ">=0.10.0"
      }
    },
    "node_modules/rollup": {
      "version": "4.71.1",
      "resolved": "https://registry.npmjs.org/rollup/-/rollup-4.71.1.tgz",
      "integrity": "sha512-5Wu/klxqKQmw8Nm0fihfD8bLQjvHMxaqp1sfJlfWg1mMkKpHcvxeBte2r3Jl1H9Dedm+BheVRtF6Arfsy0+0AQ==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/estree": "^1.0.11"
      },
      "bin": {
        "rollup": "dist/bin/rollup"
      },
      "engines": {
        "node": ">=18.0.0",
        "npm": ">=8.0.0"
      },
      "optionalDependencies": {
        "@rollup/rollup-android-arm-eabi": "4.71.1",
        "@rollup/rollup-android-arm64": "4.71.1",
        "@rollup/rollup-android-x64": "4.71.1",
        "@rollup/rollup-darwin-arm64": "4.71.1",
        "@rollup/rollup-darwin-x64": "4.71.1",
        "@rollup/rollup-freebsd-arm64": "4.71.1",
        "@rollup/rollup-freebsd-x64": "4.71.1",
        "@rollup/rollup-linux-arm-gnueabihf": "4.71.1",
        "@rollup/rollup-linux-arm-musleabihf": "4.71.1",
        "@rollup/rollup-linux-arm64-gnu": "4.71.1",
        "@rollup/rollup-linux-arm64-musl": "4.71.1",
        "@rollup/rollup-linux-loong64-gnu": "4.71.1",
        "@rollup/rollup-linux-loong64-musl": "4.71.1",
        "@rollup/rollup-linux-ppc64-gnu": "4.71.1",
        "@rollup/rollup-linux-ppc64-musl": "4.71.1",
        "@rollup/rollup-linux-riscv64-gnu": "4.71.1",
        "@rollup/rollup-linux-riscv64-musl": "4.71.1",
        "@rollup/rollup-linux-s390x-gnu": "4.71.1",
        "@rollup/rollup-linux-x64-gnu": "4.71.1",
        "@rollup/rollup-linux-x64-musl": "4.71.1",
        "@rollup/rollup-openbsd-x64": "4.71.1",
        "@rollup/rollup-openharmony-arm64": "4.71.1",
        "@rollup/rollup-win32-arm64-msvc": "4.71.1",
        "@rollup/rollup-win32-ia32-msvc": "4.71.1",
        "@rollup/rollup-win32-x64-gnu": "4.71.1",
        "@rollup/rollup-win32-x64-msvc": "4.71.1",
        "fsevents": "~2.3.2"
      }
    },
    "node_modules/siginfo": {
      "version": "2.0.0",
      "resolved": "https://registry.npmjs.org/siginfo/-/siginfo-2.0.0.tgz",
      "integrity": "sha512-ybx0WO1/8bSBLEWXZvEd7gMW3Sn3JFlW3TvX1nREbDLRNQNaeNN8WK0meBwPdAaOI7TtRRRJn/Es1zhrrCHu7g==",
      "dev": true,
      "license": "ISC"
    },
    "node_modules/source-map-js": {
      "version": "1.3.0",
      "resolved": "https://registry.npmjs.org/source-map-js/-/source-map-js-1.3.0.tgz",
      "integrity": "sha512-pdUVfIWcK0kCgK831ibqkZDcL7I9zljjOu0TQFnA+fiQ6y1CYqYB7RkTOHHO45FGMg5P/Mvk/+4ToQ7gAYAL5Q==",
      "dev": true,
      "license": "BSD-3-Clause",
      "engines": {
        "node": ">=6.0.0"
      }
    },
    "node_modules/split2": {
      "version": "4.2.0",
      "resolved": "https://registry.npmjs.org/split2/-/split2-4.2.0.tgz",
      "integrity": "sha512-UcjcJOWknrNkF6PLX83qcHM6KHgVKNkV62Y8a5uYDVv9ydGQVwAHMKqHdJje1VTWpljG0WYpCDhrCdAOYH4TWg==",
      "license": "ISC",
      "engines": {
        "node": ">= 10.x"
      }
    },
    "node_modules/stackback": {
      "version": "0.0.2",
      "resolved": "https://registry.npmjs.org/stackback/-/stackback-0.0.2.tgz",
      "integrity": "sha512-1XMJE5fQo1jGH6Y/7ebnwPOBEkIEnT4QF32d5R1+VXdXveM0IBMJt8zfaxX1P3QhVwrYe+576+jkANtSS2mBbw==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/std-env": {
      "version": "3.10.0",
      "resolved": "https://registry.npmjs.org/std-env/-/std-env-3.10.0.tgz",
      "integrity": "sha512-5GS12FdOZNliM5mAOxFRg7Ir0pWz8MdpYm6AY6VPkGpbA7ZzmbzNcBJQ0GPvvyWgcY7QAhCgf9Uy89I03faLkg==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/strip-literal": {
      "version": "3.1.0",
      "resolved": "https://registry.npmjs.org/strip-literal/-/strip-literal-3.1.0.tgz",
      "integrity": "sha512-8r3mkIM/2+PpjHoOtiAW8Rg3jJLHaV7xPwG+YRGrv6FP0wwk/toTpATxWYOW0BKdWwl82VT2tFYi5DlROa0Mxg==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "js-tokens": "^9.0.1"
      },
      "funding": {
        "url": "https://github.com/sponsors/antfu"
      }
    },
    "node_modules/tinybench": {
      "version": "2.9.0",
      "resolved": "https://registry.npmjs.org/tinybench/-/tinybench-2.9.0.tgz",
      "integrity": "sha512-0+DUvqWMValLmha6lr4kD8iAMK1HzV0/aKnCtWb9v9641TnP/MFb7Pc2bxoxQjTXAErryXVgUOfv2YqNllqGeg==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/tinyexec": {
      "version": "0.3.2",
      "resolved": "https://registry.npmjs.org/tinyexec/-/tinyexec-0.3.2.tgz",
      "integrity": "sha512-KQQR9yN7R5+OSwaK0XQoj22pwHoTlgYqmUscPYoknOoWCWfj/5/ABTMRi69FrKU5ffPVh5QcFikpWJI/P1ocHA==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/tinyglobby": {
      "version": "0.2.17",
      "resolved": "https://registry.npmjs.org/tinyglobby/-/tinyglobby-0.2.17.tgz",
      "integrity": "sha512-wXR/dYpcqKmfWpEdZjiKJOwCNFndD0DMnrW/cYjVGttEkBfVgcLFHoNrlj47mjOVic9yyNu65alsgF4NQyTa2g==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "fdir": "^6.5.0",
        "picomatch": "^4.0.4"
      },
      "engines": {
        "node": ">=12.0.0"
      },
      "funding": {
        "url": "https://github.com/sponsors/SuperchupuDev"
      }
    },
    "node_modules/tinypool": {
      "version": "1.1.1",
      "resolved": "https://registry.npmjs.org/tinypool/-/tinypool-1.1.1.tgz",
      "integrity": "sha512-Zba82s87IFq9A9XmjiX5uZA/ARWDrB03OHlq+Vw1fSdt0I+4/Kutwy8BP4Y/y/aORMo61FQ0vIb5j44vSo5Pkg==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": "^18.0.0 || >=20.0.0"
      }
    },
    "node_modules/tinyrainbow": {
      "version": "2.0.0",
      "resolved": "https://registry.npmjs.org/tinyrainbow/-/tinyrainbow-2.0.0.tgz",
      "integrity": "sha512-op4nsTR47R6p0vMUUoYl/a+ljLFVtlfaXkLQmqfLR1qHma1h/ysYk4hEXZ880bf2CYgTskvTa/e196Vd5dDQXw==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=14.0.0"
      }
    },
    "node_modules/tinyspy": {
      "version": "4.0.6",
      "resolved": "https://registry.npmjs.org/tinyspy/-/tinyspy-4.0.6.tgz",
      "integrity": "sha512-u8KszXvGfU68hVcZpRHKG28T0krMuv2G5nDhiHaMLen/gIuFEgIJhaJuO69qjnXg5paSrbPMFfx3brNuN8eVSg==",
      "dev": true,
      "license": "MIT",
      "engines": {
        "node": ">=14.0.0"
      }
    },
    "node_modules/tsx": {
      "version": "4.23.16",
      "resolved": "https://registry.npmjs.org/tsx/-/tsx-4.23.16.tgz",
      "integrity": "sha512-AdAQF29QXfohymtFo7DAJVTfkiWrfPNVxlfs0vrS9Sly/FZfPBJRG308k51LNHY6lxPCdjIlxKwCGVY2kyqmKA==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "esbuild": "~0.28.0"
      },
      "bin": {
        "tsx": "dist/cli.mjs"
      },
      "engines": {
        "node": ">=18.0.0"
      },
      "optionalDependencies": {
        "fsevents": "~2.3.3"
      }
    },
    "node_modules/typescript": {
      "version": "5.9.3",
      "resolved": "https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz",
      "integrity": "sha512-jl1vZzPDinLr9eUt3J/t7V6FgNEw9QjvBPdysz9KfQDD41fQrC2Y4vKQdiaUpFT4bXlb1RHhLpp8wtm6M5TgSw==",
      "dev": true,
      "license": "Apache-2.0",
      "bin": {
        "tsc": "bin/tsc",
        "tsserver": "bin/tsserver"
      },
      "engines": {
        "node": ">=14.17"
      }
    },
    "node_modules/undici-types": {
      "version": "6.21.0",
      "resolved": "https://registry.npmjs.org/undici-types/-/undici-types-6.21.0.tgz",
      "integrity": "sha512-iwDZqg0QAGrg9Rav5H4n0M64c3mkR59cJ6wQp+7C4nI0gsmExaedaYLNO44eT4AtBBwjbTiGPMlt2Md0T9H9JQ==",
      "dev": true,
      "license": "MIT"
    },
    "node_modules/vite": {
      "version": "7.3.8",
      "resolved": "https://registry.npmjs.org/vite/-/vite-7.3.8.tgz",
      "integrity": "sha512-3tTi78MAKhVk9h+YZVXMQ8POmneJuE97QUPAWtJghHzhH7BAyiqQOC2KZh1DWOsu/USB2cRXhznPByaabvYXfw==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "esbuild": "^0.27.0 || ^0.28.0",
        "fdir": "^6.5.0",
        "picomatch": "^4.0.3",
        "postcss": "^8.5.6",
        "rollup": "^4.43.0",
        "tinyglobby": "^0.2.15"
      },
      "bin": {
        "vite": "bin/vite.js"
      },
      "engines": {
        "node": "^20.19.0 || >=22.12.0"
      },
      "funding": {
        "url": "https://github.com/vitejs/vite?sponsor=1"
      },
      "optionalDependencies": {
        "fsevents": "~2.3.3"
      },
      "peerDependencies": {
        "@types/node": "^20.19.0 || >=22.12.0",
        "jiti": ">=1.21.0",
        "less": "^4.0.0",
        "lightningcss": "^1.21.0",
        "sass": "^1.70.0",
        "sass-embedded": "^1.70.0",
        "stylus": ">=0.54.8",
        "sugarss": "^5.0.0",
        "terser": "^5.16.0",
        "tsx": "^4.8.1",
        "yaml": "^2.4.2"
      },
      "peerDependenciesMeta": {
        "@types/node": {
          "optional": true
        },
        "jiti": {
          "optional": true
        },
        "less": {
          "optional": true
        },
        "lightningcss": {
          "optional": true
        },
        "sass": {
          "optional": true
        },
        "sass-embedded": {
          "optional": true
        },
        "stylus": {
          "optional": true
        },
        "sugarss": {
          "optional": true
        },
        "terser": {
          "optional": true
        },
        "tsx": {
          "optional": true
        },
        "yaml": {
          "optional": true
        }
      }
    },
    "node_modules/vite-node": {
      "version": "3.2.4",
      "resolved": "https://registry.npmjs.org/vite-node/-/vite-node-3.2.4.tgz",
      "integrity": "sha512-EbKSKh+bh1E1IFxeO0pg1n4dvoOTt0UDiXMd/qn++r98+jPO1xtJilvXldeuQ8giIB5IkpjCgMleHMNEsGH6pg==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "cac": "^6.7.14",
        "debug": "^4.4.1",
        "es-module-lexer": "^1.7.0",
        "pathe": "^2.0.3",
        "vite": "^5.0.0 || ^6.0.0 || ^7.0.0-0"
      },
      "bin": {
        "vite-node": "vite-node.mjs"
      },
      "engines": {
        "node": "^18.0.0 || ^20.0.0 || >=22.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      }
    },
    "node_modules/vitest": {
      "version": "3.2.7",
      "resolved": "https://registry.npmjs.org/vitest/-/vitest-3.2.7.tgz",
      "integrity": "sha512-KrxIJ62Fd89gfysR4WotlgZABiz2dqFPgqGzX7s+CwsqLFomRH7777ZcrOD6+WVAh7khPQP41A+BKbpcJFrdEg==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "@types/chai": "^5.2.2",
        "@vitest/expect": "3.2.7",
        "@vitest/mocker": "3.2.7",
        "@vitest/pretty-format": "^3.2.7",
        "@vitest/runner": "3.2.7",
        "@vitest/snapshot": "3.2.7",
        "@vitest/spy": "3.2.7",
        "@vitest/utils": "3.2.7",
        "chai": "^5.2.0",
        "debug": "^4.4.1",
        "expect-type": "^1.2.1",
        "magic-string": "^0.30.17",
        "pathe": "^2.0.3",
        "picomatch": "^4.0.2",
        "std-env": "^3.9.0",
        "tinybench": "^2.9.0",
        "tinyexec": "^0.3.2",
        "tinyglobby": "^0.2.14",
        "tinypool": "^1.1.1",
        "tinyrainbow": "^2.0.0",
        "vite": "^5.0.0 || ^6.0.0 || ^7.0.0-0",
        "vite-node": "3.2.4",
        "why-is-node-running": "^2.3.0"
      },
      "bin": {
        "vitest": "vitest.mjs"
      },
      "engines": {
        "node": "^18.0.0 || ^20.0.0 || >=22.0.0"
      },
      "funding": {
        "url": "https://opencollective.com/vitest"
      },
      "peerDependencies": {
        "@edge-runtime/vm": "*",
        "@types/debug": "^4.1.12",
        "@types/node": "^18.0.0 || ^20.0.0 || >=22.0.0",
        "@vitest/browser": "3.2.7",
        "@vitest/ui": "3.2.7",
        "happy-dom": "*",
        "jsdom": "*"
      },
      "peerDependenciesMeta": {
        "@edge-runtime/vm": {
          "optional": true
        },
        "@types/debug": {
          "optional": true
        },
        "@types/node": {
          "optional": true
        },
        "@vitest/browser": {
          "optional": true
        },
        "@vitest/ui": {
          "optional": true
        },
        "happy-dom": {
          "optional": true
        },
        "jsdom": {
          "optional": true
        }
      }
    },
    "node_modules/why-is-node-running": {
      "version": "2.3.0",
      "resolved": "https://registry.npmjs.org/why-is-node-running/-/why-is-node-running-2.3.0.tgz",
      "integrity": "sha512-hUrmaWBdVDcxvYqnyh09zunKzROWjbZTiNy8dBEjkS7ehEDQibXJ7XvlmtbwuTclUiIyN+CyXQD4Vmko8fNm8w==",
      "dev": true,
      "license": "MIT",
      "dependencies": {
        "siginfo": "^2.0.0",
        "stackback": "0.0.2"
      },
      "bin": {
        "why-is-node-running": "cli.js"
      },
      "engines": {
        "node": ">=8"
      }
    },
    "node_modules/ws": {
      "version": "8.23.3",
      "resolved": "https://registry.npmjs.org/ws/-/ws-8.23.3.tgz",
      "integrity": "sha512-ezVYJPCegmCKBHT601xMRCmEkPIfkpOPwDjbAtrqG2JTYl5BlJgC5EUDoHRCq81oSMoqA0Tr0S4pns1xtL+PSg==",
      "license": "MIT",
      "engines": {
        "node": ">=10.0.0"
      },
      "peerDependencies": {
        "bufferutil": "^4.0.1",
        "utf-8-validate": ">=5.0.2"
      },
      "peerDependenciesMeta": {
        "bufferutil": {
          "optional": true
        },
        "utf-8-validate": {
          "optional": true
        }
      }
    },
    "node_modules/xtend": {
      "version": "4.0.2",
      "resolved": "https://registry.npmjs.org/xtend/-/xtend-4.0.2.tgz",
      "integrity": "sha512-LKYU1iAXJXUgAXn9URjiu+MWhyUXHsvfp7mcuYm9dSUKK0/CjtrUwFAxD82/mCWbtLsGjFIad0wIsod4zrTAEQ==",
      "license": "MIT",
      "engines": {
        "node": ">=0.4"
      }
    },
    "node_modules/zod": {
      "version": "4.6.7",
      "resolved": "https://registry.npmjs.org/zod/-/zod-4.6.7.tgz",
      "integrity": "sha512-g8W2D2kU6a8untc053fX1uVBKzM7yqAxW/3zwk83+6RyF2+SKOuV+c0wBDhUwzV1PaGapmZH+rmcUzPf+3CGwg==",
      "license": "MIT",
      "funding": {
        "url": "https://github.com/sponsors/colinhacks"
      }
    },
    "server": {
      "name": "@driftwatch/server",
      "version": "1.0.0",
      "dependencies": {
        "@driftwatch/shared": "1.0.0",
        "pg": "^8.16.0",
        "ws": "^8.18.0",
        "zod": "^4.1.0"
      },
      "devDependencies": {
        "@types/node": "^22.0.0",
        "@types/pg": "^8.15.0",
        "@types/ws": "^8.18.0",
        "tsx": "^4.20.0",
        "typescript": "^5.9.0",
        "vitest": "^3.2.0"
      }
    },
    "shared": {
      "name": "@driftwatch/shared",
      "version": "1.0.0",
      "dependencies": {
        "zod": "^4.1.0"
      }
    }
  }
}
__DRIFTWATCH_END_OF_FILE__
cat > 'package.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "name": "driftwatch",
  "private": true,
  "version": "1.0.0",
  "workspaces": ["shared", "server", "client"],
  "scripts": {
    "db:migrate": "npm run migrate -w server",
    "dev:server": "npm run dev -w server",
    "dev:client": "npm run dev -w client",
    "build": "npm run build -w shared && npm run build -w server && npm run build -w client",
    "start": "npm run start -w server",
    "typecheck": "tsc -p shared && tsc -p server --noEmit && tsc -p client --noEmit",
    "test": "npm run test -w server"
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/migrations'
cat > 'server/migrations/001_init.sql' <<'__DRIFTWATCH_END_OF_FILE__'
-- Driftwatch schema v1. Every invariant that can be expressed declaratively is enforced here,
-- so even a buggy server process cannot persist an invalid state.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TYPE lobby_status AS ENUM ('open', 'in_game', 'closed');
CREATE TYPE player_role AS ENUM ('crew', 'mimic');
CREATE TYPE match_end_reason AS ENUM ('tasks', 'votes', 'kills', 'sabotage', 'mimics_left', 'crew_left', 'aborted');
CREATE TYPE chat_channel AS ENUM ('lobby', 'meeting', 'ghost');
CREATE TYPE removal_kind AS ENUM ('kick', 'ban');

-- ------------------------------------------------------------------ accounts
CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  username      text NOT NULL CHECK (username ~ '^[A-Za-z0-9_]{3,16}$'),
  password_hash text NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_username_ci ON users (lower(username));

-- A session is one browser identity: guest (user_id NULL) or logged in. The raw token never touches the DB.
CREATE TABLE sessions (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_hash   bytea NOT NULL UNIQUE CHECK (octet_length(token_hash) = 32),
  user_id      uuid REFERENCES users(id) ON DELETE CASCADE,
  display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 10 AND display_name !~ '^\s|\s$'),
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX sessions_user ON sessions (user_id) WHERE user_id IS NOT NULL;

-- ------------------------------------------------------------------ settings presets
CREATE TABLE settings_presets (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name       text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 24),
  settings   jsonb NOT NULL CHECK (jsonb_typeof(settings) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, name)
);

-- ------------------------------------------------------------------ lobbies
CREATE TABLE lobbies (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code            char(6) NOT NULL CHECK (code ~ '^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$'),
  host_session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  is_public       boolean NOT NULL DEFAULT false,
  status          lobby_status NOT NULL DEFAULT 'open',
  settings        jsonb NOT NULL CHECK (jsonb_typeof(settings) = 'object'),
  created_at      timestamptz NOT NULL DEFAULT now(),
  closed_at       timestamptz,
  CHECK ((status = 'closed') = (closed_at IS NOT NULL)),
  CHECK (status = 'closed' OR host_session_id IS NOT NULL)
);
-- A code is unique among live lobbies; closed lobbies free their code for reuse.
CREATE UNIQUE INDEX lobbies_live_code ON lobbies (code) WHERE status <> 'closed';
CREATE INDEX lobbies_public_open ON lobbies (created_at DESC) WHERE status = 'open' AND is_public;

CREATE TABLE lobby_members (
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  color      smallint NOT NULL CHECK (color BETWEEN 0 AND 14),
  hat        text NOT NULL DEFAULT 'none',
  pet        text NOT NULL DEFAULT 'none',
  joined_at  timestamptz NOT NULL DEFAULT now(),
  left_at    timestamptz,
  id         bigserial PRIMARY KEY,
  CHECK (left_at IS NULL OR left_at >= joined_at)
);
-- One live seat per session per lobby, one live owner per colour per lobby.
CREATE UNIQUE INDEX lobby_members_live_seat ON lobby_members (lobby_id, session_id) WHERE left_at IS NULL;
CREATE UNIQUE INDEX lobby_members_live_color ON lobby_members (lobby_id, color) WHERE left_at IS NULL;
-- A session can sit in at most one live lobby at a time.
CREATE UNIQUE INDEX lobby_members_one_lobby ON lobby_members (session_id) WHERE left_at IS NULL;

CREATE TABLE lobby_removals (
  id            bigserial PRIMARY KEY,
  lobby_id      uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  session_id    uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  by_session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  kind          removal_kind NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CHECK (by_session_id IS NULL OR by_session_id <> session_id)
);
CREATE UNIQUE INDEX lobby_removals_one_ban ON lobby_removals (lobby_id, session_id) WHERE kind = 'ban';

-- ------------------------------------------------------------------ matches
CREATE TABLE matches (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  map        text NOT NULL CHECK (map IN ('kelp', 'ridge')),
  settings   jsonb NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at   timestamptz,
  winner     player_role,
  end_reason match_end_reason,
  -- a finished match has an end time and a reason; only an aborted match has no winner
  CHECK ((ended_at IS NULL) = (end_reason IS NULL)),
  CHECK ((winner IS NULL) = (end_reason IS NULL OR end_reason = 'aborted')),
  CHECK (ended_at IS NULL OR ended_at >= started_at)
);
-- At most one running match per lobby.
CREATE UNIQUE INDEX matches_one_live ON matches (lobby_id) WHERE ended_at IS NULL;
CREATE INDEX matches_started ON matches (started_at DESC);

CREATE TABLE match_players (
  match_id        uuid NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
  session_id      uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  user_id         uuid REFERENCES users(id) ON DELETE SET NULL,
  display_name    text NOT NULL,
  color           smallint NOT NULL CHECK (color BETWEEN 0 AND 14),
  role            player_role NOT NULL,
  tasks_assigned  smallint NOT NULL DEFAULT 0 CHECK (tasks_assigned >= 0),
  tasks_completed smallint NOT NULL DEFAULT 0 CHECK (tasks_completed BETWEEN 0 AND tasks_assigned),
  kills           smallint NOT NULL DEFAULT 0 CHECK (kills >= 0),
  died            boolean NOT NULL DEFAULT false,
  ejected         boolean NOT NULL DEFAULT false,
  left_early      boolean NOT NULL DEFAULT false,
  won             boolean,
  PRIMARY KEY (match_id, session_id),
  UNIQUE (match_id, color),
  CHECK (role = 'mimic' OR kills = 0),
  CHECK (role = 'crew' OR tasks_completed = 0),
  CHECK (NOT (ejected AND NOT died))
);
CREATE INDEX match_players_user ON match_players (user_id, match_id) WHERE user_id IS NOT NULL;

-- Append-only, gap-free per-match event log (seq is assigned by the room's ordered writer).
CREATE TABLE match_events (
  match_id   uuid NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
  seq        integer NOT NULL CHECK (seq >= 0),
  kind       text NOT NULL CHECK (kind ~ '^[a-z_]{2,32}$'),
  actor      uuid REFERENCES sessions(id) ON DELETE SET NULL,
  target     uuid REFERENCES sessions(id) ON DELETE SET NULL,
  payload    jsonb NOT NULL DEFAULT '{}'::jsonb,
  at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, seq)
);

-- ------------------------------------------------------------------ chat
CREATE TABLE chat_messages (
  id         bigserial PRIMARY KEY,
  lobby_id   uuid NOT NULL REFERENCES lobbies(id) ON DELETE CASCADE,
  match_id   uuid REFERENCES matches(id) ON DELETE CASCADE,
  session_id uuid REFERENCES sessions(id) ON DELETE SET NULL,
  channel    chat_channel NOT NULL,
  body       text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((channel = 'lobby') = (match_id IS NULL))
);
CREATE INDEX chat_messages_lobby ON chat_messages (lobby_id, created_at);

-- ------------------------------------------------------------------ statistics (accounts only)
CREATE TABLE user_stats (
  user_id          uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  games_played     integer NOT NULL DEFAULT 0 CHECK (games_played >= 0),
  crew_games       integer NOT NULL DEFAULT 0 CHECK (crew_games >= 0),
  mimic_games      integer NOT NULL DEFAULT 0 CHECK (mimic_games >= 0),
  crew_wins        integer NOT NULL DEFAULT 0 CHECK (crew_wins BETWEEN 0 AND crew_games),
  mimic_wins       integer NOT NULL DEFAULT 0 CHECK (mimic_wins BETWEEN 0 AND mimic_games),
  kills            integer NOT NULL DEFAULT 0 CHECK (kills >= 0),
  tasks_completed  integer NOT NULL DEFAULT 0 CHECK (tasks_completed >= 0),
  times_ejected    integer NOT NULL DEFAULT 0 CHECK (times_ejected >= 0),
  times_killed     integer NOT NULL DEFAULT 0 CHECK (times_killed >= 0),
  emergencies_called integer NOT NULL DEFAULT 0 CHECK (emergencies_called >= 0),
  bodies_reported  integer NOT NULL DEFAULT 0 CHECK (bodies_reported >= 0),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (games_played = crew_games + mimic_games)
);
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server'
cat > 'server/package.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "name": "@driftwatch/server",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "scripts": {
    "dev": "tsx watch src/index.ts",
    "build": "tsc -p .",
    "start": "node dist/index.js",
    "migrate": "tsx src/db/migrate.ts",
    "test": "vitest run"
  },
  "dependencies": {
    "@driftwatch/shared": "1.0.0",
    "pg": "^8.16.0",
    "ws": "^8.18.0",
    "zod": "^4.1.0"
  },
  "devDependencies": {
    "@types/node": "^22.0.0",
    "@types/pg": "^8.15.0",
    "@types/ws": "^8.18.0",
    "tsx": "^4.20.0",
    "typescript": "^5.9.0",
    "vitest": "^3.2.0"
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/db'
cat > 'server/src/db/migrate.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { readdir, readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { createPool, tx, type Db } from './pool.js';

const MIGRATIONS_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../migrations');

/** Applies each pending .sql migration in its own transaction, in filename order. Idempotent. */
export async function migrate(db: Db, log = console.log): Promise<void> {
  await db.query(`CREATE TABLE IF NOT EXISTS schema_migrations (name text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())`);
  const files = (await readdir(MIGRATIONS_DIR)).filter((f) => f.endsWith('.sql')).sort();
  for (const name of files) {
    await tx(db, async (c) => {
      await c.query('SELECT pg_advisory_xact_lock(727274)'); // one migrator at a time
      const done = await c.query('SELECT 1 FROM schema_migrations WHERE name = $1', [name]);
      if (done.rowCount) return;
      await c.query(await readFile(path.join(MIGRATIONS_DIR, name), 'utf8'));
      await c.query('INSERT INTO schema_migrations (name) VALUES ($1)', [name]);
      log(`[migrate] applied ${name}`);
    });
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  const db = createPool();
  migrate(db).then(() => db.end()).then(() => console.log('[migrate] up to date'), (e) => { console.error(e); process.exit(1); });
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/db'
cat > 'server/src/db/pool.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import pg from 'pg';

export type Db = pg.Pool;
export type Tx = pg.PoolClient;

export function createPool(url = process.env.DATABASE_URL): Db {
  if (!url) throw new Error('DATABASE_URL is not set');
  const pool = new pg.Pool({ connectionString: url, max: 20 });
  pool.on('error', (err) => console.error('[db] idle client error', err));
  return pool;
}

const RETRYABLE = new Set(['40001', '40P01']); // serialization_failure, deadlock_detected

/**
 * Run fn inside one transaction. Commits on success, rolls back on any throw, and retries
 * serialization failures/deadlocks so callers never see a partial write.
 */
export async function tx<T>(db: Db, fn: (c: Tx) => Promise<T>, isolation: 'READ COMMITTED' | 'SERIALIZABLE' = 'READ COMMITTED'): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    const c = await db.connect();
    try {
      await c.query(`BEGIN ISOLATION LEVEL ${isolation}`);
      const out = await fn(c);
      await c.query('COMMIT');
      return out;
    } catch (err) {
      await c.query('ROLLBACK').catch(() => undefined);
      const code = (err as { code?: string }).code;
      if (code && RETRYABLE.has(code) && attempt < 4) continue;
      throw err;
    } finally {
      c.release();
    }
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/db'
cat > 'server/src/db/repo.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { createHash, randomBytes, randomInt, scrypt as scryptCb, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';
import { CODE_ALPHABET, CODE_LENGTH, COLORS, GameSettingsSchema, type GameSettings, type Role, type EndReason } from '@driftwatch/shared';
import { tx, type Db, type Tx } from './pool.js';

const scrypt = promisify(scryptCb) as (pw: string, salt: Buffer, len: number) => Promise<Buffer>;

export class DbError extends Error {
  constructor(public code: string, message: string) { super(message); }
}

export interface SessionRow { id: string; userId: string | null; username: string | null; displayName: string }

const hashToken = (token: string) => createHash('sha256').update(token).digest();
const pgCode = (e: unknown) => (e as { code?: string }).code;
const constraint = (e: unknown) => (e as { constraint?: string }).constraint;

export function sanitizeName(raw: string): string | null {
  const name = raw.replace(/[\u0000-\u001f\u007f]/g, '').trim().replace(/\s+/g, ' ');
  return name.length >= 1 && name.length <= 10 ? name : null;
}

export class Repo {
  constructor(private db: Db) {}

  // ------------------------------------------------------------ sessions & accounts
  async createGuestSession(displayName: string): Promise<{ token: string; session: SessionRow }> {
    const name = sanitizeName(displayName);
    if (!name) throw new DbError('BAD_NAME', 'Name must be 1–10 characters.');
    const token = randomBytes(32).toString('base64url');
    const { rows } = await this.db.query<{ id: string }>('INSERT INTO sessions (token_hash, display_name) VALUES ($1, $2) RETURNING id', [hashToken(token), name]);
    return { token, session: { id: rows[0]!.id, userId: null, username: null, displayName: name } };
  }

  async sessionByToken(token: string): Promise<SessionRow | null> {
    const { rows } = await this.db.query(
      `UPDATE sessions s SET last_seen_at = now() WHERE token_hash = $1
       RETURNING s.id, s.user_id, s.display_name, (SELECT username FROM users u WHERE u.id = s.user_id) AS username`,
      [hashToken(token)],
    );
    const r = rows[0];
    return r ? { id: r.id, userId: r.user_id, username: r.username, displayName: r.display_name } : null;
  }

  async setDisplayName(sessionId: string, raw: string): Promise<string> {
    const name = sanitizeName(raw);
    if (!name) throw new DbError('BAD_NAME', 'Name must be 1–10 characters.');
    await this.db.query('UPDATE sessions SET display_name = $2 WHERE id = $1', [sessionId, name]);
    return name;
  }

  /** Upgrades the calling guest session into an account (keeps the same session id, so live seats survive). */
  async register(sessionId: string, username: string, password: string): Promise<void> {
    if (!/^[A-Za-z0-9_]{3,16}$/.test(username)) throw new DbError('BAD_USERNAME', 'Username must be 3–16 letters, digits or _.');
    if (password.length < 8 || password.length > 128) throw new DbError('BAD_PASSWORD', 'Password must be 8–128 characters.');
    const salt = randomBytes(16);
    const hash = await scrypt(password, salt, 32);
    await tx(this.db, async (c) => {
      const s = await c.query('SELECT user_id FROM sessions WHERE id = $1 FOR UPDATE', [sessionId]);
      if (!s.rowCount) throw new DbError('UNAUTHORIZED', 'Session not found.');
      if (s.rows[0].user_id) throw new DbError('ALREADY_REGISTERED', 'This session already has an account.');
      try {
        const u = await c.query<{ id: string }>('INSERT INTO users (username, password_hash) VALUES ($1, $2) RETURNING id', [username, `scrypt$${salt.toString('base64')}$${hash.toString('base64')}`]);
        await c.query('UPDATE sessions SET user_id = $2 WHERE id = $1', [sessionId, u.rows[0]!.id]);
        await c.query('INSERT INTO user_stats (user_id) VALUES ($1)', [u.rows[0]!.id]);
      } catch (e) {
        if (pgCode(e) === '23505') throw new DbError('USERNAME_TAKEN', 'That username is taken.');
        throw e;
      }
    });
  }

  async login(username: string, password: string, displayName: string | null): Promise<{ token: string; session: SessionRow }> {
    const { rows } = await this.db.query('SELECT id, username, password_hash FROM users WHERE lower(username) = lower($1)', [username]);
    const u = rows[0];
    // Always run scrypt so response time does not reveal whether the username exists.
    const [, saltB64, hashB64] = (u?.password_hash ?? 'scrypt$AAAAAAAAAAAAAAAAAAAAAA==$AAAA').split('$');
    const expected = Buffer.from(hashB64!, 'base64');
    const actual = await scrypt(password, Buffer.from(saltB64!, 'base64'), 32);
    if (!u || expected.length !== actual.length || !timingSafeEqual(expected, actual)) throw new DbError('BAD_LOGIN', 'Wrong username or password.');
    const token = randomBytes(32).toString('base64url');
    const name = sanitizeName(displayName ?? '') ?? (u.username as string).slice(0, 10);
    const s = await this.db.query<{ id: string }>('INSERT INTO sessions (token_hash, user_id, display_name) VALUES ($1, $2, $3) RETURNING id', [hashToken(token), u.id, name]);
    return { token, session: { id: s.rows[0]!.id, userId: u.id, username: u.username, displayName: name } };
  }

  // ------------------------------------------------------------ lobbies
  /** Creates a lobby with a fresh unique code and seats the host. Retries on the (vanishingly rare) code collision. */
  async createLobby(hostSessionId: string, isPublic: boolean, settings: GameSettings): Promise<{ id: string; code: string }> {
    for (let attempt = 0; attempt < 8; attempt++) {
      const code = Array.from({ length: CODE_LENGTH }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join('');
      try {
        return await tx(this.db, async (c) => {
          const l = await c.query<{ id: string }>('INSERT INTO lobbies (code, host_session_id, is_public, settings) VALUES ($1, $2, $3, $4) RETURNING id', [code, hostSessionId, isPublic, settings]);
          await c.query('INSERT INTO lobby_members (lobby_id, session_id, color) VALUES ($1, $2, 0)', [l.rows[0]!.id, hostSessionId]);
          return { id: l.rows[0]!.id, code };
        });
      } catch (e) {
        if (pgCode(e) === '23505' && constraint(e) === 'lobbies_live_code') continue;
        if (pgCode(e) === '23505' && constraint(e) === 'lobby_members_one_lobby') throw new DbError('ALREADY_IN_LOBBY', 'You are already in a lobby.');
        throw e;
      }
    }
    throw new DbError('SERVER_ERROR', 'Could not allocate a lobby code.');
  }

  /** Seats a session in a lobby atomically: lobby row lock serialises concurrent joins so capacity and colours never overflow. */
  async joinLobby(lobbyId: string, sessionId: string): Promise<{ color: number }> {
    return tx(this.db, async (c) => {
      const l = await c.query('SELECT status, settings FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      if (!l.rowCount) throw new DbError('NOT_FOUND', 'Lobby not found.');
      const { status, settings } = l.rows[0];
      if (status === 'closed') throw new DbError('CLOSED', 'That lobby has closed.');
      if (status === 'in_game') throw new DbError('IN_PROGRESS', 'That game is already in progress.');
      const ban = await c.query(`SELECT 1 FROM lobby_removals WHERE lobby_id = $1 AND session_id = $2 AND kind = 'ban'`, [lobbyId, sessionId]);
      if (ban.rowCount) throw new DbError('BANNED', 'You were banned from this lobby.');
      const m = await c.query<{ color: number }>('SELECT color FROM lobby_members WHERE lobby_id = $1 AND left_at IS NULL', [lobbyId]);
      if (m.rowCount! >= (settings.maxPlayers as number)) throw new DbError('LOBBY_FULL', 'That lobby is full.');
      const taken = new Set(m.rows.map((r) => r.color));
      const color = COLORS.find((col) => !taken.has(col.id))!.id;
      try {
        await c.query('INSERT INTO lobby_members (lobby_id, session_id, color) VALUES ($1, $2, $3)', [lobbyId, sessionId, color]);
      } catch (e) {
        if (pgCode(e) === '23505' && constraint(e) === 'lobby_members_one_lobby') throw new DbError('ALREADY_IN_LOBBY', 'You are already in another lobby.');
        throw e;
      }
      return { color };
    });
  }

  /** Removes a member; transfers host or closes the lobby in the same transaction. */
  async leaveLobby(lobbyId: string, sessionId: string, opts: { newHost: string | null; removal?: { by: string; kind: 'kick' | 'ban' } }): Promise<void> {
    await tx(this.db, async (c) => {
      await c.query('SELECT 1 FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      await c.query('UPDATE lobby_members SET left_at = now() WHERE lobby_id = $1 AND session_id = $2 AND left_at IS NULL', [lobbyId, sessionId]);
      if (opts.removal) {
        await c.query(
          `INSERT INTO lobby_removals (lobby_id, session_id, by_session_id, kind) VALUES ($1, $2, $3, $4)
           ON CONFLICT (lobby_id, session_id) WHERE kind = 'ban' DO NOTHING`,
          [lobbyId, sessionId, opts.removal.by, opts.removal.kind],
        );
      }
      if (opts.newHost) await c.query('UPDATE lobbies SET host_session_id = $2 WHERE id = $1', [lobbyId, opts.newHost]);
      else await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE id = $1 AND status <> 'closed'`, [lobbyId]);
    });
  }

  async setCosmetics(lobbyId: string, sessionId: string, color: number, hat: string, pet: string): Promise<void> {
    try {
      await this.db.query('UPDATE lobby_members SET color = $3, hat = $4, pet = $5 WHERE lobby_id = $1 AND session_id = $2 AND left_at IS NULL', [lobbyId, sessionId, color, hat, pet]);
    } catch (e) {
      if (pgCode(e) === '23505') throw new DbError('COLOR_TAKEN', 'That colour is taken.');
      throw e;
    }
  }

  async updateLobby(lobbyId: string, fields: { settings?: GameSettings; isPublic?: boolean }): Promise<void> {
    if (fields.settings) GameSettingsSchema.parse(fields.settings);
    await this.db.query('UPDATE lobbies SET settings = COALESCE($2, settings), is_public = COALESCE($3, is_public) WHERE id = $1', [lobbyId, fields.settings ?? null, fields.isPublic ?? null]);
  }

  async findLiveLobbyByCode(code: string): Promise<{ id: string; status: string } | null> {
    const { rows } = await this.db.query(`SELECT id, status FROM lobbies WHERE code = $1 AND status <> 'closed'`, [code]);
    return rows[0] ?? null;
  }

  async wasRecentlyClosed(code: string): Promise<boolean> {
    const { rowCount } = await this.db.query(`SELECT 1 FROM lobbies WHERE code = $1 AND status = 'closed' AND closed_at > now() - interval '1 day' LIMIT 1`, [code]);
    return (rowCount ?? 0) > 0;
  }

  // ------------------------------------------------------------ matches
  async startMatch(lobbyId: string, settings: GameSettings, players: Array<{ sessionId: string; userId: string | null; name: string; color: number; role: Role; tasksAssigned: number }>): Promise<string> {
    return tx(this.db, async (c) => {
      const l = await c.query('SELECT status FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      if (l.rows[0]?.status !== 'open') throw new DbError('INVALID_ACTION', 'Lobby is not open.');
      const m = await c.query<{ id: string }>('INSERT INTO matches (lobby_id, map, settings) VALUES ($1, $2, $3) RETURNING id', [lobbyId, settings.map, settings]);
      const matchId = m.rows[0]!.id;
      for (const p of players) {
        await c.query(
          'INSERT INTO match_players (match_id, session_id, user_id, display_name, color, role, tasks_assigned) VALUES ($1,$2,$3,$4,$5,$6,$7)',
          [matchId, p.sessionId, p.userId, p.name, p.color, p.role, p.tasksAssigned],
        );
      }
      await c.query(`UPDATE lobbies SET status = 'in_game' WHERE id = $1`, [lobbyId]);
      return matchId;
    });
  }

  async appendEvents(c: Db | Tx, matchId: string, events: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>): Promise<void> {
    if (!events.length) return;
    const vals: unknown[] = [];
    const tuples = events.map((e, i) => {
      vals.push(matchId, e.seq, e.kind, e.actor, e.target, e.payload);
      const b = i * 6;
      return `($${b + 1},$${b + 2},$${b + 3},$${b + 4},$${b + 5},$${b + 6})`;
    });
    await c.query(`INSERT INTO match_events (match_id, seq, kind, actor, target, payload) VALUES ${tuples.join(',')}`, vals);
  }

  async logEvents(matchId: string, events: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>): Promise<void> {
    await this.appendEvents(this.db, matchId, events);
  }

  /** Finalises a match, its players, the lobby and every account's stats in ONE transaction. */
  async endMatch(
    lobbyId: string,
    matchId: string,
    result: { winner: Role | null; reason: EndReason | 'aborted' },
    players: Array<{ sessionId: string; userId: string | null; role: Role; tasksCompleted: number; kills: number; died: boolean; ejected: boolean; killed: boolean; leftEarly: boolean; emergencies: number; reports: number }>,
    trailingEvents: Array<{ seq: number; kind: string; actor: string | null; target: string | null; payload: object }>,
    lobbyStatusAfter: 'open' | 'closed',
  ): Promise<void> {
    await tx(this.db, async (c) => {
      await c.query('SELECT 1 FROM lobbies WHERE id = $1 FOR UPDATE', [lobbyId]);
      await this.appendEvents(c, matchId, trailingEvents);
      const upd = await c.query('UPDATE matches SET ended_at = now(), winner = $2, end_reason = $3 WHERE id = $1 AND ended_at IS NULL', [matchId, result.winner, result.reason]);
      if (!upd.rowCount) throw new DbError('INVALID_ACTION', 'Match already ended.');
      for (const p of players) {
        const won = result.winner ? p.role === result.winner : null;
        await c.query(
          `UPDATE match_players SET tasks_completed = $3, kills = $4, died = $5, ejected = $6, left_early = $7, won = $8 WHERE match_id = $1 AND session_id = $2`,
          [matchId, p.sessionId, p.tasksCompleted, p.kills, p.died, p.ejected, p.leftEarly, won],
        );
        if (p.userId && result.winner) {
          const crew = p.role === 'crew' ? 1 : 0;
          await c.query(
            `INSERT INTO user_stats (user_id) VALUES ($1) ON CONFLICT (user_id) DO NOTHING`, [p.userId]);
          await c.query(
            `UPDATE user_stats SET games_played = games_played + 1, crew_games = crew_games + $2, mimic_games = mimic_games + $3,
               crew_wins = crew_wins + $4, mimic_wins = mimic_wins + $5, kills = kills + $6, tasks_completed = tasks_completed + $7,
               times_ejected = times_ejected + $8, times_killed = times_killed + $9, emergencies_called = emergencies_called + $10,
               bodies_reported = bodies_reported + $11, updated_at = now() WHERE user_id = $1`,
            [p.userId, crew, 1 - crew, won && crew ? 1 : 0, won && !crew ? 1 : 0, p.kills, p.tasksCompleted, p.ejected ? 1 : 0, p.killed ? 1 : 0, p.emergencies, p.reports],
          );
        }
      }
      if (lobbyStatusAfter === 'open') await c.query(`UPDATE lobbies SET status = 'open' WHERE id = $1 AND status = 'in_game'`, [lobbyId]);
      else await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE id = $1 AND status <> 'closed'`, [lobbyId]);
    });
  }

  async insertChat(lobbyId: string, matchId: string | null, sessionId: string, channel: 'lobby' | 'meeting' | 'ghost', body: string): Promise<void> {
    await this.db.query('INSERT INTO chat_messages (lobby_id, match_id, session_id, channel, body) VALUES ($1,$2,$3,$4,$5)', [lobbyId, matchId, sessionId, channel, body]);
  }

  // ------------------------------------------------------------ presets, stats, history
  async listPresets(userId: string) {
    const { rows } = await this.db.query('SELECT id, name, settings, updated_at FROM settings_presets WHERE user_id = $1 ORDER BY name', [userId]);
    return rows;
  }
  async savePreset(userId: string, name: string, settings: GameSettings): Promise<string> {
    const clean = name.trim();
    if (clean.length < 1 || clean.length > 24) throw new DbError('BAD_NAME', 'Preset name must be 1–24 characters.');
    const valid = GameSettingsSchema.parse(settings);
    const { rows } = await this.db.query<{ id: string }>(
      `INSERT INTO settings_presets (user_id, name, settings) VALUES ($1, $2, $3)
       ON CONFLICT (user_id, name) DO UPDATE SET settings = EXCLUDED.settings, updated_at = now() RETURNING id`,
      [userId, clean, valid],
    );
    return rows[0]!.id;
  }
  async deletePreset(userId: string, id: string): Promise<boolean> {
    const r = await this.db.query('DELETE FROM settings_presets WHERE id = $1 AND user_id = $2', [id, userId]);
    return (r.rowCount ?? 0) > 0;
  }
  async getPreset(userId: string, id: string): Promise<GameSettings | null> {
    const { rows } = await this.db.query('SELECT settings FROM settings_presets WHERE id = $1 AND user_id = $2', [id, userId]);
    if (!rows[0]) return null;
    const parsed = GameSettingsSchema.safeParse(rows[0].settings);
    return parsed.success ? parsed.data : null;
  }
  async getStats(userId: string) {
    const { rows } = await this.db.query('SELECT * FROM user_stats WHERE user_id = $1', [userId]);
    return rows[0] ?? null;
  }
  async getHistory(sessionOrUser: { userId: string | null; sessionId: string }, limit = 20) {
    const { rows } = await this.db.query(
      `SELECT m.id, m.map, m.started_at, m.ended_at, m.winner, m.end_reason, mp.role, mp.won, mp.kills, mp.tasks_completed, mp.tasks_assigned, mp.died, mp.ejected
         FROM match_players mp JOIN matches m ON m.id = mp.match_id
        WHERE (CASE WHEN $1::uuid IS NOT NULL THEN mp.user_id = $1 ELSE mp.session_id = $2 END) AND m.ended_at IS NOT NULL
        ORDER BY m.started_at DESC LIMIT $3`,
      [sessionOrUser.userId, sessionOrUser.sessionId, limit],
    );
    return rows;
  }

  /** Called at boot: rooms live in process memory, so anything left live by a previous process is closed out cleanly. */
  async recoverAfterRestart(): Promise<{ lobbies: number; matches: number }> {
    return tx(this.db, async (c) => {
      const m = await c.query(`UPDATE matches SET ended_at = now(), end_reason = 'aborted' WHERE ended_at IS NULL`);
      await c.query(`UPDATE lobby_members SET left_at = now() WHERE left_at IS NULL`);
      const l = await c.query(`UPDATE lobbies SET status = 'closed', closed_at = now() WHERE status <> 'closed'`);
      return { lobbies: l.rowCount ?? 0, matches: m.rowCount ?? 0 };
    });
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/game'
cat > 'server/src/game/game.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import {
  BASE_SPEED, BASE_VISION, DOOR_CLOSE_MS, DOOR_COOLDOWN_MS, EJECTION_MS, GHOST_SPEED_MULT, HULL_TIMER_MS, INITIAL_KILL_COOLDOWN_MS,
  INITIAL_SABOTAGE_COOLDOWN_MS, INPUT_DT, INTERACT_RANGE, KILL_DISTANCES, LIGHT_SWITCH_COUNT, LIGHTS_OUT_MIN_VISION, LIGHTS_OUT_VISION_MULT,
  MAPS, MEETING_INTRO_MS, REACTOR_TIMER_MS, REPORT_RANGE, ROLE_REVEAL_MS, SABOTAGE_COOLDOWN_MS, VOTE_RESULTS_MS,
  buildGrid, canSee, dist, moveWithCollision, roomAt, sanitizeInput, stationPoint, TILE_FLOOR,
  type BodyView, type ClientMsg, type EjectionView, type EndReason, type GameSettings, type Grid, type MapDef, type MeetingStage,
  type MeetingView, type PlayerView, type Point, type Role, type RosterEntry, type SabotageKind, type ServerMsg, type Snapshot,
  type TaskDef, type TaskView, type Hat, type Pet,
} from '@driftwatch/shared';

export type GamePhase = 'reveal' | 'playing' | 'meeting' | 'ejection' | 'ended';

export interface GamePlayerInit { id: string; name: string; color: number; hat: Hat; pet: Pet; role: Role }

export interface GameHooks {
  send(to: string, msg: ServerMsg): void;
  log(kind: string, actor: string | null, target: string | null, payload?: object): void;
  ended(result: GameResult): void;
  isConnected(id: string): boolean;
}

export interface PlayerStats { id: string; role: Role; tasksCompleted: number; kills: number; died: boolean; ejected: boolean; killed: boolean; leftEarly: boolean; emergencies: number; reports: number; tasksAssigned: number }
export interface GameResult { winner: Role; reason: EndReason; stats: PlayerStats[] }

interface TaskState { def: TaskDef; stage: number }
interface Input { seq: number; dx: number; dy: number }

export interface GPlayer extends GamePlayerInit {
  alive: boolean;
  removed: boolean; // left the match for good
  deathRevealed: boolean; // living players learn about a death only at the next meeting
  x: number; y: number; facing: 1 | -1; moving: boolean; idleTicks: number;
  inputs: Input[]; credit: number; lastSeq: number;
  inVent: string | null;
  tasks: TaskState[];
  activeTask: { taskId: string; stage: number; startedAt: number } | null;
  activeFix: { station: string; kind: SabotageKind; openedAt: number } | null;
  console: 'monitors' | 'ops' | null;
  killReadyAt: number;
  emergencyLeft: number;
  stats: { kills: number; tasksCompleted: number; ejected: boolean; killed: boolean; emergencies: number; reports: number };
}

interface Sabotage {
  kind: SabotageKind;
  endsAt: number | null;
  switches: boolean[];
  holders: [string | null, string | null];
  hullDone: [boolean, boolean];
  code: string;
}

interface Meeting {
  stage: MeetingStage;
  caller: string;
  reason: 'emergency' | 'body';
  bodyVictim: string | null;
  stageEndsAt: number;
  votes: Map<string, string>; // voter -> target id | 'skip'
  results: MeetingView['results'];
}

const MAX_INPUT_QUEUE = 30;
const MAX_CREDIT = 8;
const CAMERA_RANGE = 6.5;
const EMERGENCY_RANGE = 2.6; // from the button's centre (the table is 4×3)

export class Game {
  readonly map: MapDef;
  readonly grid: Grid;
  phase: GamePhase = 'reveal';
  phaseEndsAt: number;
  players = new Map<string, GPlayer>();
  bodies: Array<BodyView> = [];
  doorClosedUntil: number[];
  doorReadyAt: Record<string, number> = {};
  sabotage: Sabotage | null = null;
  sabotageReadyAt: number;
  emergencyReadyAt: number;
  meeting: Meeting | null = null;
  ejection: EjectionView | null = null;
  taskBarAtMeeting = 0;
  private bodySeq = 0;
  private result: GameResult | null = null;

  constructor(readonly settings: GameSettings, inits: GamePlayerInit[], private now: number, private rng: () => number, private hooks: GameHooks) {
    this.map = MAPS[settings.map];
    this.grid = buildGrid(this.map);
    this.doorClosedUntil = this.map.doors.map(() => 0);
    this.phaseEndsAt = now + ROLE_REVEAL_MS;
    const playStart = this.phaseEndsAt;
    this.sabotageReadyAt = playStart + INITIAL_SABOTAGE_COOLDOWN_MS;
    this.emergencyReadyAt = playStart + settings.emergencyCooldown * 1000;
    const commons = this.pick(this.map.tasks.filter((t) => t.kind === 'common'), settings.commonTasks);
    const spawns = this.spawnPoints(inits.length);
    inits.forEach((p, i) => {
      const tasks = [...commons, ...this.pick(this.map.tasks.filter((t) => t.kind === 'long'), settings.longTasks), ...this.pick(this.map.tasks.filter((t) => t.kind === 'short'), settings.shortTasks)];
      const sp = spawns[i]!;
      this.players.set(p.id, {
        ...p, alive: true, removed: false, deathRevealed: false, x: sp.x, y: sp.y, facing: sp.x < this.map.spawn.x ? 1 : -1, moving: false, idleTicks: 0,
        inputs: [], credit: 0, lastSeq: -1, inVent: null, tasks: tasks.map((def) => ({ def, stage: 0 })), activeTask: null, activeFix: null, console: null,
        killReadyAt: playStart + INITIAL_KILL_COOLDOWN_MS, emergencyLeft: settings.emergencyMeetings,
        stats: { kills: 0, tasksCompleted: 0, ejected: false, killed: false, emergencies: 0, reports: 0 },
      });
    });
    hooks.log('start', null, null, { roles: Object.fromEntries(inits.map((p) => [p.id, p.role])) });
  }

  // ================================================================ helpers
  private pick<T>(pool: T[], n: number): T[] {
    const a = [...pool];
    for (let i = a.length - 1; i > 0; i--) { const j = Math.floor(this.rng() * (i + 1)); [a[i], a[j]] = [a[j]!, a[i]!]; }
    return a.slice(0, Math.min(n, a.length));
  }

  /** Evenly spaced points on a ring around the emergency table; every one verified to be free floor. */
  spawnPoints(n: number): Point[] {
    const out: Point[] = [];
    const c = this.map.spawn;
    for (let i = 0; i < n; i++) {
      const a = (i / n) * Math.PI * 2 - Math.PI / 2;
      let rad = 2.9;
      let p = { x: c.x + Math.cos(a) * rad, y: c.y + Math.sin(a) * rad * 0.85 };
      while (!this.isFree(p) && rad < 6) { rad += 0.25; p = { x: c.x + Math.cos(a) * rad, y: c.y + Math.sin(a) * rad * 0.85 }; }
      out.push(p);
    }
    return out;
  }
  private isFree(p: Point): boolean {
    const moved = moveWithCollision(this.grid, p, 0, 0, [], false);
    for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
      const tx = Math.floor(p.x + dx * 0.33), ty = Math.floor(p.y + dy * 0.33);
      if (this.grid.cells[ty * this.grid.w + tx] !== TILE_FLOOR) return false;
    }
    return moved.x === p.x && moved.y === p.y;
  }

  closedDoors(): boolean[] { return this.doorClosedUntil.map((t) => t > this.now); }
  private live(): GPlayer[] { return [...this.players.values()].filter((p) => !p.removed); }
  private near(p: Point, station: string, range = INTERACT_RANGE): boolean { return dist(p, stationPoint(this.map, station)) <= range; }
  private isCritical(): boolean { return this.sabotage?.kind === 'reactor' || this.sabotage?.kind === 'hull'; }
  private commsDown(): boolean { return this.sabotage?.kind === 'comms'; }

  totalTasks(): { done: number; total: number } {
    let done = 0, total = 0;
    for (const p of this.live()) if (p.role === 'crew') for (const t of p.tasks) { total++; if (t.stage >= t.def.stages.length) done++; }
    return { done, total };
  }

  roster(viewer: string): RosterEntry[] {
    const v = this.players.get(viewer);
    const seesTruth = !v || !v.alive || this.phase === 'ended';
    return [...this.players.values()].filter((p) => !p.removed || this.phase === 'ended').map((p) => ({
      id: p.id, name: p.name, color: p.color, hat: p.hat, pet: p.pet,
      alive: seesTruth ? p.alive : p.alive || !p.deathRevealed,
      connected: this.hooks.isConnected(p.id),
    }));
  }

  private broadcastPhase(): void {
    for (const p of this.players.values()) if (!p.removed) this.hooks.send(p.id, { t: 'phase', phase: this.phase, endsAt: this.phase === 'playing' ? null : this.phaseEndsAt, roster: this.roster(p.id) });
  }

  private closeInteractions(p: GPlayer): void {
    p.activeTask = null;
    p.console = null;
    if (p.activeFix) this.releaseHold(p.id);
    p.activeFix = null;
  }

  private releaseHold(id: string): void {
    const s = this.sabotage;
    if (s?.kind === 'reactor') s.holders = s.holders.map((h) => (h === id ? null : h)) as [string | null, string | null];
  }

  // ================================================================ connection lifecycle
  setConnected(id: string, connected: boolean): void {
    const p = this.players.get(id);
    if (!p) return;
    if (!connected) { p.inputs = []; p.moving = false; this.closeInteractions(p); }
    this.broadcastPhase();
    if (!connected && this.meeting) this.maybeEndVoting();
  }

  /** Permanently removes a player (left, kicked by grace timeout). Their tasks leave the bar, their votes vanish. */
  removePlayer(id: string): void {
    const p = this.players.get(id);
    if (!p || p.removed || this.phase === 'ended') return;
    this.closeInteractions(p);
    p.removed = true;
    p.inVent = null;
    this.hooks.log('leave', id, null, { alive: p.alive });
    if (this.meeting) {
      this.meeting.votes.delete(id);
      for (const [voter, target] of this.meeting.votes) if (target === id) this.meeting.votes.delete(voter);
    }
    if (this.checkWin(p.role === 'mimic' ? 'mimics_left' : 'crew_left')) return;
    this.broadcastPhase();
    if (this.meeting) { this.broadcastMeeting(); this.maybeEndVoting(); }
  }

  // ================================================================ message handling
  handle(id: string, msg: ClientMsg, now: number): string | null {
    this.now = now;
    const p = this.players.get(id);
    if (!p || p.removed || this.phase === 'ended') return 'Not in this game.';
    switch (msg.t) {
      case 'input': {
        if (p.inputs.length >= MAX_INPUT_QUEUE) return null; // flood: drop silently, reconciliation corrects the client
        if (msg.seq <= p.lastSeq || (p.inputs.length && msg.seq <= p.inputs[p.inputs.length - 1]!.seq)) return null;
        const v = sanitizeInput(msg.dx, msg.dy);
        p.inputs.push({ seq: msg.seq, dx: v.dx, dy: v.dy });
        return null;
      }
      case 'task.open': return this.taskOpen(p, msg.taskId);
      case 'task.complete': return this.taskComplete(p, msg.taskId);
      case 'task.close': p.activeTask = null; return null;
      case 'kill': return this.kill(p, msg.target);
      case 'report': return this.report(p, msg.body);
      case 'emergency': return this.emergency(p);
      case 'vent.enter': return this.ventEnter(p);
      case 'vent.move': return this.ventMove(p, msg.to);
      case 'vent.exit': return this.ventExit(p);
      case 'sabotage': return this.startSabotage(p, msg.kind);
      case 'sabotage.door': return this.closeDoors(p, msg.room);
      case 'fix.open': return this.fixOpen(p, msg.station);
      case 'fix.lightSwitch': return this.flipSwitch(p, msg.index);
      case 'fix.comms': return this.fixComms(p);
      case 'fix.hold': return this.fixHold(p, msg.held);
      case 'fix.keypad': return this.fixKeypad(p, msg.code);
      case 'fix.close': if (p.activeFix) this.releaseHold(p.id); p.activeFix = null; return null;
      case 'console.open': return this.consoleOpen(p, msg.kind);
      case 'console.close': p.console = null; return null;
      case 'vote': return this.vote(p, msg.target);
      default: return 'Unsupported action.';
    }
  }

  private canAct(p: GPlayer): string | null {
    if (this.phase !== 'playing') return 'Not now.';
    if (!p.alive) return 'Ghosts cannot do that.';
    if (p.inVent) return 'Leave the duct first.';
    return null;
  }

  // ---------------------------------------------------------------- tasks
  private taskOpen(p: GPlayer, taskId: string): string | null {
    if (this.phase !== 'playing') return 'Not now.';
    if (p.role !== 'crew') return 'Mimics only have fake tasks.';
    if (p.inVent || p.activeTask || p.activeFix || p.console) return 'Busy.';
    const t = p.tasks.find((x) => x.def.id === taskId);
    if (!t || t.stage >= t.def.stages.length) return 'No such task.';
    const stage = t.def.stages[t.stage]!;
    if (!this.near(p, stage.station)) return 'Too far away.';
    p.activeTask = { taskId, stage: t.stage, startedAt: this.now };
    this.hooks.send(p.id, { t: 'task.opened', taskId, stage: t.stage, minigame: stage.minigame, startedAt: this.now });
    return null;
  }

  private taskComplete(p: GPlayer, taskId: string): string | null {
    const a = p.activeTask;
    const reject = (reason: string) => { this.hooks.send(p.id, { t: 'task.result', taskId, ok: false, reason }); return null; };
    if (this.phase !== 'playing' || !a || a.taskId !== taskId) return reject('Task is not open.');
    const t = p.tasks.find((x) => x.def.id === taskId)!;
    const stage = t.def.stages[a.stage]!;
    if (t.stage !== a.stage) return reject('Stage mismatch.');
    if (this.now - a.startedAt < stage.minMs) return reject('Too fast.');
    if (!this.near(p, stage.station)) return reject('Too far away.');
    t.stage++;
    p.activeTask = null;
    const done = t.stage >= t.def.stages.length;
    if (done) p.stats.tasksCompleted++;
    this.hooks.log('task', p.id, null, { task: taskId, stage: a.stage, done });
    this.hooks.send(p.id, { t: 'task.result', taskId, ok: true });
    if (done) this.checkWin('tasks');
    return null;
  }

  // ---------------------------------------------------------------- kills, reports, meetings
  private kill(p: GPlayer, targetId: string): string | null {
    const e = this.canAct(p); if (e) return e;
    if (p.role !== 'mimic') return 'Only mimics can do that.';
    if (this.now < p.killReadyAt) return 'Kill is on cooldown.';
    const t = this.players.get(targetId);
    if (!t || t.removed || !t.alive || t.role === 'mimic' || t.inVent) return 'Invalid target.';
    if (!canSee(this.grid, p, t, KILL_DISTANCES[this.settings.killDistance], this.closedDoors())) return 'Target out of range.';
    t.alive = false;
    t.stats.killed = true;
    this.closeInteractions(t);
    this.bodies.push({ id: `b${++this.bodySeq}`, victim: t.id, x: t.x, y: t.y });
    p.x = t.x; p.y = t.y; // the attacker lands where the victim stood
    p.inputs = [];
    p.stats.kills++;
    p.killReadyAt = this.now + this.settings.killCooldown * 1000;
    this.hooks.send(t.id, { t: 'killed', by: p.id });
    this.hooks.log('kill', p.id, t.id, { x: t.x, y: t.y, room: roomAt(this.map, t) });
    if (!this.checkWin('kills')) this.broadcastPhase();
    return null;
  }

  private report(p: GPlayer, bodyId: string): string | null {
    const e = this.canAct(p); if (e) return e;
    const b = this.bodies.find((x) => x.id === bodyId);
    if (!b) return 'No such body.';
    if (!canSee(this.grid, p, b, REPORT_RANGE, this.closedDoors())) return 'Too far away.';
    p.stats.reports++;
    this.hooks.log('report', p.id, b.victim, { room: roomAt(this.map, b) });
    this.startMeeting(p.id, 'body', b.victim);
    return null;
  }

  private emergency(p: GPlayer): string | null {
    const e = this.canAct(p); if (e) return e;
    if (dist(p, this.map.emergency) > EMERGENCY_RANGE) return 'Too far from the button.';
    if (this.isCritical()) return 'Emergency meetings cannot be called during a crisis.';
    if (p.emergencyLeft <= 0) return 'You have no emergency meetings left.';
    if (this.now < this.emergencyReadyAt) return 'The button is on cooldown.';
    p.emergencyLeft--;
    p.stats.emergencies++;
    this.hooks.log('emergency', p.id, null, {});
    this.startMeeting(p.id, 'emergency', null);
    return null;
  }

  private startMeeting(caller: string, reason: 'emergency' | 'body', victim: string | null): void {
    // A body report during a critical sabotage averts it (the crisis cannot run out during a meeting).
    if (this.isCritical()) { this.hooks.log('sabotage_averted', null, null, { kind: this.sabotage!.kind }); this.sabotage = null; this.sabotageReadyAt = this.now + SABOTAGE_COOLDOWN_MS; }
    for (const p of this.players.values()) {
      this.closeInteractions(p);
      p.inputs = []; p.moving = false; p.inVent = null;
      if (!p.alive) p.deathRevealed = true;
    }
    this.doorClosedUntil = this.doorClosedUntil.map(() => 0);
    const tb = this.totalTasks();
    this.taskBarAtMeeting = tb.total ? tb.done / tb.total : 0;
    this.phase = 'meeting';
    this.meeting = { stage: 'intro', caller, reason, bodyVictim: victim, stageEndsAt: this.now + MEETING_INTRO_MS, votes: new Map(), results: null };
    this.phaseEndsAt = this.meeting.stageEndsAt;
    this.broadcastPhase();
    this.broadcastMeeting();
  }

  private meetingView(viewer: string): MeetingView {
    const m = this.meeting!;
    return {
      stage: m.stage, caller: m.caller, reason: m.reason, bodyVictim: m.bodyVictim, stageEndsAt: m.stageEndsAt,
      voted: [...m.votes.keys()], myVote: m.votes.get(viewer) ?? null, results: m.results,
    };
  }
  private broadcastMeeting(): void {
    if (!this.meeting) return;
    for (const p of this.players.values()) if (!p.removed) this.hooks.send(p.id, { t: 'meeting', meeting: this.meetingView(p.id) });
  }

  private vote(p: GPlayer, target: string): string | null {
    const m = this.meeting;
    if (this.phase !== 'meeting' || !m || m.stage !== 'voting') return 'Voting is not open.';
    if (!p.alive) return 'Ghosts cannot vote.';
    if (m.votes.has(p.id)) return 'You already voted.';
    if (target !== 'skip') {
      const t = this.players.get(target);
      if (!t || t.removed || !t.alive) return 'Invalid vote.';
    }
    m.votes.set(p.id, target);
    this.hooks.log('vote', p.id, target === 'skip' ? null : target, {});
    this.broadcastMeeting();
    this.maybeEndVoting();
    return null;
  }

  private maybeEndVoting(): void {
    const m = this.meeting;
    if (!m || m.stage !== 'voting') return;
    const voters = this.live().filter((p) => p.alive && this.hooks.isConnected(p.id));
    if (voters.every((p) => m.votes.has(p.id))) this.finishVoting();
  }

  private finishVoting(): void {
    const m = this.meeting!;
    const votes: Record<string, string[]> = {};
    const skips: string[] = [];
    for (const [voter, target] of m.votes) {
      const v = this.players.get(voter);
      if (!v || v.removed || !v.alive) continue;
      if (target === 'skip') { skips.push(voter); continue; }
      const t = this.players.get(target);
      if (!t || t.removed || !t.alive) continue;
      (votes[target] ??= []).push(voter);
    }
    let top = skips.length, leader: string | null = null, tie = false;
    for (const [target, vs] of Object.entries(votes)) {
      if (vs.length > top) { top = vs.length; leader = target; tie = false; } else if (vs.length === top && top > 0) tie = true;
    }
    if (tie) leader = null;
    const anonymize = (ids: string[]) => (this.settings.anonymousVotes ? ids.map(() => '?') : ids);
    m.results = { votes: Object.fromEntries(Object.entries(votes).map(([k, v]) => [k, anonymize(v)])), skips: anonymize(skips), ejected: leader, tie };
    m.stage = 'results';
    m.stageEndsAt = this.now + VOTE_RESULTS_MS;
    this.phaseEndsAt = m.stageEndsAt;
    this.hooks.log('vote_result', null, leader, { votes, skips, tie });
    this.broadcastMeeting();
  }

  private beginEjection(): void {
    const m = this.meeting!;
    const ejectedId = m.results?.ejected ?? null;
    let view: EjectionView;
    if (ejectedId) {
      const e = this.players.get(ejectedId)!;
      e.alive = false; e.deathRevealed = true; e.stats.ejected = true;
      this.hooks.log('eject', null, e.id, { role: e.role });
      const left = this.live().filter((p) => p.alive && p.role === 'mimic').length;
      view = this.settings.confirmEjects
        ? { ejected: e.id, text: `${e.name} was ${e.role === 'mimic' ? 'a Mimic' : 'not a Mimic'}.`, subtext: `${left} Mimic${left === 1 ? '' : 's'} remain${left === 1 ? 's' : ''}.`, tie: false, skipped: false }
        : { ejected: e.id, text: `${e.name} was ejected.`, subtext: null, tie: false, skipped: false };
    } else {
      const tie = m.results?.tie ?? false;
      view = { ejected: null, text: `No one was ejected. (${tie ? 'Tie' : 'Skipped'})`, subtext: null, tie, skipped: !tie };
    }
    this.meeting = null;
    this.ejection = view;
    this.phase = 'ejection';
    this.phaseEndsAt = this.now + EJECTION_MS;
    this.broadcastPhase();
    for (const p of this.players.values()) if (!p.removed) this.hooks.send(p.id, { t: 'ejection', ejection: view });
  }

  private resumePlay(): void {
    if (this.checkWin(this.ejection?.ejected && this.players.get(this.ejection.ejected)?.role === 'mimic' ? 'votes' : 'kills')) return;
    this.ejection = null;
    this.bodies = [];
    const ring = this.live();
    const spawns = this.spawnPoints(ring.length);
    ring.forEach((p, i) => { p.x = spawns[i]!.x; p.y = spawns[i]!.y; p.inputs = []; p.credit = 0; p.facing = p.x < this.map.spawn.x ? 1 : -1; });
    for (const p of ring) if (p.role === 'mimic') p.killReadyAt = this.now + this.settings.killCooldown * 1000;
    this.emergencyReadyAt = this.now + this.settings.emergencyCooldown * 1000;
    if (!this.sabotage) this.sabotageReadyAt = Math.max(this.sabotageReadyAt, this.now + INITIAL_SABOTAGE_COOLDOWN_MS);
    this.phase = 'playing';
    this.broadcastPhase();
  }

  // ---------------------------------------------------------------- ducts
  private ventEnter(p: GPlayer): string | null {
    const e = this.canAct(p); if (e) return e;
    if (p.role !== 'mimic') return 'Only mimics can use ducts.';
    if (p.activeFix || p.console) return 'Busy.';
    const d = this.map.ducts.find((x) => dist(p, { x: x.x + 0.5, y: x.y + 0.5 }) <= INTERACT_RANGE);
    if (!d) return 'No duct nearby.';
    this.announceVent(d.id);
    p.inVent = d.id; p.x = d.x + 0.5; p.y = d.y + 0.5; p.inputs = []; p.moving = false;
    this.hooks.log('vent', p.id, null, { duct: d.id, action: 'enter' });
    return null;
  }
  private ventMove(p: GPlayer, to: string): string | null {
    if (this.phase !== 'playing' || !p.inVent) return 'Not in a duct.';
    const cur = this.map.ducts.find((d) => d.id === p.inVent)!;
    if (!cur.links.includes(to)) return 'Ducts are not connected.';
    const d = this.map.ducts.find((x) => x.id === to)!;
    p.inVent = d.id; p.x = d.x + 0.5; p.y = d.y + 0.5;
    return null;
  }
  private ventExit(p: GPlayer): string | null {
    if (this.phase !== 'playing' || !p.inVent) return 'Not in a duct.';
    this.announceVent(p.inVent);
    this.hooks.log('vent', p.id, null, { duct: p.inVent, action: 'exit' });
    p.inVent = null;
    return null;
  }
  /** Anyone who can see the duct sees its lid move. */
  private announceVent(ductId: string): void {
    const d = this.map.ducts.find((x) => x.id === ductId)!;
    const at = { x: d.x + 0.5, y: d.y + 0.5 };
    for (const o of this.live()) if (o.alive ? canSee(this.grid, o, at, this.visionOf(o), this.closedDoors()) : true) this.hooks.send(o.id, { t: 'event', kind: 'vent', detail: ductId });
  }

  // ---------------------------------------------------------------- sabotage
  private startSabotage(p: GPlayer, kind: SabotageKind): string | null {
    if (this.phase !== 'playing') return 'Not now.';
    if (p.role !== 'mimic') return 'Only mimics can sabotage.';
    if (this.sabotage) return 'A sabotage is already active.';
    if (this.now < this.sabotageReadyAt) return 'Sabotage is on cooldown.';
    const switches = Array.from({ length: LIGHT_SWITCH_COUNT }, () => this.rng() < 0.5);
    if (switches.every(Boolean)) switches[Math.floor(this.rng() * LIGHT_SWITCH_COUNT)] = false;
    this.sabotage = {
      kind,
      endsAt: kind === 'reactor' ? this.now + REACTOR_TIMER_MS : kind === 'hull' ? this.now + HULL_TIMER_MS : null,
      switches, holders: [null, null], hullDone: [false, false],
      code: String(Math.floor(this.rng() * 100000)).padStart(5, '0'),
    };
    this.hooks.log('sabotage', p.id, null, { kind });
    for (const o of this.live()) this.hooks.send(o.id, { t: 'event', kind: 'sabotage', detail: kind });
    return null;
  }

  private resolveSabotage(by: string | null): void {
    const kind = this.sabotage!.kind;
    this.sabotage = null;
    this.sabotageReadyAt = this.now + SABOTAGE_COOLDOWN_MS;
    for (const o of this.players.values()) o.activeFix = null;
    this.hooks.log('fixed', by, null, { kind });
    for (const o of this.live()) this.hooks.send(o.id, { t: 'event', kind: 'fixed', detail: kind });
  }

  private closeDoors(p: GPlayer, roomId: string): string | null {
    if (this.phase !== 'playing') return 'Not now.';
    if (p.role !== 'mimic') return 'Only mimics can sabotage.';
    const room = this.map.rooms.find((r) => r.id === roomId);
    if (!room?.hasDoors) return 'That room has no doors.';
    if (this.now < (this.doorReadyAt[roomId] ?? 0)) return 'Those doors are on cooldown.';
    this.map.doors.forEach((d, i) => { if (d.room === roomId) this.doorClosedUntil[i] = this.now + DOOR_CLOSE_MS; });
    this.doorReadyAt[roomId] = this.now + DOOR_COOLDOWN_MS;
    this.hooks.log('doors', p.id, null, { room: roomId });
    return null;
  }

  private fixOpen(p: GPlayer, station: string): string | null {
    const e = this.canAct(p); if (e) return e;
    if (p.activeTask || p.activeFix || p.console) return 'Busy.';
    const s = this.sabotage;
    if (!s) return 'Nothing to fix.';
    const sab = this.map.sabotage;
    const valid = s.kind === 'lights' ? station === sab.lights : s.kind === 'comms' ? station === sab.comms : s.kind === 'reactor' ? sab.reactor.includes(station) : sab.hull.includes(station);
    if (!valid) return 'Nothing to fix here.';
    if (!this.near(p, station)) return 'Too far away.';
    if (s.kind === 'hull' && s.hullDone[sab.hull.indexOf(station)]) return 'Already fixed.';
    p.activeFix = { station, kind: s.kind, openedAt: this.now };
    this.hooks.send(p.id, { t: 'fix.opened', station, kind: s.kind, ...(s.kind === 'hull' ? { code: s.code } : {}) });
    return null;
  }

  private flipSwitch(p: GPlayer, index: number): string | null {
    const s = this.sabotage;
    if (this.phase !== 'playing' || !s || s.kind !== 'lights' || p.activeFix?.kind !== 'lights') return 'Not fixing lights.';
    if (index >= LIGHT_SWITCH_COUNT) return 'Invalid switch.';
    s.switches[index] = !s.switches[index];
    if (s.switches.every(Boolean)) this.resolveSabotage(p.id);
    return null;
  }

  private fixComms(p: GPlayer): string | null {
    const s = this.sabotage;
    if (this.phase !== 'playing' || !s || s.kind !== 'comms' || p.activeFix?.kind !== 'comms') return 'Not fixing comms.';
    if (this.now - p.activeFix.openedAt < 1200) return 'Too fast.';
    if (!this.near(p, p.activeFix.station)) return 'Too far away.';
    this.resolveSabotage(p.id);
    return null;
  }

  private fixHold(p: GPlayer, held: boolean): string | null {
    const s = this.sabotage;
    if (this.phase !== 'playing' || !s || s.kind !== 'reactor' || p.activeFix?.kind !== 'reactor') return 'Not at a seal.';
    const idx = this.map.sabotage.reactor.indexOf(p.activeFix.station) as 0 | 1;
    if (!held) { if (s.holders[idx] === p.id) s.holders[idx] = null; return null; }
    if (!this.near(p, p.activeFix.station)) return 'Too far away.';
    if (s.holders[idx] && s.holders[idx] !== p.id) return 'Someone is already holding that seal.';
    s.holders[idx] = p.id;
    if (s.holders[0] && s.holders[1] && s.holders[0] !== s.holders[1]) this.resolveSabotage(p.id);
    return null;
  }

  private fixKeypad(p: GPlayer, code: string): string | null {
    const s = this.sabotage;
    if (this.phase !== 'playing' || !s || s.kind !== 'hull' || p.activeFix?.kind !== 'hull') return 'Not at a keypad.';
    if (this.now - p.activeFix.openedAt < 1000) return 'Too fast.';
    if (!this.near(p, p.activeFix.station)) return 'Too far away.';
    if (code !== s.code) return 'Wrong code.';
    s.hullDone[this.map.sabotage.hull.indexOf(p.activeFix.station)] = true;
    p.activeFix = null;
    if (s.hullDone[0] && s.hullDone[1]) this.resolveSabotage(p.id);
    return null;
  }

  // ---------------------------------------------------------------- consoles
  private consoleOpen(p: GPlayer, kind: 'monitors' | 'ops'): string | null {
    const e = this.canAct(p); if (e) return e;
    if (p.activeTask || p.activeFix || p.console) return 'Busy.';
    if (!this.near(p, kind === 'monitors' ? this.map.monitors : this.map.ops, kind === 'ops' ? 2.4 : INTERACT_RANGE)) return 'Too far away.';
    p.console = kind;
    return null;
  }

  // ================================================================ win conditions
  /** Returns true if the game ended. `hint` names the cause when the check is triggered by an event. */
  checkWin(hint: EndReason): boolean {
    if (this.phase === 'ended') return true;
    const live = this.live();
    const mimics = live.filter((p) => p.alive && p.role === 'mimic').length;
    const crew = live.filter((p) => p.alive && p.role === 'crew').length;
    // Ejections only take effect after the ejection screen (resumePlay calls this), so a meeting can only
    // change the population through someone leaving — which ends the game at once, as it should.
    let outcome: { winner: Role; reason: EndReason } | null = null;
    if (mimics === 0) outcome = { winner: 'crew', reason: hint === 'mimics_left' ? 'mimics_left' : 'votes' };
    else if (mimics >= crew) outcome = { winner: 'mimic', reason: hint === 'crew_left' ? 'crew_left' : 'kills' };
    else {
      const tb = this.totalTasks();
      if (tb.total > 0 && tb.done === tb.total) outcome = { winner: 'crew', reason: 'tasks' };
    }
    if (!outcome) return false;
    this.end(outcome.winner, outcome.reason);
    return true;
  }

  private end(winner: Role, reason: EndReason): void {
    this.phase = 'ended';
    this.meeting = null;
    for (const p of this.players.values()) { this.closeInteractions(p); p.inVent = null; }
    this.hooks.log('end', null, null, { winner, reason });
    this.result = {
      winner, reason,
      stats: [...this.players.values()].map((p) => ({
        id: p.id, role: p.role, tasksCompleted: p.stats.tasksCompleted, kills: p.stats.kills, died: !p.alive, ejected: p.stats.ejected,
        killed: p.stats.killed, leftEarly: p.removed, emergencies: p.stats.emergencies, reports: p.stats.reports,
        tasksAssigned: p.role === 'crew' ? p.tasks.length : 0,
      })),
    };
    this.hooks.ended(this.result);
  }

  // ================================================================ simulation tick
  tick(now: number): void {
    this.now = now;
    if (this.phase === 'ended') return;
    if (this.phase === 'reveal' && now >= this.phaseEndsAt) { this.phase = 'playing'; this.broadcastPhase(); }
    if (this.phase === 'meeting' && this.meeting && now >= this.meeting.stageEndsAt) this.advanceMeeting();
    if (this.phase === 'ejection' && now >= this.phaseEndsAt) this.resumePlay();
    if ((this.phase as GamePhase) === 'ended') return;

    const closed = this.closedDoors();
    for (const p of this.players.values()) {
      if (p.removed) continue;
      p.credit = Math.min(MAX_CREDIT, p.credit + 1);
      let movedThisTick = false;
      while (p.inputs.length && p.credit >= 1) {
        const inp = p.inputs.shift()!;
        p.credit--;
        p.lastSeq = inp.seq;
        if (this.phase !== 'playing' || p.inVent) continue;
        if (inp.dx === 0 && inp.dy === 0) continue;
        const speed = BASE_SPEED * this.settings.playerSpeed * (p.alive ? 1 : GHOST_SPEED_MULT) * INPUT_DT;
        const next = moveWithCollision(this.grid, p, inp.dx * speed, inp.dy * speed, closed, !p.alive);
        if (next.x !== p.x || next.y !== p.y) movedThisTick = true;
        p.x = next.x; p.y = next.y;
        if (inp.dx > 0.01) p.facing = 1; else if (inp.dx < -0.01) p.facing = -1;
      }
      p.idleTicks = movedThisTick ? 0 : p.idleTicks + 1;
      p.moving = p.idleTicks < 3;
      // Walking away from a station closes whatever was open there.
      if (p.activeTask) {
        const t = p.tasks.find((x) => x.def.id === p.activeTask!.taskId)!;
        if (!this.near(p, t.def.stages[p.activeTask.stage]!.station)) p.activeTask = null;
      }
      if (p.activeFix && !this.near(p, p.activeFix.station)) { this.releaseHold(p.id); p.activeFix = null; }
      if (p.console && !this.near(p, p.console === 'monitors' ? this.map.monitors : this.map.ops, p.console === 'ops' ? 2.4 : INTERACT_RANGE)) p.console = null;
    }

    if (this.phase === 'playing' && this.sabotage?.endsAt && now >= this.sabotage.endsAt) {
      this.hooks.log('meltdown', null, null, { kind: this.sabotage.kind });
      this.end('mimic', 'sabotage');
    }
  }

  private advanceMeeting(): void {
    const m = this.meeting!;
    if (m.stage === 'intro') {
      if (this.settings.discussionTime > 0) { m.stage = 'discussion'; m.stageEndsAt = this.now + this.settings.discussionTime * 1000; }
      else { m.stage = 'voting'; m.stageEndsAt = this.now + this.settings.votingTime * 1000; }
    } else if (m.stage === 'discussion') {
      m.stage = 'voting'; m.stageEndsAt = this.now + this.settings.votingTime * 1000;
    } else if (m.stage === 'voting') {
      this.finishVoting();
      return;
    } else {
      this.beginEjection();
      return;
    }
    this.phaseEndsAt = m.stageEndsAt;
    this.broadcastMeeting();
    if (m.stage === 'voting') this.maybeEndVoting();
  }

  // ================================================================ views
  visionOf(p: GPlayer): number {
    if (!p.alive) return Infinity;
    if (p.role === 'mimic') return BASE_VISION * this.settings.mimicVision;
    const v = BASE_VISION * this.settings.crewVision;
    return this.sabotage?.kind === 'lights' ? Math.max(LIGHTS_OUT_MIN_VISION, v * LIGHTS_OUT_VISION_MULT) : v;
  }

  private playerView(o: GPlayer): PlayerView {
    const visual = o.activeTask && this.settings.visualTasks ? (o.tasks.find((t) => t.def.id === o.activeTask!.taskId)?.def.visual ?? null) : null;
    return { id: o.id, x: round(o.x), y: round(o.y), facing: o.facing, moving: o.moving && this.phase === 'playing', ghost: !o.alive, visual, inVent: o.inVent !== null };
  }

  snapshot(viewerId: string): Snapshot | null {
    const v = this.players.get(viewerId);
    if (!v || v.removed) return null;
    const closed = this.closedDoors();
    const range = this.visionOf(v) + 0.75; // a little past the light edge so figures fade rather than pop
    const sees = (pt: Point) => !v.alive || canSee(this.grid, v, pt, range, closed);
    const players: PlayerView[] = [];
    for (const o of this.players.values()) {
      if (o.id === viewerId || o.removed) continue;
      if (o.inVent) continue; // nobody sees inside a duct
      if (!o.alive && v.alive) continue; // the living never see ghosts
      if (this.phase === 'playing' && !sees(o)) continue;
      players.push(this.playerView(o));
    }
    const commsHide = this.commsDown() && v.role === 'crew';
    const tb = this.totalTasks();
    const bar = tb.total ? tb.done / tb.total : 0;
    const taskBar = this.settings.taskBarUpdates === 'never' ? null : this.settings.taskBarUpdates === 'meetings' ? this.taskBarAtMeeting : bar;
    const s = this.sabotage;
    const snap: Snapshot = {
      t: 'snap',
      now: this.now,
      you: {
        x: round(v.x), y: round(v.y), lastSeq: v.lastSeq, alive: v.alive, role: v.role, inVent: v.inVent,
        killReadyAt: v.killReadyAt, sabotageReadyAt: this.sabotageReadyAt, doorReadyAt: v.role === 'mimic' ? this.doorReadyAt : {},
        emergencyLeft: v.emergencyLeft, emergencyReadyAt: this.emergencyReadyAt,
        activeTask: v.activeTask?.taskId ?? null, activeFix: v.activeFix?.station ?? null, console: v.console,
      },
      players,
      bodies: this.bodies.filter((b) => sees(b)),
      closedDoors: this.map.doors.filter((_, i) => closed[i]).map((d) => d.id),
      sabotage: s ? {
        kind: s.kind, endsAt: s.endsAt,
        ...(s.kind === 'lights' ? { lightSwitches: [...s.switches] } : {}),
        ...(s.kind === 'reactor' ? { reactorHeld: [s.holders[0] !== null, s.holders[1] !== null] as [boolean, boolean] } : {}),
        ...(s.kind === 'hull' ? { hullDone: [...s.hullDone] as [boolean, boolean] } : {}),
      } : null,
      taskBar,
      tasks: commsHide ? null : v.tasks.map((t): TaskView => ({
        id: t.def.id, name: t.def.name, kind: t.def.kind, stage: t.stage, done: t.stage >= t.def.stages.length,
        stages: t.def.stages.map((st) => ({ station: st.station, room: this.map.stations.find((x) => x.id === st.station)!.room, minigame: st.minigame })),
      })),
      camsInUse: [...this.players.values()].some((o) => o.console === 'monitors' && !o.removed),
    };
    if (v.console === 'monitors') {
      snap.monitorFeeds = this.commsDown() ? null : Object.fromEntries(this.map.cameras.map((c) => [c.id, {
        players: this.live().filter((o) => o.alive && !o.inVent && canSee(this.grid, c, o, CAMERA_RANGE, closed)).map((o) => this.playerView(o)),
        bodies: this.bodies.filter((b) => canSee(this.grid, c, b, CAMERA_RANGE, closed)),
      }]));
    }
    if (v.console === 'ops') {
      if (this.commsDown()) snap.opsCounts = null;
      else {
        const counts: Record<string, number> = {};
        for (const o of this.live()) if (o.alive && !o.inVent) { const r = roomAt(this.map, o); if (r) counts[r] = (counts[r] ?? 0) + 1; }
        for (const b of this.bodies) { const r = roomAt(this.map, b); if (r) counts[r] = (counts[r] ?? 0) + 1; }
        snap.opsCounts = counts;
      }
    }
    return snap;
  }

  /** Full re-sync for a reconnecting client. */
  resync(id: string): void {
    const p = this.players.get(id);
    if (!p || p.removed) return;
    const mimics = p.role === 'mimic' ? [...this.players.values()].filter((o) => o.role === 'mimic').map((o) => o.id) : [];
    this.hooks.send(id, { t: 'game.start', role: p.role, mimics, roster: this.roster(id), map: this.settings.map, settings: this.settings });
    this.hooks.send(id, { t: 'phase', phase: this.phase, endsAt: this.phase === 'playing' ? null : this.phaseEndsAt, roster: this.roster(id) });
    if (this.meeting) this.hooks.send(id, { t: 'meeting', meeting: this.meetingView(id) });
    if (this.ejection && this.phase === 'ejection') this.hooks.send(id, { t: 'ejection', ejection: this.ejection });
  }
}

const round = (n: number) => Math.round(n * 1000) / 1000;
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/game'
cat > 'server/src/game/manager.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/game'
cat > 'server/src/game/room.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { randomInt } from 'node:crypto';
import {
  GAME_GRACE_MS, GAME_OVER_MS, LOBBY_GRACE_MS, MIN_PLAYERS, START_COUNTDOWN_MS, maxMimicsFor, mergeSettings,
  type ClientMsg, type ErrorCode, type GameSettings, type Hat, type LobbyPlayer, type LobbyState, type LobbySummary, type Pet, type Phase, type Role, type ServerMsg,
} from '@driftwatch/shared';
import { Game, type GameResult } from './game.js';
import type { Repo } from '../db/repo.js';

export interface Member {
  id: string;
  name: string;
  userId: string | null;
  color: number;
  hat: Hat;
  pet: Pet;
  joinedAt: number;
  connected: boolean;
  disconnectedAt: number | null;
}

export interface RoomDeps {
  repo: Pick<Repo, 'joinLobby' | 'leaveLobby' | 'setCosmetics' | 'updateLobby' | 'startMatch' | 'endMatch' | 'logEvents' | 'insertChat'>;
  send(sessionId: string, msg: ServerMsg): void;
  isConnected(sessionId: string): boolean;
  onChanged(room: Room): void; // lobby list may need refreshing
  onClosed(room: Room): void;
  now(): number;
  rng(): number;
}

export class RoomError extends Error {
  constructor(public code: ErrorCode, message: string) { super(message); }
}

type RoomPhase = 'lobby' | 'countdown' | 'starting' | 'game' | 'ended';
interface PendingEvent { seq: number; kind: string; actor: string | null; target: string | null; payload: object }

export class Room {
  members = new Map<string, Member>();
  phase: RoomPhase = 'lobby';
  countdownEndsAt: number | null = null;
  endedUntil = 0;
  game: Game | null = null;
  matchId: string | null = null;
  closed = false;
  private queue: Promise<unknown> = Promise.resolve();
  private events: PendingEvent[] = [];
  private eventSeq = 0;
  private lastFlush = 0;
  private lastResult: { msg: ServerMsg; roles: Record<string, Role> } | null = null;
  private matchUsers = new Map<string, string | null>(); // session -> account, captured at start so leavers keep their stats

  constructor(readonly id: string, readonly code: string, public hostId: string, public isPublic: boolean, public settings: GameSettings, private deps: RoomDeps) {}

  /** Serialises every async mutation of this room: no two lobby operations ever interleave. */
  run<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.queue.then(() => (this.closed ? Promise.reject(new RoomError('CLOSED', 'That lobby has closed.')) : fn()));
    this.queue = next.catch(() => undefined);
    return next;
  }

  get publicPhase(): Phase {
    if (this.phase === 'game') return this.game!.phase;
    if (this.phase === 'starting') return 'countdown';
    return this.phase;
  }

  // ================================================================ views
  lobbyState(): LobbyState {
    return {
      code: this.code, isPublic: this.isPublic, hostId: this.hostId, phase: this.publicPhase, settings: this.settings,
      countdownEndsAt: this.phase === 'countdown' ? this.countdownEndsAt : null,
      players: [...this.members.values()].sort((a, b) => a.joinedAt - b.joinedAt).map((m): LobbyPlayer => ({
        id: m.id, name: m.name, color: m.color, hat: m.hat, pet: m.pet, isHost: m.id === this.hostId, connected: m.connected, isAccount: m.userId !== null,
      })),
    };
  }

  summary(): LobbySummary | null {
    if (!this.isPublic || this.phase !== 'lobby' || this.members.size >= this.settings.maxPlayers) return null;
    return { code: this.code, hostName: this.members.get(this.hostId)?.name ?? '?', players: this.members.size, maxPlayers: this.settings.maxPlayers, map: this.settings.map, mimics: this.settings.mimicCount };
  }

  broadcast(msg: ServerMsg, filter?: (m: Member) => boolean): void {
    for (const m of this.members.values()) if (!filter || filter(m)) this.deps.send(m.id, msg);
  }
  private pushLobby(): void { this.broadcast({ t: 'lobby', state: this.lobbyState() }); this.deps.onChanged(this); }

  // ================================================================ membership
  /** Seats a new member (DB first). If already a member, this is a resume. */
  join(session: { id: string; name: string; userId: string | null }): Promise<void> {
    return this.run(async () => {
      const existing = this.members.get(session.id);
      if (existing) { this.resume(session.id); return; }
      if (this.phase !== 'lobby' && this.phase !== 'countdown') throw new RoomError('IN_PROGRESS', 'That game is already in progress.');
      if (this.members.size >= this.settings.maxPlayers) throw new RoomError('LOBBY_FULL', 'That lobby is full.');
      const { color } = await this.deps.repo.joinLobby(this.id, session.id);
      this.members.set(session.id, { id: session.id, name: session.name, userId: session.userId, color, hat: 'none', pet: 'none', joinedAt: this.deps.now(), connected: true, disconnectedAt: null });
      this.pushLobby();
    });
  }

  /** Re-attaches a returning socket and sends a full state re-sync. */
  resume(id: string): void {
    const m = this.members.get(id);
    if (!m) return;
    m.connected = true;
    m.disconnectedAt = null;
    this.deps.send(id, { t: 'lobby', state: this.lobbyState() });
    if (this.phase === 'game' && this.game) { this.game.setConnected(id, true); this.game.resync(id); }
    else if (this.phase === 'ended' && this.lastResult) this.deps.send(id, this.lastResult.msg);
    this.pushLobby();
  }

  disconnected(id: string): void {
    const m = this.members.get(id);
    if (!m || !m.connected) return;
    m.connected = false;
    m.disconnectedAt = this.deps.now();
    if (this.phase === 'game') this.game?.setConnected(id, false);
    this.pushLobby();
  }

  leave(id: string, reason: 'left' | 'kicked' | 'banned' | 'timeout', by?: string): Promise<void> {
    return this.run(() => this.removeMember(id, reason, by));
  }

  private async removeMember(id: string, reason: 'left' | 'kicked' | 'banned' | 'timeout', by?: string): Promise<void> {
    if (!this.members.has(id)) return;
    const remaining = [...this.members.values()].filter((m) => m.id !== id).sort((a, b) => Number(b.connected) - Number(a.connected) || a.joinedAt - b.joinedAt);
    const newHost = this.hostId === id ? (remaining[0]?.id ?? null) : remaining.length ? this.hostId : null;
    await this.deps.repo.leaveLobby(this.id, id, { newHost, ...(reason === 'kicked' || reason === 'banned' ? { removal: { by: by!, kind: reason === 'banned' ? 'ban' as const : 'kick' as const } } : {}) });
    this.members.delete(id);
    this.deps.send(id, { t: 'lobby.left', reason: reason === 'timeout' ? 'left' : reason });
    if (!newHost) { this.close(); return; }
    this.hostId = newHost;
    if (this.phase === 'game') this.game?.removePlayer(id);
    // A departure that makes the pending start invalid cancels the countdown.
    if (this.phase === 'countdown' && this.startableError()) { this.phase = 'lobby'; this.countdownEndsAt = null; }
    this.pushLobby();
  }

  private close(): void {
    this.closed = true;
    this.deps.onClosed(this);
  }

  // ================================================================ lobby actions
  async handleLobby(id: string, msg: ClientMsg): Promise<void> {
    const isHost = id === this.hostId;
    const needHost = () => { if (!isHost) throw new RoomError('NOT_HOST', 'Only the host can do that.'); };
    const needLobby = () => { if (this.phase !== 'lobby') throw new RoomError('INVALID_ACTION', 'Settings are locked right now.'); };
    switch (msg.t) {
      case 'lobby.cosmetics':
        return this.run(async () => {
          if (this.phase !== 'lobby' && this.phase !== 'countdown' && this.phase !== 'ended') throw new RoomError('INVALID_ACTION', 'Not during a game.');
          const me = this.members.get(id)!;
          if ([...this.members.values()].some((m) => m.id !== id && m.color === msg.color)) throw new RoomError('COLOR_TAKEN', 'That colour is taken.');
          await this.deps.repo.setCosmetics(this.id, id, msg.color, msg.hat, msg.pet);
          me.color = msg.color; me.hat = msg.hat; me.pet = msg.pet;
          this.pushLobby();
        });
      case 'lobby.settings':
        return this.run(async () => {
          needHost(); needLobby();
          const merged = mergeSettings(this.settings, msg.patch);
          if (!merged.ok) throw new RoomError('BAD_SETTINGS', merged.error);
          if (merged.value.maxPlayers < this.members.size) throw new RoomError('BAD_SETTINGS', `There are already ${this.members.size} players here.`);
          await this.deps.repo.updateLobby(this.id, { settings: merged.value });
          this.settings = merged.value;
          this.pushLobby();
        });
      case 'lobby.visibility':
        return this.run(async () => {
          needHost(); needLobby();
          await this.deps.repo.updateLobby(this.id, { isPublic: msg.isPublic });
          this.isPublic = msg.isPublic;
          this.pushLobby();
        });
      case 'lobby.kick':
        return this.run(async () => {
          needHost();
          if (this.phase !== 'lobby' && this.phase !== 'countdown') throw new RoomError('INVALID_ACTION', 'You can only remove players in the lobby.');
          if (msg.target === id || !this.members.has(msg.target)) throw new RoomError('INVALID_ACTION', 'Invalid player.');
          await this.removeMember(msg.target, msg.ban ? 'banned' : 'kicked', id);
        });
      case 'lobby.start':
        return this.run(async () => {
          needHost(); needLobby();
          const err = this.startableError();
          if (err) throw err;
          this.phase = 'countdown';
          this.countdownEndsAt = this.deps.now() + START_COUNTDOWN_MS;
          this.pushLobby();
        });
      case 'lobby.cancelStart':
        return this.run(async () => {
          needHost();
          if (this.phase !== 'countdown') return;
          this.phase = 'lobby'; this.countdownEndsAt = null;
          this.pushLobby();
        });
      default:
        throw new RoomError('BAD_MESSAGE', 'Unsupported lobby action.');
    }
  }

  private startableError(): RoomError | null {
    const n = [...this.members.values()].filter((m) => m.connected).length;
    if (n < MIN_PLAYERS) return new RoomError('NOT_ENOUGH_PLAYERS', `At least ${MIN_PLAYERS} connected players are needed.`);
    if (this.settings.mimicCount > maxMimicsFor(n)) return new RoomError('TOO_MANY_MIMICS', `${n} players allow at most ${maxMimicsFor(n)} Mimic${maxMimicsFor(n) === 1 ? '' : 's'}.`);
    return null;
  }

  // ================================================================ chat
  async chat(id: string, text: string): Promise<void> {
    const clean = text.replace(/[\u0000-\u001f\u007f]/g, '').trim();
    if (!clean) return;
    const m = this.members.get(id)!;
    let channel: 'lobby' | 'meeting' | 'ghost';
    let audience: (x: Member) => boolean;
    if (this.phase !== 'game') { channel = 'lobby'; audience = () => true; }
    else {
      const g = this.game!;
      const me = g.players.get(id);
      if (!me || me.removed) throw new RoomError('INVALID_ACTION', 'Not in this game.');
      const isDead = (x: Member) => { const gp = g.players.get(x.id); return !!gp && !gp.alive && !gp.removed; };
      if (!me.alive) { channel = 'ghost'; audience = isDead; }
      else if (g.phase === 'meeting' && g.meeting && g.meeting.stage !== 'intro') { channel = 'meeting'; audience = (x) => !!g.players.get(x.id) && !g.players.get(x.id)!.removed; }
      else throw new RoomError('INVALID_ACTION', 'You can only talk during meetings.');
    }
    await this.deps.repo.insertChat(this.id, channel === 'lobby' ? null : this.matchId, id, channel, clean);
    this.broadcast({ t: 'chat', channel, from: id, name: m.name, color: m.color, text: clean, at: this.deps.now() }, audience);
  }

  // ================================================================ game
  handleGame(id: string, msg: ClientMsg): string | null {
    if (this.phase !== 'game' || !this.game) return 'No game is running.';
    return this.game.handle(id, msg, this.deps.now());
  }

  private log(kind: string, actor: string | null, target: string | null, payload: object = {}): void {
    this.events.push({ seq: this.eventSeq++, kind, actor, target, payload });
  }

  private async startGame(): Promise<void> {
    const players = [...this.members.values()].filter((m) => m.connected).sort((a, b) => a.joinedAt - b.joinedAt);
    // Members who are mid-reconnect when the countdown ends lose their seat rather than join a game blind.
    for (const m of [...this.members.values()].filter((x) => !x.connected)) await this.removeMember(m.id, 'timeout');
    if (this.closed) return;
    const err = this.startableError();
    if (err) { this.phase = 'lobby'; this.countdownEndsAt = null; this.pushLobby(); this.broadcast({ t: 'error', code: err.code, message: err.message }); return; }
    const order = players.map((p) => p.id);
    for (let i = order.length - 1; i > 0; i--) { const j = randomInt(i + 1); [order[i], order[j]] = [order[j]!, order[i]!]; }
    const mimicIds = new Set(order.slice(0, this.settings.mimicCount));
    const settings = this.settings;
    const inits = players.map((m) => ({ id: m.id, name: m.name, color: m.color, hat: m.hat, pet: m.pet, role: (mimicIds.has(m.id) ? 'mimic' : 'crew') as Role }));
    this.events = []; this.eventSeq = 0;
    const game = new Game(settings, inits, this.deps.now(), this.deps.rng, {
      send: (to, msg) => this.deps.send(to, msg),
      log: (k, a, t, p) => this.log(k, a, t, p),
      ended: (r) => { void this.run(() => this.finishGame(r)).catch((e) => console.error('[room] finish failed', e)); },
      isConnected: (sid) => this.members.get(sid)?.connected ?? false,
    });
    this.matchUsers = new Map(players.map((m) => [m.id, m.userId]));
    this.matchId = await this.deps.repo.startMatch(this.id, settings, inits.map((p) => ({
      sessionId: p.id, userId: this.members.get(p.id)!.userId, name: p.name, color: p.color, role: p.role,
      tasksAssigned: p.role === 'crew' ? game.players.get(p.id)!.tasks.length : 0,
    })));
    this.game = game;
    this.phase = 'game';
    this.countdownEndsAt = null;
    for (const p of inits) {
      this.deps.send(p.id, { t: 'game.start', role: p.role, mimics: p.role === 'mimic' ? [...mimicIds] : [], roster: game.roster(p.id), map: settings.map, settings });
      this.deps.send(p.id, { t: 'phase', phase: 'reveal', endsAt: game.phaseEndsAt, roster: game.roster(p.id) });
    }
    this.pushLobby();
  }

  private async finishGame(r: GameResult): Promise<void> {
    if (!this.game || !this.matchId) return;
    const g = this.game;
    const roles = Object.fromEntries([...g.players.values()].map((p) => [p.id, p.role])) as Record<string, Role>;
    const msg: ServerMsg = { t: 'gameover', winner: r.winner, reason: r.reason, roles, roster: g.roster('') };
    this.lastResult = { msg, roles };
    this.phase = 'ended';
    this.endedUntil = this.deps.now() + GAME_OVER_MS;
    this.broadcast(msg);
    const trailing = this.events.splice(0);
    const matchId = this.matchId;
    const save = () => this.deps.repo.endMatch(this.id, matchId, { winner: r.winner, reason: r.reason }, r.stats.map((s) => ({
      sessionId: s.id, userId: this.matchUsers.get(s.id) ?? null, role: s.role, tasksCompleted: s.tasksCompleted, kills: s.kills,
      died: s.died, ejected: s.ejected, killed: s.killed, leftEarly: s.leftEarly, emergencies: s.emergencies, reports: s.reports,
    })), trailing, 'open');
    for (let attempt = 1; ; attempt++) {
      try { await save(); break; } catch (e) {
        console.error(`[room] endMatch failed (attempt ${attempt}) for match ${matchId}`, e);
        if (attempt >= 3) break;
        await new Promise((res) => setTimeout(res, 250 * attempt));
      }
    }
    this.pushLobby();
  }

  // ================================================================ tick
  tick(): void {
    if (this.closed) return;
    const now = this.deps.now();
    if (this.phase === 'countdown' && this.countdownEndsAt !== null && now >= this.countdownEndsAt) {
      this.phase = 'starting';
      void this.run(() => this.startGame()).catch((e) => {
        console.error('[room] start failed', e);
        this.phase = 'lobby'; this.countdownEndsAt = null; this.game = null; this.matchId = null;
        this.broadcast({ t: 'error', code: 'SERVER_ERROR', message: 'The game could not be started.' });
        this.pushLobby();
      });
    }
    if (this.phase === 'game' && this.game) {
      this.game.tick(now);
      if (this.phase === 'game' && this.game.phase !== 'ended') for (const m of this.members.values()) {
        if (!m.connected) continue;
        const snap = this.game.snapshot(m.id);
        if (snap) this.deps.send(m.id, snap);
      }
      if (now - this.lastFlush > 1000 && this.events.length) {
        this.lastFlush = now;
        void this.run(async () => {
          if (!this.matchId || this.phase !== 'game') return;
          const batch = this.events.splice(0);
          try { await this.deps.repo.logEvents(this.matchId, batch); }
          catch (e) { console.error('[room] event flush failed; requeueing', e); this.events.unshift(...batch); }
        });
      }
    }
    if (this.phase === 'ended' && now >= this.endedUntil) {
      this.phase = 'lobby'; this.game = null; this.matchId = null; this.lastResult = null;
      this.broadcast({ t: 'phase', phase: 'lobby', endsAt: null, roster: [] });
      this.pushLobby();
    }
    // Grace expiry for disconnected members.
    const grace = this.phase === 'game' ? GAME_GRACE_MS : LOBBY_GRACE_MS;
    for (const m of this.members.values()) {
      if (!m.connected && m.disconnectedAt !== null && now - m.disconnectedAt >= grace) {
        m.disconnectedAt = null; // prevent re-queueing while the removal is in flight
        void this.leave(m.id, 'timeout').catch((e) => console.error('[room] grace removal failed', e));
      }
    }
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src'
cat > 'server/src/index.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/net'
cat > 'server/src/net/gateway.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/src/net'
cat > 'server/src/net/rateLimit.ts' <<'__DRIFTWATCH_END_OF_FILE__'
/** Classic token bucket: `rate` tokens per second, holding at most `burst`. */
export class Bucket {
  private tokens: number;
  private last: number;
  constructor(private rate: number, private burst: number, now = Date.now()) { this.tokens = burst; this.last = now; }
  take(now = Date.now(), cost = 1): boolean {
    this.tokens = Math.min(this.burst, this.tokens + ((now - this.last) / 1000) * this.rate);
    this.last = now;
    if (this.tokens < cost) return false;
    this.tokens -= cost;
    return true;
  }
}

/** Per-key buckets with idle eviction, used for HTTP endpoints keyed by IP. */
export class KeyedLimiter {
  private map = new Map<string, { b: Bucket; seen: number }>();
  constructor(private rate: number, private burst: number) {}
  take(key: string, now = Date.now()): boolean {
    let e = this.map.get(key);
    if (!e) { e = { b: new Bucket(this.rate, this.burst, now), seen: now }; this.map.set(key, e); }
    e.seen = now;
    if (this.map.size > 10_000) for (const [k, v] of this.map) if (now - v.seen > 600_000) this.map.delete(k);
    return e.b.take(now);
  }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/test'
cat > 'server/test/game.test.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { describe, expect, it } from 'vitest';
import {
  DEFAULT_SETTINGS, EJECTION_MS, MEETING_INTRO_MS, REACTOR_TIMER_MS, ROLE_REVEAL_MS, TICK_MS, VOTE_RESULTS_MS, stationPoint,
  type GameSettings, type ServerMsg,
} from '@driftwatch/shared';
import { Game, type GameResult } from '../src/game/game.js';

function seeded(seed = 42) { let s = seed; return () => ((s = (s * 1103515245 + 12345) % 2 ** 31) / 2 ** 31); }

function setup(n = 6, mimics = 1, over: Partial<GameSettings> = {}) {
  const settings = { ...DEFAULT_SETTINGS, mimicCount: mimics, discussionTime: 15, votingTime: 30, ...over };
  const sent: Array<{ to: string; msg: ServerMsg }> = [];
  const connected = new Set(Array.from({ length: n }, (_, i) => `p${i}`));
  let result: GameResult | null = null;
  let now = 1_000_000;
  const g = new Game(settings, Array.from({ length: n }, (_, i) => ({ id: `p${i}`, name: `P${i}`, color: i, hat: 'none' as const, pet: 'none' as const, role: i < mimics ? 'mimic' as const : 'crew' as const })), now, seeded(), {
    send: (to, msg) => sent.push({ to, msg }),
    log: () => undefined,
    ended: (r) => { result = r; },
    isConnected: (id) => connected.has(id),
  });
  const advance = (ms: number) => { const end = now + ms; while (now < end) { now = Math.min(end, now + TICK_MS); g.tick(now); } };
  const act = (id: string, msg: Parameters<Game['handle']>[1]) => g.handle(id, msg, now);
  const place = (id: string, x: number, y: number) => { const p = g.players.get(id)!; p.x = x; p.y = y; };
  const toPlaying = () => advance(ROLE_REVEAL_MS + 50);
  return { g, sent, connected, advance, act, place, toPlaying, get now() { return now; }, get result() { return result; } };
}

// Two open floor points inside Kelp Galley that can see each other.
const A = { x: 33.5, y: 11.5 }, B = { x: 34.5, y: 11.5 };

describe('roles, reveal and cooldowns', () => {
  it('rejects actions during the role reveal and enforces the initial kill cooldown', () => {
    const t = setup();
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    expect(t.act('p0', { t: 'kill', target: 'p1' })).toBe('Not now.');
    t.toPlaying();
    expect(t.act('p0', { t: 'kill', target: 'p1' })).toBe('Kill is on cooldown.');
    t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    expect(t.act('p0', { t: 'kill', target: 'p1' })).toBeNull();
    expect(t.g.players.get('p1')!.alive).toBe(false);
    expect(t.g.bodies).toHaveLength(1);
    expect(t.act('p0', { t: 'kill', target: 'p2' })).not.toBeNull(); // cooldown restarted
  });

  it('crew cannot kill, mimics cannot kill mimics, nobody kills through walls', () => {
    const t = setup(8, 2);
    t.toPlaying(); t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y); t.place('p2', A.x, A.y + 1);
    expect(t.act('p2', { t: 'kill', target: 'p0' })).toBe('Only mimics can do that.');
    expect(t.act('p0', { t: 'kill', target: 'p1' })).toBe('Invalid target.');
    t.place('p3', 31.5, 15.5); // other side of the Galley's south wall, within 1.7 tiles of nothing visible
    t.place('p0', 31.5, 13.5);
    expect(t.act('p0', { t: 'kill', target: 'p3' })).toBe('Target out of range.');
  });
});

describe('win conditions', () => {
  it('mimics win on parity after a kill', () => {
    const t = setup(4, 1);
    t.toPlaying(); t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    t.act('p0', { t: 'kill', target: 'p1' });
    expect(t.result).toBeNull(); // 1 mimic vs 2 crew
    t.advance(DEFAULT_SETTINGS.killCooldown * 1000);
    t.place('p0', A.x, A.y); t.place('p2', B.x, B.y);
    t.act('p0', { t: 'kill', target: 'p2' });
    expect(t.result).toMatchObject({ winner: 'mimic', reason: 'kills' });
  });

  it('crew win when every task is done, and task minimum time and range are enforced', () => {
    const t = setup(4, 1, { commonTasks: 0, longTasks: 0, shortTasks: 1 });
    t.toPlaying();
    for (const id of ['p1', 'p2', 'p3']) {
      const task = t.g.players.get(id)!.tasks[0]!;
      const st = stationPoint(t.g.map, task.def.stages[0]!.station);
      expect(t.act(id, { t: 'task.open', taskId: task.def.id })).toBe('Too far away.');
      t.place(id, st.x, st.y);
      expect(t.act(id, { t: 'task.open', taskId: task.def.id })).toBeNull();
      t.act(id, { t: 'task.complete', taskId: task.def.id });
      expect(task.stage).toBe(0); // too fast
      t.act(id, { t: 'task.open', taskId: task.def.id });
      t.advance(task.def.stages[0]!.minMs + 10);
      t.place(id, st.x, st.y);
      t.act(id, { t: 'task.complete', taskId: task.def.id });
      expect(task.stage).toBe(1);
    }
    expect(t.result).toMatchObject({ winner: 'crew', reason: 'tasks' });
  });

  it('mimics cannot open tasks', () => {
    const t = setup();
    t.toPlaying();
    const task = t.g.players.get('p0')!.tasks[0]!;
    const st = stationPoint(t.g.map, task.def.stages[0]!.station);
    t.place('p0', st.x, st.y);
    expect(t.act('p0', { t: 'task.open', taskId: task.def.id })).toBe('Mimics only have fake tasks.');
  });

  it('the last mimic leaving ends the game for the crew', () => {
    const t = setup();
    t.toPlaying();
    t.g.removePlayer('p0');
    expect(t.result).toMatchObject({ winner: 'crew', reason: 'mimics_left' });
  });

  it('crew leaving can hand the mimics the game', () => {
    const t = setup(4, 1);
    t.toPlaying();
    t.g.removePlayer('p1');
    expect(t.result).toBeNull();
    t.g.removePlayer('p2');
    expect(t.result).toMatchObject({ winner: 'mimic', reason: 'crew_left' });
  });

  it('a departing crewmate takes their tasks off the bar, which can complete it', () => {
    const t = setup(5, 1, { commonTasks: 0, longTasks: 0, shortTasks: 1 });
    t.toPlaying();
    for (const id of ['p1', 'p2', 'p3']) t.g.players.get(id)!.tasks[0]!.stage = 1;
    expect(t.g.totalTasks()).toEqual({ done: 3, total: 4 });
    t.g.removePlayer('p4');
    expect(t.result).toMatchObject({ winner: 'crew', reason: 'tasks' });
  });
});

describe('meetings and voting', () => {
  function meeting(over: Partial<GameSettings> = {}) {
    const t = setup(6, 1, over);
    t.toPlaying();
    t.place('p2', t.g.map.emergency.x, t.g.map.emergency.y - 2);
    t.advance(DEFAULT_SETTINGS.emergencyCooldown * 1000);
    t.place('p2', t.g.map.emergency.x, t.g.map.emergency.y - 2);
    expect(t.act('p2', { t: 'emergency' })).toBeNull();
    expect(t.g.phase).toBe('meeting');
    return t;
  }

  it('runs intro → discussion → voting; votes are rejected during discussion', () => {
    const t = meeting();
    expect(t.g.meeting!.stage).toBe('intro');
    t.advance(MEETING_INTRO_MS + 10);
    expect(t.g.meeting!.stage).toBe('discussion');
    expect(t.act('p1', { t: 'vote', target: 'skip' })).toBe('Voting is not open.');
    t.advance(15_000);
    expect(t.g.meeting!.stage).toBe('voting');
    expect(t.act('p1', { t: 'vote', target: 'skip' })).toBeNull();
    expect(t.act('p1', { t: 'vote', target: 'p0' })).toBe('You already voted.');
  });

  it('a tie ejects nobody', () => {
    const t = meeting({ discussionTime: 0 });
    t.advance(MEETING_INTRO_MS + 10);
    t.act('p0', { t: 'vote', target: 'p1' }); t.act('p1', { t: 'vote', target: 'p0' });
    t.act('p2', { t: 'vote', target: 'p1' }); t.act('p3', { t: 'vote', target: 'p0' });
    t.act('p4', { t: 'vote', target: 'skip' }); t.act('p5', { t: 'vote', target: 'skip' });
    expect(t.g.meeting!.stage).toBe('results'); // everyone voted: ends early
    expect(t.g.meeting!.results).toMatchObject({ ejected: null, tie: true });
    t.advance(VOTE_RESULTS_MS + 10);
    expect(t.g.ejection!.text).toBe('No one was ejected. (Tie)');
  });

  it('ejecting the last mimic wins for the crew after the ejection screen, with confirm-ejects text', () => {
    const t = meeting({ discussionTime: 0 });
    t.advance(MEETING_INTRO_MS + 10);
    for (const id of ['p1', 'p2', 'p3', 'p4']) t.act(id, { t: 'vote', target: 'p0' });
    t.act('p0', { t: 'vote', target: 'p1' });
    t.act('p5', { t: 'vote', target: 'skip' });
    t.advance(VOTE_RESULTS_MS + 10);
    expect(t.g.ejection).toMatchObject({ ejected: 'p0', text: 'P0 was a Mimic.', subtext: '0 Mimics remain.' });
    expect(t.result).toBeNull(); // the screen plays first
    t.advance(EJECTION_MS + 10);
    expect(t.result).toMatchObject({ winner: 'crew', reason: 'votes' });
  });

  it('a player leaving during voting has their vote and the votes against them discarded, and voting ends', () => {
    const t = meeting({ discussionTime: 0 });
    t.advance(MEETING_INTRO_MS + 10);
    t.act('p1', { t: 'vote', target: 'p5' }); t.act('p2', { t: 'vote', target: 'p5' });
    t.act('p0', { t: 'vote', target: 'p1' }); t.act('p3', { t: 'vote', target: 'skip' }); t.act('p4', { t: 'vote', target: 'skip' });
    t.connected.delete('p5');
    t.g.removePlayer('p5');
    // Votes cast for the departed player are voided, so p1 and p2 get to vote again.
    expect(t.g.meeting!.stage).toBe('voting');
    expect(t.g.meeting!.votes.has('p1')).toBe(false);
    expect(t.act('p1', { t: 'vote', target: 'skip' })).toBeNull();
    expect(t.act('p2', { t: 'vote', target: 'p1' })).toBeNull();
    expect(t.g.meeting!.stage).toBe('results'); // every remaining voter has voted
    expect(t.g.meeting!.results!.votes.p5).toBeUndefined();
    expect(t.g.meeting!.results!.ejected).toBeNull(); // 3 skips vs 2 for p1
  });

  it('anonymous votes hide voters', () => {
    const t = meeting({ discussionTime: 0, anonymousVotes: true });
    t.advance(MEETING_INTRO_MS + 10);
    for (const id of ['p0', 'p1', 'p2', 'p3', 'p4', 'p5']) t.act(id, { t: 'vote', target: 'p3' });
    expect(t.g.meeting!.results!.votes.p3).toEqual(['?', '?', '?', '?', '?', '?']);
  });

  it('after a meeting bodies are cleared, everyone respawns, and the kill cooldown is full', () => {
    const t = setup(6, 1, { discussionTime: 0 });
    t.toPlaying(); t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    t.act('p0', { t: 'kill', target: 'p1' });
    t.place('p2', A.x, A.y + 1);
    expect(t.act('p2', { t: 'report', body: t.g.bodies[0]!.id })).toBeNull();
    t.advance(MEETING_INTRO_MS + 10);
    for (const id of ['p0', 'p2', 'p3', 'p4', 'p5']) t.act(id, { t: 'vote', target: 'skip' });
    t.advance(VOTE_RESULTS_MS + EJECTION_MS + 20);
    expect(t.g.phase).toBe('playing');
    expect(t.g.bodies).toHaveLength(0);
    expect(t.g.players.get('p0')!.killReadyAt).toBeGreaterThanOrEqual(t.now + DEFAULT_SETTINGS.killCooldown * 1000 - 50);
  });

  it('living players learn of deaths only at a meeting; ghosts always know', () => {
    const t = setup(6, 1);
    t.toPlaying(); t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    t.act('p0', { t: 'kill', target: 'p1' });
    expect(t.g.roster('p2').find((r) => r.id === 'p1')!.alive).toBe(true);
    expect(t.g.roster('p1').find((r) => r.id === 'p1')!.alive).toBe(false);
    t.place('p2', A.x, A.y + 1);
    t.act('p2', { t: 'report', body: t.g.bodies[0]!.id });
    expect(t.g.roster('p2').find((r) => r.id === 'p1')!.alive).toBe(false);
  });
});

describe('sabotage', () => {
  it('a critical sabotage that runs out wins for the mimics', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    expect(t.act('p0', { t: 'sabotage', kind: 'reactor' })).toBeNull();
    expect(t.act('p0', { t: 'sabotage', kind: 'lights' })).toBe('A sabotage is already active.');
    t.advance(REACTOR_TIMER_MS + 50);
    expect(t.result).toMatchObject({ winner: 'mimic', reason: 'sabotage' });
  });

  it('reactor needs two different players holding both seals; emergency is blocked; a report averts it', () => {
    const t = setup();
    t.toPlaying(); t.advance(Math.max(10_000, DEFAULT_SETTINGS.emergencyCooldown * 1000));
    t.act('p0', { t: 'sabotage', kind: 'reactor' });
    t.place('p1', t.g.map.emergency.x, t.g.map.emergency.y - 2);
    expect(t.act('p1', { t: 'emergency' })).toBe('Emergency meetings cannot be called during a crisis.');
    const [a, b] = t.g.map.sabotage.reactor;
    const pa = stationPoint(t.g.map, a), pb = stationPoint(t.g.map, b);
    t.place('p1', pa.x, pa.y);
    expect(t.act('p1', { t: 'fix.open', station: a })).toBeNull();
    expect(t.act('p1', { t: 'fix.hold', held: true })).toBeNull();
    expect(t.g.sabotage).not.toBeNull();
    t.place('p2', pb.x, pb.y);
    t.act('p2', { t: 'fix.open', station: b });
    t.act('p2', { t: 'fix.hold', held: true });
    expect(t.g.sabotage).toBeNull();
  });

  it('lights are fixed only when every switch is up, and they cut crew vision but not mimic vision', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    const crewVision = t.g.visionOf(t.g.players.get('p1')!);
    t.act('p0', { t: 'sabotage', kind: 'lights' });
    expect(t.g.visionOf(t.g.players.get('p1')!)).toBeLessThan(crewVision);
    expect(t.g.visionOf(t.g.players.get('p0')!)).toBeGreaterThan(crewVision);
    const st = stationPoint(t.g.map, t.g.map.sabotage.lights);
    t.place('p1', st.x, st.y);
    t.act('p1', { t: 'fix.open', station: t.g.map.sabotage.lights });
    const sw = t.g.sabotage!.switches;
    sw.forEach((up, i) => { if (!up) t.act('p1', { t: 'fix.lightSwitch', index: i }); });
    expect(t.g.sabotage).toBeNull();
  });

  it('hull keypads require the server-issued code at both pads', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    t.act('p0', { t: 'sabotage', kind: 'hull' });
    const code = t.g.sabotage!.code;
    for (const [i, station] of t.g.map.sabotage.hull.entries()) {
      const id = `p${i + 1}`;
      const st = stationPoint(t.g.map, station);
      t.place(id, st.x, st.y);
      t.act(id, { t: 'fix.open', station });
      expect(t.act(id, { t: 'fix.keypad', code })).toBe('Too fast.');
      t.advance(1100);
      t.place(id, st.x, st.y);
      expect(t.act(id, { t: 'fix.keypad', code: code === '00000' ? '11111' : '00000' })).toBe('Wrong code.');
      expect(t.act(id, { t: 'fix.keypad', code })).toBeNull();
    }
    expect(t.g.sabotage).toBeNull();
  });

  it('closed doors block movement', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    expect(t.act('p0', { t: 'sabotage.door', room: 'galley' })).toBeNull();
    t.place('p1', 38, 12.5); // just north of the Galley's south door
    for (let i = 0; i < 60; i++) t.act('p1', { t: 'input', seq: i, dx: 0, dy: 1 });
    t.advance(2500);
    expect(t.g.players.get('p1')!.y).toBeLessThan(14);
  });
});

describe('movement and visibility', () => {
  it('speed is capped even when a client floods inputs', () => {
    const t = setup();
    t.toPlaying();
    t.place('p1', 31.5, 11.5);
    for (let i = 0; i < 200; i++) t.act('p1', { t: 'input', seq: i, dx: 1, dy: 0 });
    t.advance(1000);
    const moved = t.g.players.get('p1')!.x - 31.5;
    // 1 second of ticks + an 8-input burst allowance, at 4.2 tiles/s
    expect(moved).toBeLessThanOrEqual(4.2 * (1 + 8 / 30) + 1e-6);
  });

  it('rejects NaN and over-length inputs', () => {
    const t = setup();
    t.toPlaying();
    t.place('p1', 33.5, 11.5);
    t.act('p1', { t: 'input', seq: 0, dx: 50, dy: 0 });
    t.advance(TICK_MS);
    expect(t.g.players.get('p1')!.x - 33.5).toBeCloseTo(4.2 / 30, 5);
  });

  it('the living never receive ghosts or players behind walls; ghosts see everyone', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    t.place('p0', A.x, A.y); t.place('p1', B.x, B.y);
    t.act('p0', { t: 'kill', target: 'p1' });
    t.place('p2', 33.5, 9.5);
    t.place('p3', 8.5, 22.5); // Reactor, far away behind walls
    const snap = t.g.snapshot('p2')!;
    const ids = snap.players.map((p) => p.id);
    expect(ids).not.toContain('p1');
    expect(ids).not.toContain('p3');
    expect(ids).toContain('p0');
    const ghostSnap = t.g.snapshot('p1')!;
    expect(ghostSnap.players.map((p) => p.id).sort()).toEqual(['p0', 'p2', 'p3', 'p4', 'p5']);
  });

  it('mimics in ducts are invisible and cannot move or kill', () => {
    const t = setup();
    t.toPlaying(); t.advance(10_000);
    const duct = t.g.map.ducts.find((d) => d.id === 'd_galley')!;
    t.place('p0', duct.x + 0.5, duct.y + 0.5);
    expect(t.act('p0', { t: 'vent.enter' })).toBeNull();
    t.place('p1', duct.x + 1.5, duct.y + 0.5);
    expect(t.act('p0', { t: 'kill', target: 'p1' })).toBe('Leave the duct first.');
    expect(t.g.snapshot('p1')!.players.map((p) => p.id)).not.toContain('p0');
    expect(t.act('p0', { t: 'vent.move', to: 'd_lab' })).toBe('Ducts are not connected.');
    expect(t.act('p0', { t: 'vent.move', to: 'd_dock' })).toBeNull();
    expect(t.act('p0', { t: 'vent.exit' })).toBeNull();
  });
});
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/test'
cat > 'server/test/integration.test.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { spawn, type ChildProcess } from 'node:child_process';
import path from 'node:path';
import pg from 'pg';
import WebSocket from 'ws';
import type { ServerMsg } from '@driftwatch/shared';

const PORT = 18080 + Math.floor(Math.random() * 1000);
const BASE = `http://localhost:${PORT}`;
const DB_URL = process.env.DATABASE_URL ?? 'postgres://driftwatch:driftwatch@localhost:5432/driftwatch';
let server: ChildProcess;
const db = new pg.Pool({ connectionString: DB_URL });

class Bot {
  ws!: WebSocket;
  inbox: ServerMsg[] = [];
  sessionId = '';
  constructor(public name: string, public token = '') {}
  async connect(): Promise<this> {
    if (!this.token) {
      const r = await fetch(`${BASE}/api/session`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name: this.name }) });
      const j = await r.json();
      this.token = j.token; this.sessionId = j.session.id;
    }
    this.ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    this.ws.on('message', (d) => this.inbox.push(JSON.parse(d.toString())));
    await new Promise((res) => this.ws.once('open', res));
    this.send({ t: 'hello', token: this.token });
    await this.wait('welcome');
    return this;
  }
  send(m: object) { this.ws.send(JSON.stringify(m)); }
  async wait<T extends ServerMsg['t']>(t: T, pred: (m: Extract<ServerMsg, { t: T }>) => boolean = () => true, ms = 8000): Promise<Extract<ServerMsg, { t: T }>> {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      const i = this.inbox.findIndex((m) => m.t === t && pred(m as Extract<ServerMsg, { t: T }>));
      if (i >= 0) return this.inbox.splice(i, 1)[0] as Extract<ServerMsg, { t: T }>;
      await new Promise((r) => setTimeout(r, 20));
    }
    throw new Error(`${this.name}: timed out waiting for ${t}; inbox: ${this.inbox.map((m) => m.t).join(',')}`);
  }
  close() { this.ws.close(); }
}

beforeAll(async () => {
  server = spawn(process.execPath, ['--import', 'tsx', path.resolve(__dirname, '../src/index.ts')], { env: { ...process.env, PORT: String(PORT), DATABASE_URL: DB_URL }, stdio: ['ignore', 'pipe', 'pipe'] });
  server.stderr!.on('data', (d) => process.stderr.write(d));
  await new Promise<void>((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('server did not start')), 15000);
    server.stdout!.on('data', (d) => { if (String(d).includes('listening')) { clearTimeout(t); resolve(); } });
  });
});
afterAll(async () => { server.kill('SIGTERM'); await db.end(); });

describe('full stack', () => {
  it('rejects bad names and unauthenticated sockets', async () => {
    const r = await fetch(`${BASE}/api/session`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ name: '   ' }) });
    expect(r.status).toBe(400);
    const b = new Bot('x', 'not-a-real-token-but-long-enough');
    b.ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    b.ws.on('message', (d) => b.inbox.push(JSON.parse(d.toString())));
    await new Promise((res) => b.ws.once('open', res));
    b.send({ t: 'hello', token: b.token });
    expect((await b.wait('error')).code).toBe('UNAUTHORIZED');
  });

  it('join-by-code errors are specific', async () => {
    const a = await new Bot('Ana').connect();
    a.send({ t: 'lobby.join', code: 'abc' });
    expect((await a.wait('error')).code).toBe('INVALID_CODE');
    a.send({ t: 'lobby.join', code: 'ZZZZZZ' });
    expect((await a.wait('error')).code).toBe('NOT_FOUND');
    a.close();
  });

  it('host, public list, case-insensitive join, kick/ban, start, play, mimic leaves → crew win persisted', async () => {
    const host = await new Bot('Host').connect();
    const watcher = await new Bot('Watch').connect();
    watcher.send({ t: 'lobbies.subscribe' });
    await watcher.wait('lobbies');
    host.send({ t: 'lobby.create', isPublic: true });
    const { state } = await host.wait('lobby');
    expect(state.code).toMatch(/^[A-Z2-9]{6}$/);
    const listed = await watcher.wait('lobbies', (m) => m.list.some((l) => l.code === state.code));
    expect(listed.list.find((l) => l.code === state.code)!.hostName).toBe('Host');

    const bots = await Promise.all(['B1', 'B2', 'B3', 'B4'].map((n) => new Bot(n).connect()));
    for (const b of bots) { b.send({ t: 'lobby.join', code: state.code.toLowerCase() }); await b.wait('lobby'); }
    const full = await host.wait('lobby', (m) => m.state.players.length === 5);
    expect(new Set(full.state.players.map((p) => p.color)).size).toBe(5); // unique colours

    // colour clash is refused
    bots[0]!.send({ t: 'lobby.cosmetics', color: full.state.players.find((p) => p.id === host.sessionId)!.color, hat: 'crown', pet: 'none' });
    expect((await bots[0]!.wait('error')).code).toBe('COLOR_TAKEN');
    // only the host may change settings; invalid settings are refused
    bots[0]!.send({ t: 'lobby.settings', patch: { killCooldown: 30 } });
    expect((await bots[0]!.wait('error')).code).toBe('NOT_HOST');
    host.send({ t: 'lobby.settings', patch: { killCooldown: 31 } });
    expect((await host.wait('error')).code).toBe('BAD_SETTINGS');

    // ban B4: it cannot come back
    host.send({ t: 'lobby.kick', target: bots[3]!.sessionId, ban: true });
    expect((await bots[3]!.wait('lobby.left')).reason).toBe('banned');
    bots[3]!.send({ t: 'lobby.join', code: state.code });
    expect((await bots[3]!.wait('error')).code).toBe('BANNED');

    host.send({ t: 'lobby.settings', patch: { mimicCount: 2 } });
    await host.wait('lobby', (m) => m.state.settings.mimicCount === 2);
    host.send({ t: 'lobby.start' });
    expect((await host.wait('error')).code).toBe('TOO_MANY_MIMICS');
    host.send({ t: 'lobby.settings', patch: { mimicCount: 1, discussionTime: 0 } });
    await host.wait('lobby', (m) => m.state.settings.mimicCount === 1);
    host.send({ t: 'lobby.start' });
    await host.wait('lobby', (m) => m.state.countdownEndsAt !== null);

    const players = [host, bots[0]!, bots[1]!, bots[2]!];
    const starts = await Promise.all(players.map((p) => p.wait('game.start', () => true, 10000)));
    const mimicIdx = starts.findIndex((s) => s.role === 'mimic');
    expect(starts.filter((s) => s.role === 'mimic')).toHaveLength(1);
    expect(starts[mimicIdx]!.mimics).toEqual([players[mimicIdx]!.sessionId]);
    for (const s of starts) if (s.role === 'crew') expect(s.mimics).toEqual([]);

    const live = await db.query(`SELECT l.status, m.id FROM lobbies l JOIN matches m ON m.lobby_id = l.id WHERE l.code = $1 AND m.ended_at IS NULL`, [state.code]);
    expect(live.rows[0].status).toBe('in_game');
    // late joiners are refused while the game runs
    const late = await new Bot('Late').connect();
    late.send({ t: 'lobby.join', code: state.code });
    expect((await late.wait('error')).code).toBe('IN_PROGRESS');

    // snapshots flow during play
    const snap = await host.wait('snap', () => true, 8000);
    expect(snap.you.role).toBe(starts[0]!.role);

    // a crew player drops and reconnects with the same token: resumes in the same game
    const crewIdx = starts.findIndex((s, i) => s.role === 'crew' && i !== 0);
    const crew = players[crewIdx]!;
    crew.close();
    await new Promise((r) => setTimeout(r, 300));
    const again = new Bot(crew.name, crew.token);
    await again.connect();
    const resumed = await again.wait('game.start');
    expect(resumed.role).toBe('crew');
    players[crewIdx] = again;

    // the mimic leaves → crew win, persisted
    players[mimicIdx]!.send({ t: 'lobby.leave' });
    const over = await host.wait('gameover', () => true, 8000);
    expect(over).toMatchObject({ winner: 'crew', reason: 'mimics_left' });
    await new Promise((r) => setTimeout(r, 500));
    const m = await db.query(`SELECT winner, end_reason FROM matches WHERE id = $1`, [live.rows[0].id]);
    expect(m.rows[0]).toEqual({ winner: 'crew', end_reason: 'mimics_left' });
    const mp = await db.query(`SELECT count(*)::int AS n, count(*) FILTER (WHERE left_early)::int AS left FROM match_players WHERE match_id = $1`, [live.rows[0].id]);
    expect(mp.rows[0]).toEqual({ n: 4, left: 1 });
    const ev = await db.query(`SELECT kind FROM match_events WHERE match_id = $1 ORDER BY seq`, [live.rows[0].id]);
    expect(ev.rows.map((r) => r.kind)).toEqual(expect.arrayContaining(['start', 'leave', 'end']));
    const lob = await db.query(`SELECT status FROM lobbies WHERE code = $1 AND status <> 'closed'`, [state.code]);
    expect(lob.rows[0].status).toBe('open');

    for (const b of [...players, ...bots, watcher, late]) b.close();
  }, 40000);

  it('the database itself refuses invalid states', async () => {
    const s = await db.query(`INSERT INTO sessions (token_hash, display_name) VALUES (gen_random_bytes(32), 'Z') RETURNING id`);
    const sid = s.rows[0].id;
    await expect(db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('ABCDE0', $1, '{}')`, [sid])).rejects.toThrow(/check/);
    await expect(db.query(`INSERT INTO sessions (token_hash, display_name) VALUES (gen_random_bytes(32), 'ThisNameIsTooLong')`)).rejects.toThrow(/check/);
    const l = await db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('QQQQQQ', $1, '{}') RETURNING id`, [sid]);
    await expect(db.query(`INSERT INTO lobbies (code, host_session_id, settings) VALUES ('QQQQQQ', $1, '{}')`, [sid])).rejects.toThrow(/lobbies_live_code/);
    await expect(db.query(`UPDATE lobbies SET status = 'closed' WHERE id = $1`, [l.rows[0].id])).rejects.toThrow(/check/); // closed needs closed_at
    await db.query(`DELETE FROM lobbies WHERE id = $1`, [l.rows[0].id]);
    await db.query(`DELETE FROM sessions WHERE id = $1`, [sid]);
  });
});
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server/test'
cat > 'server/test/mapcheck.mjs' <<'__DRIFTWATCH_END_OF_FILE__'
import { MAPS, buildGrid, TILE_FLOOR, stationPoint, KILL_DISTANCES } from '@driftwatch/shared';
let bad = 0;
for (const map of Object.values(MAPS)) {
  const g = buildGrid(map);
  const sx = Math.floor(map.spawn.x), sy = Math.floor(map.spawn.y);
  // spawn is on the table (prop) — BFS from a ring around it
  const seen = new Uint8Array(g.w * g.h); const q = [];
  const start = [[sx, sy - 3], [sx, sy + 3]].find(([x, y]) => g.cells[y * g.w + x] === TILE_FLOOR);
  if (!start) { console.log(map.id, 'no floor near spawn'); bad++; continue; }
  q.push(start); seen[start[1] * g.w + start[0]] = 1;
  while (q.length) { const [x, y] = q.pop(); for (const [nx, ny] of [[x+1,y],[x-1,y],[x,y+1],[x,y-1]]) { if (nx<0||ny<0||nx>=g.w||ny>=g.h) continue; const i = ny*g.w+nx; if (!seen[i] && g.cells[i]===TILE_FLOOR) { seen[i]=1; q.push([nx,ny]); } } }
  for (const room of map.rooms) { const c = [room.rect.x + 1, room.rect.y + 1]; let ok=false; for (let y=room.rect.y;y<room.rect.y+room.rect.h;y++) for(let x=room.rect.x;x<room.rect.x+room.rect.w;x++) if (seen[y*g.w+x]) ok=true; if(!ok){console.log(map.id,'unreachable room',room.id);bad++;} }
  const floor = (x,y)=> seen[Math.floor(y)*g.w+Math.floor(x)];
  for (const s of map.stations) if (!floor(s.x, s.y)) { console.log(map.id, 'station off floor', s.id); bad++; }
  for (const d of map.ducts) { if (!floor(d.x, d.y)) { console.log(map.id,'duct off floor',d.id); bad++; } for (const l of d.links) if (!map.ducts.find(o=>o.id===l && o.links.includes(d.id))) { console.log(map.id,'asym duct link',d.id,l); bad++; } }
  for (const c of map.cameras) if (!floor(c.x, c.y)) { console.log(map.id,'camera off floor',c.id); bad++; }
  for (const d of map.doors) for (let y=d.rect.y;y<d.rect.y+d.rect.h;y++) for(let x=d.rect.x;x<d.rect.x+d.rect.w;x++) { if(!floor(x,y)){console.log(map.id,'door off floor',d.id);bad++;} if (map.rooms.some(r=>x>=r.rect.x&&x<r.rect.x+r.rect.w&&y>=r.rect.y&&y<r.rect.y+r.rect.h)) {console.log(map.id,'door inside room',d.id);bad++;} }
  for (const t of map.tasks) for (const st of t.stages) stationPoint(map, st.station);
  for (const k of ['lights','comms']) stationPoint(map, map.sabotage[k]);
  // room doors must seal the room: BFS from room interior with its doors closed must not escape
  for (const room of map.rooms.filter(r=>r.hasDoors)) {
    const closed = new Set(); map.doors.filter(d=>d.room===room.id).forEach(d=>{for(let y=d.rect.y;y<d.rect.y+d.rect.h;y++)for(let x=d.rect.x;x<d.rect.x+d.rect.w;x++)closed.add(y*g.w+x)});
    const s2 = new Uint8Array(g.w*g.h); const q2=[[room.rect.x+Math.floor(room.rect.w/2), room.rect.y+1]]; let escaped=false;
    while(q2.length){const [x,y]=q2.pop(); const i=y*g.w+x; if(s2[i]||g.cells[i]===0||closed.has(i))continue; s2[i]=1; if(!(x>=room.rect.x&&x<room.rect.x+room.rect.w&&y>=room.rect.y&&y<room.rect.y+room.rect.h)){escaped=true;break;} q2.push([x+1,y],[x-1,y],[x,y+1],[x,y-1]);}
    if (escaped) { console.log(map.id,'room not sealed by doors',room.id); bad++; }
  }
  // ASCII preview
  let out=''; for(let y=0;y<g.h;y++){for(let x=0;x<g.w;x++){const i=y*g.w+x; out+= g.doorAt[i]>=0?'D':g.cells[i]===0?'#':g.cells[i]===2?'o':'.';} out+='\n';}
  console.log(map.id + '\n' + out);
}
console.log(bad ? `FAIL ${bad}` : 'ALL MAP CHECKS PASS');
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server'
cat > 'server/tsconfig.json' <<'__DRIFTWATCH_END_OF_FILE__'
{ "extends": "../tsconfig.base.json", "compilerOptions": { "outDir": "dist", "rootDir": "src", "module": "NodeNext", "moduleResolution": "NodeNext", "declaration": false, "types": ["node"] }, "include": ["src"] }
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'server'
cat > 'server/vitest.config.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { defineConfig } from 'vitest/config';
export default defineConfig({ test: { include: ['test/**/*.test.ts'], testTimeout: 20000 } });
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared'
cat > 'shared/package.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "name": "@driftwatch/shared",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "main": "dist/index.js",
  "types": "dist/index.d.ts",
  "exports": { ".": { "types": "./dist/index.d.ts", "import": "./dist/index.js" } },
  "scripts": { "build": "tsc -p ." },
  "dependencies": { "zod": "^4.1.0" }
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/constants.ts' <<'__DRIFTWATCH_END_OF_FILE__'
// Driftwatch — shared constants. Every timing and distance used by both client and server lives here,
// so prediction on the client and authority on the server can never disagree.

export const TICK_RATE = 30; // server simulation ticks per second
export const TICK_MS = 1000 / TICK_RATE;
export const INPUT_DT = 1 / TICK_RATE; // seconds of movement per input command

export const MIN_PLAYERS = 4;
export const MAX_PLAYERS = 15;

export const BASE_SPEED = 4.2; // tiles per second at playerSpeed = 1
export const PLAYER_RADIUS = 0.32; // tiles
export const GHOST_SPEED_MULT = 1.25;

export const INTERACT_RANGE = 1.3; // tiles from a station centre
export const REPORT_RANGE = 2.6;
export const KILL_DISTANCES = { short: 1.1, normal: 1.7, long: 2.5 } as const;
export const BASE_VISION = 5.5; // tiles at vision = 1
export const LIGHTS_OUT_VISION_MULT = 0.25;
export const LIGHTS_OUT_MIN_VISION = 1.4;

export const START_COUNTDOWN_MS = 5000;
export const ROLE_REVEAL_MS = 4500;
export const MEETING_INTRO_MS = 3000;
export const VOTE_RESULTS_MS = 5000;
export const EJECTION_MS = 7500;
export const GAME_OVER_MS = 8000;

export const INITIAL_KILL_COOLDOWN_MS = 10_000;
export const SABOTAGE_COOLDOWN_MS = 30_000;
export const INITIAL_SABOTAGE_COOLDOWN_MS = 10_000;
export const DOOR_CLOSE_MS = 10_000;
export const DOOR_COOLDOWN_MS = 30_000;
export const REACTOR_TIMER_MS = 40_000;
export const HULL_TIMER_MS = 35_000;
export const LIGHT_SWITCH_COUNT = 5;

export const LOBBY_GRACE_MS = 30_000; // how long a disconnected player keeps their lobby seat
export const GAME_GRACE_MS = 60_000; // how long a disconnected player keeps their in-game seat

export const CHAT_MAX_LEN = 100;
export const NAME_MAX_LEN = 10;
export const CODE_LENGTH = 6;
// No I, O, 0 or 1 so a code read aloud can never be ambiguous.
export const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
export const CODE_REGEX = /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$/;

export const COLORS = [
  { id: 0, name: 'Coral', body: '#ef6f5e', shade: '#a8413a' },
  { id: 1, name: 'Saffron', body: '#f4b63f', shade: '#b07a1c' },
  { id: 2, name: 'Moss', body: '#7fae4a', shade: '#4f7428' },
  { id: 3, name: 'Teal', body: '#2fb5a6', shade: '#1b7a70' },
  { id: 4, name: 'Cobalt', body: '#3f6fd8', shade: '#264595' },
  { id: 5, name: 'Iris', body: '#8a6cf0', shade: '#5a43a8' },
  { id: 6, name: 'Plum', body: '#a3417f', shade: '#6c2753' },
  { id: 7, name: 'Rose', body: '#f08cb4', shade: '#b05a7d' },
  { id: 8, name: 'Slate', body: '#6b7a8c', shade: '#434e5c' },
  { id: 9, name: 'Bone', body: '#e9e1cf', shade: '#a89f8a' },
  { id: 10, name: 'Rust', body: '#b5602c', shade: '#7a3d18' },
  { id: 11, name: 'Mint', body: '#9ee6c2', shade: '#5fa684' },
  { id: 12, name: 'Ink', body: '#2b2f45', shade: '#171a28' },
  { id: 13, name: 'Lemon', body: '#eef06a', shade: '#a9ab35' },
  { id: 14, name: 'Sky', body: '#8fd3f5', shade: '#5591b0' },
] as const;

export const HATS = ['none', 'beanie', 'tophat', 'crown', 'propeller', 'flower', 'headphones', 'chef', 'antlers'] as const;
export type Hat = (typeof HATS)[number];
export const PETS = ['none', 'drone', 'jelly', 'crab'] as const;
export type Pet = (typeof PETS)[number];

/** Highest mimic count the host may choose for a given player count. */
export function maxMimicsFor(playerCount: number): number {
  if (playerCount <= 6) return 1;
  if (playerCount <= 8) return 2;
  return 3;
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/geometry.ts' <<'__DRIFTWATCH_END_OF_FILE__'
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
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/index.ts' <<'__DRIFTWATCH_END_OF_FILE__'
export * from './constants.js';
export * from './settings.js';
export * from './map.js';
export * from './geometry.js';
export * from './protocol.js';
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/map.ts' <<'__DRIFTWATCH_END_OF_FILE__'
// Map definitions. Maps are data: rectangles of walkable floor, explicit openings (where doors sit),
// solid props, stations, ducts and cameras. The grid used for collision and sight is generated from this.

export interface Rect { x: number; y: number; w: number; h: number }
export interface Point { x: number; y: number }

export interface RoomDef { id: string; name: string; rect: Rect; floor: string; hasDoors: boolean }
export interface DoorDef { id: string; room: string; rect: Rect }
export interface StationDef { id: string; room: string; x: number; y: number; label: string }
export interface DuctDef { id: string; room: string; x: number; y: number; links: string[] }
export interface CameraDef { id: string; label: string; x: number; y: number }

export type TaskKind = 'common' | 'short' | 'long';
export type MinigameId =
  | 'swipe' | 'wires' | 'dials' | 'antenna' | 'sort' | 'purge' | 'pressure' | 'lever' | 'scan' | 'fuel_fetch' | 'fuel_pour'
  | 'download' | 'upload';

export interface TaskStageDef { station: string; minigame: MinigameId; minMs: number }
export interface TaskDef { id: string; name: string; kind: TaskKind; stages: TaskStageDef[]; visual?: 'scan' | 'lever' }

export interface MapDef {
  id: 'kelp' | 'ridge';
  name: string;
  width: number;
  height: number;
  rooms: RoomDef[];
  passages: Rect[]; // corridors and openings (walkable, not rooms)
  solids: Rect[]; // props that block movement but not sight
  doors: DoorDef[];
  stations: StationDef[];
  ducts: DuctDef[];
  cameras: CameraDef[];
  spawn: Point;
  emergency: Point; // centre of the emergency button
  monitors: string; // station id
  ops: string; // station id
  sabotage: { lights: string; comms: string; reactor: [string, string]; hull: [string, string] };
  tasks: TaskDef[];
}

const r = (x: number, y: number, w: number, h: number): Rect => ({ x, y, w, h });

// ---------------------------------------------------------------- Kelp Station (undersea research outpost)
export const KELP: MapDef = {
  id: 'kelp',
  name: 'Kelp Station',
  width: 76,
  height: 46,
  rooms: [
    { id: 'hydro', name: 'Hydroponics', rect: r(4, 3, 12, 9), floor: '#3d6b55', hasDoors: false },
    { id: 'galley', name: 'Galley', rect: r(30, 3, 16, 11), floor: '#5b6b7a', hasDoors: true },
    { id: 'lab', name: 'Lab', rect: r(60, 3, 12, 9), floor: '#4f6f86', hasDoors: false },
    { id: 'reactor', name: 'Reactor', rect: r(2, 17, 10, 13), floor: '#6b5a4a', hasDoors: true },
    { id: 'monitors', name: 'Monitors', rect: r(16, 19, 7, 7), floor: '#4a5068', hasDoors: true },
    { id: 'clinic', name: 'Clinic', rect: r(26, 18, 8, 7), floor: '#5e7d80', hasDoors: true },
    { id: 'ops', name: 'Ops', rect: r(42, 19, 10, 8), floor: '#55607a', hasDoors: false },
    { id: 'comms', name: 'Comms', rect: r(56, 17, 10, 8), floor: '#4b5d70', hasDoors: false },
    { id: 'ballast', name: 'Ballast', rect: r(4, 34, 12, 9), floor: '#435a66', hasDoors: true },
    { id: 'generator', name: 'Generator', rect: r(19, 34, 10, 9), floor: '#6a6247', hasDoors: true },
    { id: 'storage', name: 'Storage', rect: r(32, 33, 16, 11), floor: '#5d5a52', hasDoors: true },
    { id: 'dock', name: 'Dock', rect: r(54, 32, 16, 11), floor: '#3f5f73', hasDoors: false },
  ],
  passages: [
    r(16, 6, 1, 3), r(17, 6, 12, 3), r(29, 6, 1, 3), // hydro—galley
    r(46, 6, 1, 3), r(47, 6, 12, 3), r(59, 6, 1, 3), // galley—lab
    r(36, 14, 4, 1), r(36, 15, 4, 17), r(36, 32, 4, 1), // galley—spine—storage
    r(34, 20, 2, 3), // clinic—spine
    r(40, 21, 2, 3), // spine—ops
    r(7, 12, 3, 1), r(7, 13, 3, 3), r(7, 16, 3, 1), // hydro—reactor
    r(12, 21, 1, 3), r(13, 21, 2, 3), r(15, 21, 1, 3), // reactor—monitors
    r(23, 21, 1, 3), r(24, 21, 1, 3), r(25, 21, 1, 3), // monitors—clinic
    r(7, 30, 3, 1), r(7, 31, 3, 2), r(7, 33, 3, 1), // reactor—ballast
    r(16, 37, 1, 3), r(17, 37, 1, 3), r(18, 37, 1, 3), // ballast—generator
    r(29, 37, 1, 3), r(30, 37, 1, 3), r(31, 37, 1, 3), // generator—storage
    r(62, 12, 3, 1), r(62, 13, 3, 3), r(62, 16, 3, 1), // lab—comms
    r(52, 21, 1, 3), r(53, 21, 2, 3), r(55, 21, 1, 3), // ops—comms
    r(48, 36, 1, 3), r(49, 36, 4, 3), r(53, 36, 1, 3), // storage—dock
    r(60, 25, 3, 1), r(60, 26, 3, 5), r(60, 31, 3, 1), // comms—dock
  ],
  solids: [r(36, 7, 4, 3), r(31, 4, 2, 1), r(43, 4, 2, 1), r(44, 22, 4, 2), r(37, 37, 2, 2), r(42, 39, 3, 2)],
  doors: [
    { id: 'galley_w', room: 'galley', rect: r(29, 6, 1, 3) },
    { id: 'galley_e', room: 'galley', rect: r(46, 6, 1, 3) },
    { id: 'galley_s', room: 'galley', rect: r(36, 14, 4, 1) },
    { id: 'reactor_n', room: 'reactor', rect: r(7, 16, 3, 1) },
    { id: 'reactor_e', room: 'reactor', rect: r(12, 21, 1, 3) },
    { id: 'reactor_s', room: 'reactor', rect: r(7, 30, 3, 1) },
    { id: 'monitors_w', room: 'monitors', rect: r(15, 21, 1, 3) },
    { id: 'monitors_e', room: 'monitors', rect: r(23, 21, 1, 3) },
    { id: 'clinic_w', room: 'clinic', rect: r(25, 21, 1, 3) },
    { id: 'clinic_e', room: 'clinic', rect: r(34, 20, 1, 3) },
    { id: 'ballast_n', room: 'ballast', rect: r(7, 33, 3, 1) },
    { id: 'ballast_e', room: 'ballast', rect: r(16, 37, 1, 3) },
    { id: 'generator_w', room: 'generator', rect: r(18, 37, 1, 3) },
    { id: 'generator_e', room: 'generator', rect: r(29, 37, 1, 3) },
    { id: 'storage_n', room: 'storage', rect: r(36, 32, 4, 1) },
    { id: 'storage_w', room: 'storage', rect: r(31, 37, 1, 3) },
    { id: 'storage_e', room: 'storage', rect: r(48, 36, 1, 3) },
  ],
  stations: [
    { id: 'reactor_dials', room: 'reactor', x: 10, y: 17, label: 'Core Dials' },
    { id: 'comms_antenna', room: 'comms', x: 58, y: 17, label: 'Antenna Array' },
    { id: 'lab_samples', room: 'lab', x: 66, y: 3, label: 'Sample Rack' },
    { id: 'hydro_filter', room: 'hydro', x: 5, y: 3, label: 'Water Filter' },
    { id: 'storage_filter', room: 'storage', x: 46, y: 33, label: 'Air Filter' },
    { id: 'ballast_valve', room: 'ballast', x: 10, y: 34, label: 'Pressure Valve' },
    { id: 'dock_lever', room: 'dock', x: 66, y: 32, label: 'Flush Lever' },
    { id: 'ops_badge', room: 'ops', x: 43, y: 19, label: 'Badge Reader' },
    { id: 'generator_wires', room: 'generator', x: 21, y: 34, label: 'Junction Box' },
    { id: 'galley_wires', room: 'galley', x: 40, y: 3, label: 'Junction Box' },
    { id: 'clinic_scanner', room: 'clinic', x: 29, y: 21, label: 'Bio Scanner' },
    { id: 'storage_fuel', room: 'storage', x: 33, y: 33, label: 'Fuel Tanks' },
    { id: 'generator_fuel', room: 'generator', x: 26, y: 34, label: 'Generator Intake' },
    { id: 'lab_terminal', room: 'lab', x: 70, y: 3, label: 'Lab Terminal' },
    { id: 'hydro_terminal', room: 'hydro', x: 12, y: 3, label: 'Grow Terminal' },
    { id: 'ops_uplink', room: 'ops', x: 50, y: 19, label: 'Uplink' },
    { id: 'monitors_console', room: 'monitors', x: 19, y: 19, label: 'Monitors' },
    { id: 'ops_table', room: 'ops', x: 46, y: 24, label: 'Ops Map' },
    { id: 'generator_lights', room: 'generator', x: 28, y: 39, label: 'Light Panel' },
    { id: 'comms_tuner', room: 'comms', x: 65, y: 21, label: 'Comms Tuner' },
    { id: 'reactor_pad_a', room: 'reactor', x: 2, y: 19, label: 'Core Seal A' },
    { id: 'reactor_pad_b', room: 'reactor', x: 2, y: 27, label: 'Core Seal B' },
    { id: 'hull_ops', room: 'ops', x: 51, y: 25, label: 'Hull Keypad' },
    { id: 'hull_dock', room: 'dock', x: 69, y: 38, label: 'Hull Keypad' },
  ],
  ducts: [
    { id: 'd_hydro', room: 'hydro', x: 14, y: 10, links: ['d_reactor', 'd_ballast'] },
    { id: 'd_reactor', room: 'reactor', x: 3, y: 28, links: ['d_hydro', 'd_ballast'] },
    { id: 'd_ballast', room: 'ballast', x: 14, y: 35, links: ['d_hydro', 'd_reactor'] },
    { id: 'd_monitors', room: 'monitors', x: 17, y: 24, links: ['d_clinic', 'd_generator'] },
    { id: 'd_clinic', room: 'clinic', x: 32, y: 19, links: ['d_monitors', 'd_generator'] },
    { id: 'd_generator', room: 'generator', x: 27, y: 41, links: ['d_monitors', 'd_clinic'] },
    { id: 'd_ops', room: 'ops', x: 50, y: 25, links: ['d_comms', 'd_lab'] },
    { id: 'd_comms', room: 'comms', x: 64, y: 18, links: ['d_ops', 'd_lab'] },
    { id: 'd_lab', room: 'lab', x: 70, y: 10, links: ['d_ops', 'd_comms'] },
    { id: 'd_storage', room: 'storage', x: 46, y: 42, links: ['d_dock', 'd_galley'] },
    { id: 'd_dock', room: 'dock', x: 55, y: 41, links: ['d_storage', 'd_galley'] },
    { id: 'd_galley', room: 'galley', x: 31, y: 12, links: ['d_storage', 'd_dock'] },
  ],
  cameras: [
    { id: 'cam_north', label: 'North Hall', x: 23, y: 7.5 },
    { id: 'cam_spine', label: 'Spine', x: 38, y: 24 },
    { id: 'cam_east', label: 'Cargo Way', x: 51, y: 37.5 },
    { id: 'cam_west', label: 'West Shaft', x: 8.5, y: 31.5 },
  ],
  spawn: { x: 38, y: 8.5 },
  emergency: { x: 38, y: 8.5 },
  monitors: 'monitors_console',
  ops: 'ops_table',
  sabotage: { lights: 'generator_lights', comms: 'comms_tuner', reactor: ['reactor_pad_a', 'reactor_pad_b'], hull: ['hull_ops', 'hull_dock'] },
  tasks: [
    { id: 'swipe_badge', name: 'Swipe Badge', kind: 'common', stages: [{ station: 'ops_badge', minigame: 'swipe', minMs: 900 }] },
    { id: 'reroute_power', name: 'Reroute Power', kind: 'common', stages: [
      { station: 'generator_wires', minigame: 'wires', minMs: 1200 },
      { station: 'galley_wires', minigame: 'wires', minMs: 1200 },
    ] },
    { id: 'calibrate_dials', name: 'Calibrate Dials', kind: 'short', stages: [{ station: 'reactor_dials', minigame: 'dials', minMs: 1500 }] },
    { id: 'align_antenna', name: 'Align Antenna', kind: 'short', stages: [{ station: 'comms_antenna', minigame: 'antenna', minMs: 1200 }] },
    { id: 'sort_samples', name: 'Sort Samples', kind: 'short', stages: [{ station: 'lab_samples', minigame: 'sort', minMs: 2000 }] },
    { id: 'purge_water', name: 'Purge Water Filter', kind: 'short', stages: [{ station: 'hydro_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'purge_air', name: 'Purge Air Filter', kind: 'short', stages: [{ station: 'storage_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'bleed_valve', name: 'Bleed Valve', kind: 'short', stages: [{ station: 'ballast_valve', minigame: 'pressure', minMs: 1500 }] },
    { id: 'flush_dock', name: 'Flush Dock', kind: 'short', visual: 'lever', stages: [{ station: 'dock_lever', minigame: 'lever', minMs: 2500 }] },
    { id: 'bio_scan', name: 'Bio Scan', kind: 'long', visual: 'scan', stages: [{ station: 'clinic_scanner', minigame: 'scan', minMs: 9500 }] },
    { id: 'fuel_generator', name: 'Fuel Generator', kind: 'long', stages: [
      { station: 'storage_fuel', minigame: 'fuel_fetch', minMs: 2500 },
      { station: 'generator_fuel', minigame: 'fuel_pour', minMs: 2500 },
    ] },
    { id: 'sync_lab', name: 'Sync Lab Data', kind: 'long', stages: [
      { station: 'lab_terminal', minigame: 'download', minMs: 7500 },
      { station: 'ops_uplink', minigame: 'upload', minMs: 7500 },
    ] },
    { id: 'sync_hydro', name: 'Sync Grow Data', kind: 'long', stages: [
      { station: 'hydro_terminal', minigame: 'download', minMs: 7500 },
      { station: 'ops_uplink', minigame: 'upload', minMs: 7500 },
    ] },
  ],
};

// ---------------------------------------------------------------- Ridge Outpost (compact mountain relay)
export const RIDGE: MapDef = {
  id: 'ridge',
  name: 'Ridge Outpost',
  width: 54,
  height: 36,
  rooms: [
    { id: 'lodge', name: 'Lodge', rect: r(20, 3, 14, 10), floor: '#6a5d52', hasDoors: true },
    { id: 'greenhouse', name: 'Greenhouse', rect: r(3, 3, 11, 8), floor: '#4a6b48', hasDoors: false },
    { id: 'relay', name: 'Relay', rect: r(40, 3, 11, 8), floor: '#4c5c74', hasDoors: false },
    { id: 'boiler', name: 'Boiler', rect: r(2, 15, 10, 10), floor: '#6e5440', hasDoors: true },
    { id: 'watch', name: 'Watch Room', rect: r(16, 17, 7, 6), floor: '#4a4f66', hasDoors: true },
    { id: 'infirmary', name: 'Infirmary', rect: r(30, 16, 8, 7), floor: '#5b7a7c', hasDoors: true },
    { id: 'control', name: 'Control', rect: r(42, 15, 9, 9), floor: '#566079', hasDoors: false },
    { id: 'depot', name: 'Depot', rect: r(14, 27, 14, 7), floor: '#5c584f', hasDoors: true },
    { id: 'hangar', name: 'Hangar', rect: r(34, 27, 16, 7), floor: '#47606f', hasDoors: false },
  ],
  passages: [
    r(14, 6, 1, 3), r(15, 6, 4, 3), r(19, 6, 1, 3), // greenhouse—lodge
    r(34, 6, 1, 3), r(35, 6, 4, 3), r(39, 6, 1, 3), // lodge—relay
    r(7, 11, 3, 1), r(7, 12, 3, 2), r(7, 14, 3, 1), // greenhouse—boiler
    r(25, 13, 4, 1), r(25, 14, 4, 12), r(25, 26, 3, 1), // lodge—spine—depot
    r(12, 19, 1, 3), r(13, 19, 2, 3), r(15, 19, 1, 3), // boiler—watch
    r(23, 19, 2, 3), // watch—spine
    r(29, 18, 1, 3), // spine—infirmary
    r(38, 18, 1, 3), r(39, 18, 2, 3), r(41, 18, 1, 3), // infirmary—control
    r(45, 11, 3, 1), r(45, 12, 3, 2), r(45, 14, 3, 1), // relay—control
    r(28, 29, 1, 3), r(29, 29, 4, 3), r(33, 29, 1, 3), // depot—hangar
    r(45, 24, 3, 1), r(45, 25, 3, 1), r(45, 26, 3, 1), // control—hangar
  ],
  solids: [r(25, 7, 4, 2), r(33, 20, 2, 1), r(19, 30, 3, 2), r(40, 30, 3, 2)],
  doors: [
    { id: 'lodge_w', room: 'lodge', rect: r(19, 6, 1, 3) },
    { id: 'lodge_e', room: 'lodge', rect: r(34, 6, 1, 3) },
    { id: 'lodge_s', room: 'lodge', rect: r(25, 13, 4, 1) },
    { id: 'boiler_n', room: 'boiler', rect: r(7, 14, 3, 1) },
    { id: 'boiler_e', room: 'boiler', rect: r(12, 19, 1, 3) },
    { id: 'watch_w', room: 'watch', rect: r(15, 19, 1, 3) },
    { id: 'watch_e', room: 'watch', rect: r(23, 19, 1, 3) },
    { id: 'infirmary_w', room: 'infirmary', rect: r(29, 18, 1, 3) },
    { id: 'infirmary_e', room: 'infirmary', rect: r(38, 18, 1, 3) },
    { id: 'depot_n', room: 'depot', rect: r(25, 26, 3, 1) },
    { id: 'depot_e', room: 'depot', rect: r(28, 29, 1, 3) },
  ],
  stations: [
    { id: 'boiler_dials', room: 'boiler', x: 10, y: 15, label: 'Boiler Dials' },
    { id: 'relay_antenna', room: 'relay', x: 42, y: 3, label: 'Antenna Array' },
    { id: 'infirmary_samples', room: 'infirmary', x: 36, y: 16, label: 'Sample Rack' },
    { id: 'greenhouse_filter', room: 'greenhouse', x: 4, y: 3, label: 'Water Filter' },
    { id: 'depot_valve', room: 'depot', x: 15, y: 27, label: 'Pressure Valve' },
    { id: 'hangar_lever', room: 'hangar', x: 48, y: 27, label: 'De-ice Lever' },
    { id: 'control_badge', room: 'control', x: 43, y: 15, label: 'Badge Reader' },
    { id: 'boiler_wires', room: 'boiler', x: 3, y: 15, label: 'Junction Box' },
    { id: 'lodge_wires', room: 'lodge', x: 31, y: 3, label: 'Junction Box' },
    { id: 'infirmary_scanner', room: 'infirmary', x: 32, y: 21, label: 'Bio Scanner' },
    { id: 'depot_fuel', room: 'depot', x: 26, y: 27, label: 'Fuel Drums' },
    { id: 'boiler_fuel', room: 'boiler', x: 6, y: 24, label: 'Boiler Intake' },
    { id: 'greenhouse_terminal', room: 'greenhouse', x: 11, y: 3, label: 'Grow Terminal' },
    { id: 'control_uplink', room: 'control', x: 50, y: 15, label: 'Uplink' },
    { id: 'watch_console', room: 'watch', x: 19, y: 17, label: 'Monitors' },
    { id: 'control_table', room: 'control', x: 46, y: 20, label: 'Ops Map' },
    { id: 'depot_lights', room: 'depot', x: 14, y: 31, label: 'Light Panel' },
    { id: 'relay_tuner', room: 'relay', x: 50, y: 7, label: 'Comms Tuner' },
    { id: 'boiler_pad_a', room: 'boiler', x: 2, y: 17, label: 'Core Seal A' },
    { id: 'boiler_pad_b', room: 'boiler', x: 2, y: 23, label: 'Core Seal B' },
    { id: 'hull_control', room: 'control', x: 50, y: 23, label: 'Hull Keypad' },
    { id: 'hull_hangar', room: 'hangar', x: 35, y: 33, label: 'Hull Keypad' },
  ],
  ducts: [
    { id: 'd_greenhouse', room: 'greenhouse', x: 12, y: 9, links: ['d_boiler', 'd_watch'] },
    { id: 'd_boiler', room: 'boiler', x: 10, y: 23, links: ['d_greenhouse', 'd_watch'] },
    { id: 'd_watch', room: 'watch', x: 21, y: 22, links: ['d_greenhouse', 'd_boiler'] },
    { id: 'd_relay', room: 'relay', x: 49, y: 9, links: ['d_infirmary', 'd_hangar'] },
    { id: 'd_infirmary', room: 'infirmary', x: 36, y: 22, links: ['d_relay', 'd_hangar'] },
    { id: 'd_hangar', room: 'hangar', x: 48, y: 32, links: ['d_relay', 'd_infirmary'] },
  ],
  cameras: [
    { id: 'cam_spine', label: 'Spine', x: 27, y: 19.5 },
    { id: 'cam_west', label: 'West Hall', x: 13.5, y: 20.5 },
    { id: 'cam_cargo', label: 'Cargo', x: 31, y: 30.5 },
    { id: 'cam_east', label: 'East Hall', x: 40, y: 19.5 },
  ],
  spawn: { x: 27, y: 8 },
  emergency: { x: 27, y: 8 },
  monitors: 'watch_console',
  ops: 'control_table',
  sabotage: { lights: 'depot_lights', comms: 'relay_tuner', reactor: ['boiler_pad_a', 'boiler_pad_b'], hull: ['hull_control', 'hull_hangar'] },
  tasks: [
    { id: 'swipe_badge', name: 'Swipe Badge', kind: 'common', stages: [{ station: 'control_badge', minigame: 'swipe', minMs: 900 }] },
    { id: 'reroute_power', name: 'Reroute Power', kind: 'common', stages: [
      { station: 'boiler_wires', minigame: 'wires', minMs: 1200 },
      { station: 'lodge_wires', minigame: 'wires', minMs: 1200 },
    ] },
    { id: 'calibrate_dials', name: 'Calibrate Dials', kind: 'short', stages: [{ station: 'boiler_dials', minigame: 'dials', minMs: 1500 }] },
    { id: 'align_antenna', name: 'Align Antenna', kind: 'short', stages: [{ station: 'relay_antenna', minigame: 'antenna', minMs: 1200 }] },
    { id: 'sort_samples', name: 'Sort Samples', kind: 'short', stages: [{ station: 'infirmary_samples', minigame: 'sort', minMs: 2000 }] },
    { id: 'purge_water', name: 'Purge Water Filter', kind: 'short', stages: [{ station: 'greenhouse_filter', minigame: 'purge', minMs: 1500 }] },
    { id: 'bleed_valve', name: 'Bleed Valve', kind: 'short', stages: [{ station: 'depot_valve', minigame: 'pressure', minMs: 1500 }] },
    { id: 'deice_hangar', name: 'De-ice Hangar', kind: 'short', visual: 'lever', stages: [{ station: 'hangar_lever', minigame: 'lever', minMs: 2500 }] },
    { id: 'bio_scan', name: 'Bio Scan', kind: 'long', visual: 'scan', stages: [{ station: 'infirmary_scanner', minigame: 'scan', minMs: 9500 }] },
    { id: 'fuel_boiler', name: 'Fuel Boiler', kind: 'long', stages: [
      { station: 'depot_fuel', minigame: 'fuel_fetch', minMs: 2500 },
      { station: 'boiler_fuel', minigame: 'fuel_pour', minMs: 2500 },
    ] },
    { id: 'sync_grow', name: 'Sync Grow Data', kind: 'long', stages: [
      { station: 'greenhouse_terminal', minigame: 'download', minMs: 7500 },
      { station: 'control_uplink', minigame: 'upload', minMs: 7500 },
    ] },
  ],
};

export const MAPS: Record<MapDef['id'], MapDef> = { kelp: KELP, ridge: RIDGE };

export function stationById(map: MapDef, id: string): StationDef {
  const s = map.stations.find((st) => st.id === id);
  if (!s) throw new Error(`unknown station ${id} on ${map.id}`);
  return s;
}

/** Station centre in world units (stations are given as tile cells). */
export function stationPoint(map: MapDef, id: string): Point {
  const s = stationById(map, id);
  return { x: s.x + 0.5, y: s.y + 0.5 };
}
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/protocol.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { z } from 'zod';
import { CHAT_MAX_LEN, HATS, PETS, COLORS } from './constants.js';
import type { GameSettings } from './settings.js';
import type { TaskKind, MinigameId } from './map.js';

// ======================================================================= client → server
const id = z.string().min(1).max(64);
const finite = z.number().refine(Number.isFinite);

export const SabotageKind = z.enum(['lights', 'comms', 'reactor', 'hull']);
export type SabotageKind = z.infer<typeof SabotageKind>;

export const ClientMsgSchema = z.discriminatedUnion('t', [
  z.object({ t: z.literal('hello'), token: z.string().min(16).max(128) }),
  z.object({ t: z.literal('ping'), c: finite }),
  z.object({ t: z.literal('lobbies.subscribe') }),
  z.object({ t: z.literal('lobbies.unsubscribe') }),
  z.object({ t: z.literal('lobby.create'), isPublic: z.boolean(), presetId: z.string().uuid().optional() }),
  z.object({ t: z.literal('lobby.join'), code: z.string().min(1).max(12) }),
  z.object({ t: z.literal('lobby.leave') }),
  z.object({ t: z.literal('lobby.cosmetics'), color: z.number().int().min(0).max(COLORS.length - 1), hat: z.enum(HATS), pet: z.enum(PETS) }),
  z.object({ t: z.literal('lobby.settings'), patch: z.record(z.string(), z.unknown()) }),
  z.object({ t: z.literal('lobby.visibility'), isPublic: z.boolean() }),
  z.object({ t: z.literal('lobby.kick'), target: id, ban: z.boolean() }),
  z.object({ t: z.literal('lobby.start') }),
  z.object({ t: z.literal('lobby.cancelStart') }),
  z.object({ t: z.literal('chat'), text: z.string().min(1).max(CHAT_MAX_LEN) }),
  z.object({ t: z.literal('input'), seq: z.number().int().min(0), dx: finite, dy: finite }),
  z.object({ t: z.literal('task.open'), taskId: id }),
  z.object({ t: z.literal('task.complete'), taskId: id }),
  z.object({ t: z.literal('task.close') }),
  z.object({ t: z.literal('kill'), target: id }),
  z.object({ t: z.literal('report'), body: id }),
  z.object({ t: z.literal('emergency') }),
  z.object({ t: z.literal('vent.enter') }),
  z.object({ t: z.literal('vent.move'), to: id }),
  z.object({ t: z.literal('vent.exit') }),
  z.object({ t: z.literal('sabotage'), kind: SabotageKind }),
  z.object({ t: z.literal('sabotage.door'), room: id }),
  z.object({ t: z.literal('fix.open'), station: id }),
  z.object({ t: z.literal('fix.lightSwitch'), index: z.number().int().min(0).max(9) }),
  z.object({ t: z.literal('fix.comms') }),
  z.object({ t: z.literal('fix.hold'), held: z.boolean() }),
  z.object({ t: z.literal('fix.keypad'), code: z.string().regex(/^\d{5}$/) }),
  z.object({ t: z.literal('fix.close') }),
  z.object({ t: z.literal('console.open'), kind: z.enum(['monitors', 'ops']) }),
  z.object({ t: z.literal('console.close') }),
  z.object({ t: z.literal('vote'), target: z.union([id, z.literal('skip')]) }),
]);
export type ClientMsg = z.infer<typeof ClientMsgSchema>;

// ======================================================================= server → client
export type Role = 'crew' | 'mimic';
export type Phase = 'lobby' | 'countdown' | 'reveal' | 'playing' | 'meeting' | 'ejection' | 'ended';
export type MeetingStage = 'intro' | 'discussion' | 'voting' | 'results';

export interface LobbyPlayer {
  id: string; // session id
  name: string;
  color: number;
  hat: (typeof HATS)[number];
  pet: (typeof PETS)[number];
  isHost: boolean;
  connected: boolean;
  isAccount: boolean;
}

export interface LobbySummary { code: string; hostName: string; players: number; maxPlayers: number; map: GameSettings['map']; mimics: number }

export interface LobbyState {
  code: string;
  isPublic: boolean;
  hostId: string;
  phase: Phase;
  settings: GameSettings;
  players: LobbyPlayer[];
  countdownEndsAt: number | null; // server epoch ms
}

export interface TaskView {
  id: string;
  name: string;
  kind: TaskKind;
  stage: number; // index of the next stage to do (== stages.length when done)
  stages: Array<{ station: string; room: string; minigame: MinigameId }>;
  done: boolean;
}

export interface PlayerView {
  id: string;
  x: number;
  y: number;
  facing: 1 | -1;
  moving: boolean;
  ghost: boolean; // only ever sent as true to other ghosts
  visual: 'scan' | 'lever' | null; // visible task animation
  inVent: boolean; // only sent to fellow mimics
}

export interface BodyView { id: string; victim: string; x: number; y: number }

export interface SabotageView {
  kind: SabotageKind;
  endsAt: number | null; // critical sabotages only
  lightSwitches?: boolean[]; // true = up (on)
  reactorHeld?: [boolean, boolean];
  hullDone?: [boolean, boolean];
}

export interface YouView {
  x: number;
  y: number;
  lastSeq: number;
  alive: boolean;
  role: Role;
  inVent: string | null;
  killReadyAt: number;
  sabotageReadyAt: number;
  doorReadyAt: Record<string, number>;
  emergencyLeft: number;
  emergencyReadyAt: number;
  activeTask: string | null;
  activeFix: string | null;
  console: 'monitors' | 'ops' | null;
}

export interface Snapshot {
  t: 'snap';
  now: number;
  you: YouView;
  players: PlayerView[]; // only players this client is allowed to see
  bodies: BodyView[];
  closedDoors: string[];
  sabotage: SabotageView | null;
  taskBar: number | null; // 0..1, null when hidden by settings or comms
  tasks: TaskView[] | null; // null while comms are down for crew
  camsInUse: boolean;
  monitorFeeds?: Record<string, { players: PlayerView[]; bodies: BodyView[] }> | null; // null = comms down
  opsCounts?: Record<string, number> | null; // null = comms down
}

export interface RosterEntry { id: string; name: string; color: number; hat: LobbyPlayer['hat']; pet: LobbyPlayer['pet']; alive: boolean; connected: boolean }

export interface MeetingView {
  stage: MeetingStage;
  caller: string;
  reason: 'emergency' | 'body';
  bodyVictim: string | null;
  stageEndsAt: number;
  voted: string[]; // who has voted (not for whom)
  myVote: string | null;
  results?: { votes: Record<string, string[]>; skips: string[]; ejected: string | null; tie: boolean } | null;
}

export interface EjectionView { ejected: string | null; text: string; subtext: string | null; tie: boolean; skipped: boolean }

export type ServerMsg =
  | { t: 'welcome'; sessionId: string; name: string; username: string | null; serverNow: number }
  | { t: 'pong'; c: number; s: number }
  | { t: 'error'; code: ErrorCode; message: string }
  | { t: 'lobbies'; list: LobbySummary[] }
  | { t: 'lobby'; state: LobbyState }
  | { t: 'lobby.left'; reason: 'left' | 'kicked' | 'banned' | 'closed' }
  | { t: 'chat'; channel: 'lobby' | 'meeting' | 'ghost'; from: string; name: string; color: number; text: string; at: number }
  | { t: 'game.start'; role: Role; mimics: string[]; roster: RosterEntry[]; map: GameSettings['map']; settings: GameSettings }
  | { t: 'phase'; phase: Phase; endsAt: number | null; roster: RosterEntry[] }
  | Snapshot
  | { t: 'killed'; by: string } // you were eliminated
  | { t: 'meeting'; meeting: MeetingView }
  | { t: 'ejection'; ejection: EjectionView }
  | { t: 'task.opened'; taskId: string; stage: number; minigame: MinigameId; startedAt: number }
  | { t: 'task.result'; taskId: string; ok: boolean; reason?: string }
  | { t: 'fix.opened'; station: string; kind: SabotageKind; code?: string }
  | { t: 'gameover'; winner: Role; reason: EndReason; roles: Record<string, Role>; roster: RosterEntry[] }
  | { t: 'event'; kind: 'sabotage' | 'fixed' | 'door' | 'vent'; detail: string };

export type EndReason = 'tasks' | 'votes' | 'kills' | 'sabotage' | 'mimics_left' | 'crew_left';

export type ErrorCode =
  | 'BAD_MESSAGE' | 'RATE_LIMITED' | 'UNAUTHORIZED' | 'NOT_FOUND' | 'INVALID_CODE' | 'LOBBY_FULL' | 'IN_PROGRESS'
  | 'BANNED' | 'CLOSED' | 'NOT_HOST' | 'NOT_IN_LOBBY' | 'ALREADY_IN_LOBBY' | 'COLOR_TAKEN' | 'BAD_SETTINGS'
  | 'NOT_ENOUGH_PLAYERS' | 'TOO_MANY_MIMICS' | 'INVALID_ACTION' | 'SERVER_ERROR';
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared/src'
cat > 'shared/src/settings.ts' <<'__DRIFTWATCH_END_OF_FILE__'
import { z } from 'zod';
import { MAX_PLAYERS, MIN_PLAYERS } from './constants.js';

/** Snap a number to a step so the UI and DB never hold an off-grid value like 22.4999. */
const stepped = (min: number, max: number, step: number) =>
  z.number().min(min).max(max).refine((v) => Math.abs(Math.round((v - min) / step) * step + min - v) < 1e-9, {
    message: `must be a multiple of ${step} from ${min}`,
  });

export const GameSettingsSchema = z
  .object({
    map: z.enum(['kelp', 'ridge']),
    maxPlayers: z.number().int().min(MIN_PLAYERS).max(MAX_PLAYERS),
    mimicCount: z.number().int().min(1).max(3),
    confirmEjects: z.boolean(),
    anonymousVotes: z.boolean(),
    visualTasks: z.boolean(),
    taskBarUpdates: z.enum(['always', 'meetings', 'never']),
    emergencyMeetings: z.number().int().min(0).max(9),
    emergencyCooldown: stepped(0, 60, 5), // seconds
    discussionTime: stepped(0, 120, 15),
    votingTime: stepped(15, 300, 15),
    playerSpeed: stepped(0.5, 3, 0.25),
    crewVision: stepped(0.25, 5, 0.25),
    mimicVision: stepped(0.25, 5, 0.25),
    killCooldown: stepped(10, 60, 2.5),
    killDistance: z.enum(['short', 'normal', 'long']),
    commonTasks: z.number().int().min(0).max(2),
    longTasks: z.number().int().min(0).max(3),
    shortTasks: z.number().int().min(0).max(5),
  })
  .strict()
  .refine((s) => s.commonTasks + s.longTasks + s.shortTasks >= 1, { message: 'at least one task is required' });

export type GameSettings = z.infer<typeof GameSettingsSchema>;

export const DEFAULT_SETTINGS: GameSettings = {
  map: 'kelp',
  maxPlayers: 10,
  mimicCount: 1,
  confirmEjects: true,
  anonymousVotes: false,
  visualTasks: true,
  taskBarUpdates: 'always',
  emergencyMeetings: 1,
  emergencyCooldown: 15,
  discussionTime: 15,
  votingTime: 120,
  playerSpeed: 1,
  crewVision: 1,
  mimicVision: 1.5,
  killCooldown: 25,
  killDistance: 'normal',
  commonTasks: 1,
  longTasks: 1,
  shortTasks: 2,
};

/** Validate a partial update merged onto current settings. Returns the full result or an error string. */
export function mergeSettings(current: GameSettings, patch: unknown): { ok: true; value: GameSettings } | { ok: false; error: string } {
  if (typeof patch !== 'object' || patch === null || Array.isArray(patch)) return { ok: false, error: 'settings patch must be an object' };
  const parsed = GameSettingsSchema.safeParse({ ...current, ...patch });
  if (!parsed.success) return { ok: false, error: parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; ') };
  return { ok: true, value: parsed.data };
}

export const SETTING_LABELS: Record<keyof GameSettings, string> = {
  map: 'Map',
  maxPlayers: 'Max Players',
  mimicCount: 'Mimics',
  confirmEjects: 'Confirm Ejects',
  anonymousVotes: 'Anonymous Votes',
  visualTasks: 'Visual Tasks',
  taskBarUpdates: 'Task Bar Updates',
  emergencyMeetings: 'Emergency Meetings',
  emergencyCooldown: 'Emergency Cooldown',
  discussionTime: 'Discussion Time',
  votingTime: 'Voting Time',
  playerSpeed: 'Player Speed',
  crewVision: 'Crew Vision',
  mimicVision: 'Mimic Vision',
  killCooldown: 'Kill Cooldown',
  killDistance: 'Kill Distance',
  commonTasks: 'Common Tasks',
  longTasks: 'Long Tasks',
  shortTasks: 'Short Tasks',
};
__DRIFTWATCH_END_OF_FILE__
mkdir -p 'shared'
cat > 'shared/tsconfig.json' <<'__DRIFTWATCH_END_OF_FILE__'
{ "extends": "../tsconfig.base.json", "compilerOptions": { "outDir": "dist", "rootDir": "src" }, "include": ["src"] }
__DRIFTWATCH_END_OF_FILE__
cat > 'tsconfig.base.json' <<'__DRIFTWATCH_END_OF_FILE__'
{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "noUncheckedIndexedAccess": true,
    "noImplicitOverride": true,
    "noFallthroughCasesInSwitch": true,
    "esModuleInterop": true,
    "skipLibCheck": true,
    "resolveJsonModule": true,
    "isolatedModules": true,
    "declaration": true,
    "sourceMap": true
  }
}
__DRIFTWATCH_END_OF_FILE__

echo "Driftwatch unpacked into ./driftwatch — next: cd driftwatch && npm install (see README.md)"
