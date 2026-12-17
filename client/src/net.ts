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
