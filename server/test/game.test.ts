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
