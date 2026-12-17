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
