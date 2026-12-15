// The Mac owns the selected room and book. Only opaque IDs cross the bar API.
const POLL=1500, amber='#ffb348', muted='#a5afc1', white='#f6f7fb';
let hits=[], panel='', offset=0, image=null, art='', pending=false, notice='', until=0;
function message(s){ notice=s; until=Date.now()+3200; }
function clockTime(s){
  const n=Math.max(0,Math.floor(s)), h=Math.floor(n/3600);
  return (h?h+':':'')+String(Math.floor(n/60)%60).padStart(2,'0')+':'+String(n%60).padStart(2,'0');
}
function fit(label,w,size,weight){
  g.font=(weight||'600')+' '+size+'px Roboto,Helvetica,Arial,sans-serif';
  let s=label;
  while(s.length && g.measureText(s).width>w) s=s.slice(0,-1);
  return s===label?s:s.slice(0,-1)+'…';
}
async function send(cmd){
  if(!D || pending || Date.now()-okAt>8000) return;
  pending=true;
  try {
    const r=await act('/audiobooks/cmd/'+cmd);
    if(!r || !r.ok){ message('Busy or selection changed · Try again'); return; }
    panel=''; notice='';
    await poll();
    for(let i=0;i<12 && D.busy;i++){
      await new Promise(resolve=>setTimeout(resolve,300));
      await poll();
    }
  } finally { pending=false; }
}
function control(cmd){
  if(!D || !D.book || !D.room || (!D.current && cmd!=='play')) return;
  send(cmd+'-'+D.room+'-'+D.book);
}
function toggle(){ if(D) control(D.playing?'pause':'play'); }
function onKnob(step){ control(step>0?'louder':'softer'); }
function onKnobPress(){ toggle(); }
function onKey(n){ if(n===1) toggle(); else control(n===0?'back':'forward'); }
function button(x,y,w,h,label,fn,primary=false){
  rr(x,y,w,h,16,!fn?'#212734':primary?amber:'#303849');
  txt(fit(label,w-18,21),x+w/2,y+h/2+7,21,!fn?'#697486':primary?'#241b12':white,'center','600');
  if(fn) hits.push({x,y,w,h,fn});
}
function picker(d){
  const rooms=panel==='room', items=rooms?d.rooms:d.books;
  txt(rooms?'SONOS  /  ROOM OR GROUP':'AUDIOBOOKS  /  SONOS FAVORITES',28,43,19,amber,'left','700');
  button(1094,10,142,54,'Refresh',()=>send('refresh'));
  button(1250,10,146,54,'Close',()=>{panel='';});
  items.slice(offset,offset+6).forEach((item,i)=>{
    const x=28+(i%3)*400,y=78+Math.floor(i/3)*94;
    button(x,y,386,82,item.name,()=>send(panel+'-'+item.id),item.id===d[panel]);
  });
  button(1232,78,164,82,'Previous',offset?()=>{offset-=6;}:null);
  button(1232,172,164,82,'More',offset+6<items.length?()=>{offset+=6;}:null);
  if(!items.length) txt(rooms?'No rooms found. Check the Mac’s network.':'Add an audiobook to Sonos Favorites, then tap Refresh.',32,154,25,white);
}
function render(d){
  hits=[];
  g.fillStyle='#141924'; g.fillRect(0,0,1424,280);
  if(panel){ picker(d); return; }
  const b=d.books.find(o=>o.id===d.book), room=d.rooms.find(o=>o.id===d.room);
  if(art!==d.artID){
    image=null; art=d.artID;
    if(art){
      const cover=new Image(), key=art;
      cover.onload=()=>{ if(key===art) image=cover; };
      cover.src='/audiobooks/'+key+'.jpg';
    }
  }
  g.save(); rr(20,20,240,240,17,'#282e3d'); g.clip();
  if(image && art===d.book) g.drawImage(image,20,20,240,240);
  else txt('♫',140,170,90,amber,'center');
  g.restore();
  const openBooks=()=>{panel='book';offset=0;};
  hits.push({x:20,y:20,w:240,h:240,fn:openBooks});
  txt('AUDIOBOOKS   /   '+(d.playing?'PLAYING':d.current?'READY':'SONOS FAVORITES'),292,40,17,amber,'left','700');
  const title=b?b.name:d.busy?'Finding audiobooks…':'No audiobook favorites';
  txt(fit(title,753,35,'700'),292,88,35,white,'left','700');
  const status=(Date.now()<until && notice)||d.error||(!room?'Choose a Sonos room':!b?'Save a book in Sonos Favorites, then refresh':!d.current?'Play loads the bookmark of your audiobook service':d.chapter+'   ·   '+clockTime(d.position)+' / '+clockTime(d.duration));
  txt(fit(status,d.current?490:735,21,'400'),292,130,21,d.error?amber:muted);
  if(d.current) txt(d.remaining>0?clockTime(d.remaining)+' left':clockTime(d.duration-d.position)+' in chapter',1042,130,21,white,'right','600');
  rr(292,151,750,7,3,'#363e50');
  if(d.current && d.duration>0) rr(292,151,Math.max(7,750*Math.min(1,d.position/d.duration)),7,3,amber);
  const can=d.current && !pending;
  button(292,184,121,74,'Previous',can && d.index>1?()=>control('previous'):null);
  button(425,184,111,74,'−30 s',can?()=>control('back'):null);
  button(548,184,218,74,pending?'Working…':d.playing?'Pause':'Play',room && b && !pending?toggle:null,true);
  button(778,184,111,74,'+30 s',can?()=>control('forward'):null);
  button(901,184,141,74,'Next',can && d.index<d.count?()=>control('next'):null);
  button(1074,20,202,66,'Library  ·  '+d.books.length,openBooks);
  button(1288,20,116,66,'Refresh',()=>send('refresh'));
  button(1074,98,330,66,room?room.name+'   ›':'Choose room',()=>{panel='room';offset=0;});
  button(1074,184,91,74,'−',can?()=>control('softer'):null);
  txt(d.current?'Vol  '+d.volume:'Vol  —',1239,228,21,white,'center','600');
  button(1313,184,91,74,'+',can?()=>control('louder'):null);
}
c.addEventListener('click',ev=>{
  const r=c.getBoundingClientRect(), x=(ev.clientX-r.left)*1424/r.width, y=(ev.clientY-r.top)*280/r.height;
  const hit=hits.find(o=>x>=o.x&&x<o.x+o.w&&y>=o.y&&y<o.y+o.h);
  if(hit) hit.fn();
});
// Redraw only on state changes or interaction, not at display refresh rate.
function frame(){ if(D) render(D); setTimeout(frame,100); }
