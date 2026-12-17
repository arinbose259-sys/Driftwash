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
