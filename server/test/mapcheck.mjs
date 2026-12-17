import { MAPS, buildGrid, TILE_FLOOR, stationPoint, KILL_DISTANCES } from '@driftwatch/shared';
let bad = 0;
for (const map of Object.values(MAPS)) {
  const g = buildGrid(map);
  const sx = Math.floor(map.spawn.x), sy = Math.floor(map.spawn.y);
  // spawn is on the table (prop) — BFS from a ring around it
  const seen = new Uint8Array(g.w * g.h); const q = [];
  const start = [[sx, sy - 3], [sx, sy + 3]].find(([x, y]) => g.cells[y * g.w + x] === TILE_FLOOR);
  if (!start) { console.log(map.id, 'no floor near spawn'); bad++; continue; }
  q.push(start); seen[start[1] * g.w + start[0]] = 1;
  while (q.length) { const [x, y] = q.pop(); for (const [nx, ny] of [[x+1,y],[x-1,y],[x,y+1],[x,y-1]]) { if (nx<0||ny<0||nx>=g.w||ny>=g.h) continue; const i = ny*g.w+nx; if (!seen[i] && g.cells[i]===TILE_FLOOR) { seen[i]=1; q.push([nx,ny]); } } }
  for (const room of map.rooms) { const c = [room.rect.x + 1, room.rect.y + 1]; let ok=false; for (let y=room.rect.y;y<room.rect.y+room.rect.h;y++) for(let x=room.rect.x;x<room.rect.x+room.rect.w;x++) if (seen[y*g.w+x]) ok=true; if(!ok){console.log(map.id,'unreachable room',room.id);bad++;} }
  const floor = (x,y)=> seen[Math.floor(y)*g.w+Math.floor(x)];
  for (const s of map.stations) if (!floor(s.x, s.y)) { console.log(map.id, 'station off floor', s.id); bad++; }
  for (const d of map.ducts) { if (!floor(d.x, d.y)) { console.log(map.id,'duct off floor',d.id); bad++; } for (const l of d.links) if (!map.ducts.find(o=>o.id===l && o.links.includes(d.id))) { console.log(map.id,'asym duct link',d.id,l); bad++; } }
  for (const c of map.cameras) if (!floor(c.x, c.y)) { console.log(map.id,'camera off floor',c.id); bad++; }
  for (const d of map.doors) for (let y=d.rect.y;y<d.rect.y+d.rect.h;y++) for(let x=d.rect.x;x<d.rect.x+d.rect.w;x++) { if(!floor(x,y)){console.log(map.id,'door off floor',d.id);bad++;} if (map.rooms.some(r=>x>=r.rect.x&&x<r.rect.x+r.rect.w&&y>=r.rect.y&&y<r.rect.y+r.rect.h)) {console.log(map.id,'door inside room',d.id);bad++;} }
  for (const t of map.tasks) for (const st of t.stages) stationPoint(map, st.station);
  for (const k of ['lights','comms']) stationPoint(map, map.sabotage[k]);
  // room doors must seal the room: BFS from room interior with its doors closed must not escape
  for (const room of map.rooms.filter(r=>r.hasDoors)) {
    const closed = new Set(); map.doors.filter(d=>d.room===room.id).forEach(d=>{for(let y=d.rect.y;y<d.rect.y+d.rect.h;y++)for(let x=d.rect.x;x<d.rect.x+d.rect.w;x++)closed.add(y*g.w+x)});
    const s2 = new Uint8Array(g.w*g.h); const q2=[[room.rect.x+Math.floor(room.rect.w/2), room.rect.y+1]]; let escaped=false;
    while(q2.length){const [x,y]=q2.pop(); const i=y*g.w+x; if(s2[i]||g.cells[i]===0||closed.has(i))continue; s2[i]=1; if(!(x>=room.rect.x&&x<room.rect.x+room.rect.w&&y>=room.rect.y&&y<room.rect.y+room.rect.h)){escaped=true;break;} q2.push([x+1,y],[x-1,y],[x,y+1],[x,y-1]);}
    if (escaped) { console.log(map.id,'room not sealed by doors',room.id); bad++; }
  }
  // ASCII preview
  let out=''; for(let y=0;y<g.h;y++){for(let x=0;x<g.w;x++){const i=y*g.w+x; out+= g.doorAt[i]>=0?'D':g.cells[i]===0?'#':g.cells[i]===2?'o':'.';} out+='\n';}
  console.log(map.id + '\n' + out);
}
console.log(bad ? `FAIL ${bad}` : 'ALL MAP CHECKS PASS');
