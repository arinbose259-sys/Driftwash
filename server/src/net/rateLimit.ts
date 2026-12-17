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
