import { api } from './net.js';

const KEY = 'dw.token';

/** Holds the opaque session token in localStorage so a reload or a dropped connection resumes the same seat. */
export const session = {
  get token(): string | null { return localStorage.getItem(KEY); },
  async createGuest(name: string): Promise<void> {
    const r = await api<{ token: string }>('/api/session', { body: { name } });
    localStorage.setItem(KEY, r.token);
  },
  async login(username: string, password: string, name: string): Promise<void> {
    const r = await api<{ token: string }>('/api/login', { body: { username, password, name } });
    localStorage.setItem(KEY, r.token);
  },
  clear(): void { localStorage.removeItem(KEY); },
};
