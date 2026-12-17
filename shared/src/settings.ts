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
