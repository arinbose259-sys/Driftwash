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
