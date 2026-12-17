/** Server-synchronised clock. The Net layer keeps `offset` updated from ping samples. */
export const clock = { offset: 0, now: () => Date.now() + clock.offset };
