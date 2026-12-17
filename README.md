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
