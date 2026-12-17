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
