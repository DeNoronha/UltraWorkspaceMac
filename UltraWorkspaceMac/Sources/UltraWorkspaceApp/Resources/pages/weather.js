const POLL=60000;
function icon(sky,x,y,r,isDay){ // simple canvas glyphs
  const sun=()=>{ g.fillStyle='#fbbf24'; g.beginPath(); g.arc(x,y,r*.55,0,7); g.fill(); g.strokeStyle='#fbbf24'; g.lineWidth=r*.12; for(let a=0;a<8;a++){ g.beginPath(); g.moveTo(x+Math.cos(a*Math.PI/4)*r*.75,y+Math.sin(a*Math.PI/4)*r*.75); g.lineTo(x+Math.cos(a*Math.PI/4)*r,y+Math.sin(a*Math.PI/4)*r); g.stroke(); } };
  const moon=()=>{ g.fillStyle='#e5e7eb'; g.beginPath(); g.arc(x,y,r*.6,0,7); g.fill(); g.fillStyle='#1c2029'; g.beginPath(); g.arc(x+r*.3,y-r*.2,r*.5,0,7); g.fill(); };
  const cloud=(dx,dy,s,col)=>{ g.fillStyle=col; g.beginPath(); g.arc(x+dx-s*.5,y+dy,s*.45,0,7); g.arc(x+dx,y+dy-s*.3,s*.6,0,7); g.arc(x+dx+s*.55,y+dy,s*.45,0,7); g.fill(); g.fillRect(x+dx-s*.5,y+dy,s*1.05,s*.45); };
  const drops=(col,len)=>{ g.strokeStyle=col; g.lineWidth=r*.1; g.lineCap='round'; for(let i=-1;i<=1;i++){ g.beginPath(); g.moveTo(x+i*r*.35,y+r*.5); g.lineTo(x+i*r*.35-r*.1,y+r*.5+len); g.stroke(); } };
  switch(sky){
    case 'clear': isDay?sun():moon(); break;
    case 'partlyCloudy': isDay?sun():moon(); cloud(r*.15,r*.25,r*.75,'#cbd5e1'); break;
    case 'cloudy': case 'fog': cloud(0,r*.1,r*.9,'#cbd5e1'); break;
    case 'drizzle': case 'rain': case 'showers': cloud(0,-r*.1,r*.85,'#94a3b8'); drops('#60a5fa',r*.4); break;
    case 'snow': cloud(0,-r*.1,r*.85,'#cbd5e1'); drops('#fff',r*.3); break;
    case 'thunder': cloud(0,-r*.1,r*.85,'#64748b'); g.fillStyle='#fbbf24'; g.beginPath(); g.moveTo(x,y+r*.3); g.lineTo(x-r*.25,y+r*.8); g.lineTo(x+r*.05,y+r*.7); g.lineTo(x-r*.1,y+r*1.1); g.lineTo(x+r*.3,y+r*.55); g.lineTo(x,y+r*.65); g.closePath(); g.fill(); break;
    default: cloud(0,r*.1,r*.9,'#94a3b8');
  }
}
const names={clear:'Clear',partlyCloudy:'Partly cloudy',cloudy:'Cloudy',fog:'Fog',drizzle:'Drizzle',rain:'Rain',showers:'Showers',snow:'Snow',thunder:'Thunderstorm',unknown:''};
function render(d){
  if(!d.place && !d.days){ txt('Waiting for the weather…',40,150,22,'#8b94a6'); return; }
  icon(d.sky,130,130,80,d.isDay);
  txt(Math.round(d.temp)+(d.unit||'°'),250,150,96,'#fff','left','700');
  txt(d.place||'',250,46,22,'#d6dbe6','left','600');
  txt((names[d.sky]||'')+'  ·  '+d.humidity+' %  ·  wind '+d.wind+' '+(d.windUnit||''),250,200,19,'#8b94a6');
  // An old forecast (no internet since) may start before today: then the first days are over.
  const all=oldS? (d.days||[]).filter(x=>new Date(x.date+'T23:59:59')>=new Date()) : d.days||[];
  const days=all.slice(1,4); days.forEach((day,i)=>{ const x=760+i*215, y=24, W=200, H=232; rr(x,y,W,H,16,'rgba(255,255,255,.07)');
    const dt=new Date(day.date+'T12:00:00'); txt(i===0?'Tomorrow':dt.toLocaleDateString(undefined,{weekday:'long'}),x+16,y+36,20,'#fff','left','700');
    icon(day.sky,x+W/2,y+110,46,true);
    txt(Math.round(day.max)+'°',x+16,y+205,30,'#fff','left','700'); txt(Math.round(day.min)+'°',x+W-16,y+205,24,'#8b94a6','right','600');
    if(day.rain>0) txt(day.rain+' % rain',x+W/2,y+H-16,14,'#60a5fa','center');
  });
  const today=all[0]; if(today) txt('Today '+Math.round(today.max)+'° / '+Math.round(today.min)+'°'+(today.rain>0?'  ·  '+today.rain+' % rain':''),250,236,17,'#b4bccb');
  // The rain of the next two hours in words; a tap on the left half opens the radar.
  const r=rainNow(); if(r){ g.font='600 16px -apple-system,Roboto,Helvetica,Arial,sans-serif'; const w=g.measureText(r.text).width;
    rr(238,246,w+78,28,14,r.wet?'rgba(96,165,250,.22)':'rgba(255,255,255,.08)'); txt(r.text,250,266,16,r.wet?'#93c5fd':'#b4bccb','left','600'); txt('Rain ›',250+w+12,266,14,'#8b94a6'); }
}

// --- the rain radar: KNMI's nowcast on a map with the rain here per five minutes beside it (elsewhere Open-Meteo's
// quarters of an hour, without the map). The pictures are asked one by one, only while the radar is open.
let RAIN=null, radar=false, openedAt=0, dirty=true, lastD=null, lastDraw=0, step=0, stepAt=0, SET=null;
const WET=0.1;                                           // mm an hour that counts as rain
function clock(t){ const d=new Date(t*1000), m=('0'+d.getMinutes()).slice(-2), h=d.getHours(); return RAIN&&RAIN.clock24h===false? (h%12||12)+':'+m+(h<12?' am':' pm') : ('0'+h).slice(-2)+':'+m; }
function rate(mm){ return RAIN&&RAIN.metric===false? (mm/25.4).toFixed(2)+' in/h' : (mm<10?mm.toFixed(1):Math.round(mm))+' mm/h'; }
// What is still ahead of the points: from the one that covers this moment.
function ahead(){ if(!RAIN||!RAIN.points) return []; const now=Date.now()/1000; return RAIN.points.filter(p=>p[0]+RAIN.step>now); }
function rainNow(){ const p=ahead(); if(p.length*(RAIN?RAIN.step:0)<1800) return null;      // too old to say anything
  const max=Math.max.apply(null,p.map(q=>q[1])), end=p[p.length-1][0]+RAIN.step;
  if(max<WET) return {wet:false,text:'Dry until '+clock(end)};
  if(p[0][1]>=WET){ const dry=p.find(q=>q[1]<WET); return {wet:true,text:(dry?'Rain until '+clock(dry[0]):'Rain until after '+clock(end))+', up to '+rate(max)}; }
  return {wet:true,text:'Rain from '+clock(p.find(q=>q[1]>=WET)[0])+', up to '+rate(max)}; }

async function rainLoop(){ let ok=false; try{ const r=await fetch('/weather/rain.json',{cache:'no-store'}); if(r.ok){ const d=await r.json(); ok=!!d.points; if(ok){ RAIN=d; dirty=true; if(radar) loadPictures(); } } }catch(e){}
  setTimeout(rainLoop, ok?120000:30000); }

// The pictures of one run: the old run's stay until the new one has its first.
let loading=0;
function loadPictures(){ if(!RAIN||!RAIN.frames||(SET&&SET.ref===RAIN.ref&&(SET.done||SET.busy))) return;
  const now=Date.now()/1000, ref=RAIN.ref, id=++loading, resume=SET&&SET.ref===ref?SET:null, s=resume||{ref,at:[],done:false};
  s.busy=true; const todo=RAIN.frames.filter(m=>ref+m*60>now-600&&!s.at.some(a=>a.m===m)); let failed=0;
  const next=()=>{ if(id!==loading||!radar){ s.busy=false; return; } const m=todo.shift(); if(m==null){ s.busy=false; s.done=!failed; return; }
    const im=new Image(); im.onload=()=>{ s.at.push({m,t:ref+m*60,im}); if(SET!==s){ SET=s; step=0; } dirty=true; next(); }; im.onerror=()=>{ if(++failed<3) next(); else s.busy=false; };
    im.src='/weather/rain/'+ref+'/'+m+'.png'; };
  next(); }

const tiles={};
function tile(z,x,y){ const k=z+'/'+x+'/'+y; if(tiles[k]) return tiles[k]; const im=new Image(); im.onload=()=>{ dirty=true; }; im.onerror=()=>setTimeout(()=>{ if(tiles[k]===im) delete tiles[k]; dirty=true; },30000); im.src='/weather/tile/'+k+'.png'; tiles[k]=im; return im; }
function renderMap(m,f){ g.save(); g.beginPath(); g.rect(0,0,m.w,m.h); g.clip();
  const x0=m.cx-m.w/2, y0=m.cy-m.h/2;
  for(let tx=Math.floor(x0/256);tx*256<x0+m.w;tx++) for(let ty=Math.floor(y0/256);ty*256<y0+m.h;ty++){ const im=tile(m.z,tx,ty); if(im.complete&&im.naturalWidth) g.drawImage(im,tx*256-x0,ty*256-y0); }
  g.fillStyle='rgba(28,32,41,.35)'; g.fillRect(0,0,m.w,m.h);
  if(f){ g.globalAlpha=.75; g.drawImage(f.im,0,0,m.w,m.h); g.globalAlpha=1; }
  const n=256*Math.pow(2,m.z), s=Math.sin(RAIN.lat*Math.PI/180), hx=(RAIN.lon+180)/360*n-x0, hy=(0.5-Math.log((1+s)/(1-s))/(4*Math.PI))*n-y0;
  g.beginPath(); g.arc(hx,hy,7,0,7); g.fillStyle='#fff'; g.fill(); g.beginPath(); g.arc(hx,hy,4.5,0,7); g.fillStyle='#ef4444'; g.fill();
  rr(12,12,f?104:210,34,10,'rgba(20,24,32,.85)'); txt(f?clock(f.t):'Loading the radar…',24,36,f?20:17,'#fff','left','700');
  txt('© OpenStreetMap · KNMI',m.w-8,m.h-8,11,'#e5e7eb','right'); g.restore(); }
function renderRadar(d){ const m=RAIN&&RAIN.map, X=m?m.w+34:40, W=1404-X, r=rainNow(), p=ahead();
  const f=m&&SET&&SET.at.length?SET.at[step%SET.at.length]:null; if(m) renderMap(m,f);
  txt(r?r.text:'No rain forecast right now.',X,42,24,r&&r.wet?'#93c5fd':'#fff','left','700');
  txt((d.place?d.place+' · ':'')+'the next two hours · '+(RAIN?RAIN.source:''),X,68,14,'#8b94a6'); txt('Back ›',1404,42,15,'#8b94a6','right','600');
  if(!r) return;
  const top=96, h=140, base=top+h, max=Math.max(2,Math.max.apply(null,p.map(q=>q[1]))*1.1), t0=p[0][0], span=p.length*RAIN.step, bw=W/p.length;
  if(f&&f.t>=t0&&f.t<t0+span){ g.fillStyle='rgba(255,255,255,.12)'; g.fillRect(X+(f.t-t0)/span*W,top,bw,h); }
  p.forEach((q,i)=>{ if(q[1]<=0) return; const y=Math.max(2,q[1]/max*h); g.fillStyle=q[1]>=7.6?'#c084fc':q[1]>=2.5?'#3b82f6':'#60a5fa'; g.fillRect(X+i*bw+1,base-y,Math.max(1,bw-2),y); });
  g.fillStyle='rgba(255,255,255,.18)'; g.fillRect(X,base,W,1);
  txt(rate(max),X,top-6,11,'#6b7280');
  for(let t=Math.ceil(t0/1800)*1800;t<t0+span;t+=1800){ const x=X+(t-t0)/span*W; g.fillStyle='rgba(255,255,255,.18)'; g.fillRect(x,base,1,6); if(x<X+W-30) txt(clock(t),x,base+22,13,'#8b94a6',x<X+20?'left':'center'); } }

function toggleRadar(){ if(!RAIN) return; radar=!radar; openedAt=Date.now(); step=0; dirty=true; if(radar) loadPictures(); }
function onKnobPress(){ toggleRadar(); }
c.addEventListener('click',ev=>{ const b=c.getBoundingClientRect(), x=(ev.clientX-b.left)*1424/b.width; if(radar||x<740) toggleRadar(); });
// Drawn on new data, on a tap, on the radar's next picture and every 20 s for the clock; the shell's own frame() would
// redraw 60 times a second. The radar closes by itself after five minutes, so it does not keep asking for pictures.
function frame(){ const t=Date.now(), n=SET?SET.at.length:0;
  if(radar&&t-openedAt>300000){ radar=false; dirty=true; }
  if(radar&&n>1&&t-stepAt>=(step%n===n-1?1800:600)){ step=(step+1)%n; stepAt=t; dirty=true; }
  if(D&&(dirty||D!==lastD||t-lastDraw>=20000)){ dirty=false; lastD=D; lastDraw=t; bg(); if(radar) renderRadar(D); else render(D); }
  setTimeout(frame,200); }
rainLoop();
