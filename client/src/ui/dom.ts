/** Tiny DOM helper: h('div.cls#id', {attrs}, ...children). Text children are escaped by construction. */
export function h<K extends keyof HTMLElementTagNameMap>(sel: K | `${K}.${string}` | `${K}#${string}`, attrs: Record<string, unknown> | null = null, ...kids: Array<Node | string | null | undefined | false>): HTMLElementTagNameMap[K] {
  const [tagAndId, ...classes] = sel.split('.');
  const [tag, id] = tagAndId!.split('#');
  const e = document.createElement(tag as K);
  if (id) e.id = id;
  if (classes.length) e.className = classes.join(' ');
  if (attrs) for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k.startsWith('on') && typeof v === 'function') (e as unknown as Record<string, unknown>)[k.toLowerCase()] = v;
    else if (k === 'style') e.style.cssText = String(v);
    else if (k in e && typeof v !== 'string') (e as unknown as Record<string, unknown>)[k] = v;
    else e.setAttribute(k, v === true ? '' : String(v));
  }
  for (const k of kids) if (k !== null && k !== undefined && k !== false) e.append(k);
  return e;
}

export function toast(msg: string, kind: 'error' | 'info' = 'error'): void {
  const box = document.getElementById('toasts')!;
  const t = h('div.toast', null, msg);
  if (kind === 'info') t.classList.add('info');
  box.append(t);
  while (box.children.length > 3) box.firstElementChild!.remove();
  setTimeout(() => t.remove(), 3500);
}

export const ICONS = {
  use: '<svg viewBox="0 0 48 48"><path d="M14 22v-8a4 4 0 0 1 8 0v8m0-4a4 4 0 0 1 8 0v4m0-2a4 4 0 0 1 8 0v10c0 7-5 12-12 12h-2c-5 0-8-2-11-6l-5-8a3 3 0 0 1 5-3l3 3V22" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  report: '<svg viewBox="0 0 48 48"><path d="M8 20h8l16-10v28L16 28H8z" fill="currentColor"/><path d="M36 16c3 2 4 5 4 8s-1 6-4 8" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round"/></svg>',
  kill: '<svg viewBox="0 0 48 48"><circle cx="24" cy="24" r="16" fill="none" stroke="currentColor" stroke-width="3"/><path d="M24 4v12M24 32v12M4 24h12M32 24h12" stroke="currentColor" stroke-width="3"/><circle cx="24" cy="24" r="4" fill="currentColor"/></svg>',
  sabotage: '<svg viewBox="0 0 48 48"><path d="M24 4 44 40H4z" fill="none" stroke="currentColor" stroke-width="3" stroke-linejoin="round"/><path d="M24 17v11" stroke="currentColor" stroke-width="4" stroke-linecap="round"/><circle cx="24" cy="34" r="2.5" fill="currentColor"/></svg>',
  vent: '<svg viewBox="0 0 48 48"><rect x="6" y="12" width="36" height="24" rx="3" fill="none" stroke="currentColor" stroke-width="3"/><path d="M12 19h24M12 24h24M12 29h24" stroke="currentColor" stroke-width="3"/></svg>',
  map: '<svg viewBox="0 0 48 48"><path d="M6 12l12-5 12 5 12-5v29l-12 5-12-5-12 5z" fill="none" stroke="currentColor" stroke-width="3" stroke-linejoin="round"/><path d="M18 7v29M30 12v29" stroke="currentColor" stroke-width="3"/></svg>',
};

export function iconBtn(cls: string, icon: keyof typeof ICONS, label: string, key: string, onClick: () => void): HTMLButtonElement {
  const b = h('button.act', { onclick: onClick });
  b.classList.add(cls);
  b.innerHTML = `${ICONS[icon]}<span>${label}</span><span class="key">${key}</span>`;
  return b;
}

export function fmtTime(ms: number): string { return String(Math.max(0, Math.ceil(ms / 1000))); }
