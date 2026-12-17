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
