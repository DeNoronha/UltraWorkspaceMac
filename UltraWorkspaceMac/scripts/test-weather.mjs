// Run with node scripts/test-weather.mjs. No network or bar required: the Weather page's rain texts and radar.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const source = name => readFileSync(new URL('../Sources/UltraWorkspaceApp/Resources/pages/'+name,import.meta.url),'utf8');
const js = source('weather.js');
// The bar's WebView is Chrome 74: no optional chaining, no ??.
assert.ok(!/\?\.[a-zA-Z([]|\?\?/.test(js+source('shell.html')),'syntax the bar does not know');
const page = source('shell.html').split('<script>')[1].split('</script>')[0].replace('{{JS}}',()=>js).replace('rainLoop();\n','\n').replace('loop(); frame();','');
const said = [], asked = [];
const canvas = { style:{}, addEventListener(t,h){ this[t]=h; }, getBoundingClientRect(){ return {left:0,top:0,width:1424,height:280}; },
  getContext(){ return new Proxy({measureText:s=>({width:s.length*8}),fillText:s=>said.push(s)},{get:(o,k)=>o[k]||(()=>{}),set:()=>true}); } };
class Image { set src(u){ asked.push(u); this.complete=true; this.naturalWidth=1; if(this.onload) queueMicrotask(()=>this.onload()); } }
const ctx = vm.createContext({ document:{getElementById:()=>canvas}, location:{pathname:'/weather'}, Image, setTimeout:()=>0, fetch:async()=>({ok:false}) });
const run = code => vm.runInContext(code,ctx);
run(page);
const now = Math.floor(Date.now()/300000)*300;
const rain = f => { ctx.points = Array.from({length:25},(_,i)=>[now-600+i*300,f(i)]);
  ctx.extra = {source:'KNMI',step:300,ref:now-600,clock24h:true,metric:true,lat:52.4,lon:4.9,frames:[...Array(13).keys()].map(i=>i*10),map:{z:8,cx:33664,cy:21536,w:700,h:280}};
  run('RAIN=Object.assign({points},extra)'); };
const hm = t => run('clock('+t+')');
rain(()=>0);            assert.equal(run('rainNow().text'),'Dry until '+hm(now-600+25*300));
rain(i=>i>=8?1.5:0);    assert.equal(run('rainNow().text'),'Rain from '+hm(now-600+8*300)+', up to 1.5 mm/h');
rain(i=>i<6?3:0);       assert.equal(run('rainNow().text'),'Rain until '+hm(now-600+6*300)+', up to 3.0 mm/h');
rain(()=>12);           assert.match(run('rainNow().text'),/^Rain until after .*, up to 12 mm\/h$/);
rain(()=>0.05);         assert.equal(run('rainNow().wet'),false);
run('RAIN.points=RAIN.points.map(p=>[p[0]-7200,p[1]])'); assert.equal(run('rainNow()'),null);   // an old forecast says nothing
rain(i=>i>=8?1.5:0);
run("D={place:'X',temp:10,unit:'°C',sky:'rain',isDay:true,humidity:80,wind:10,windUnit:'km/h',days:[]}");
canvas.click({clientX:1000,clientY:100}); assert.equal(run('radar'),false);
canvas.click({clientX:300,clientY:100});  assert.equal(run('radar'),true);
for(let i=0;i<60;i++) await null;
const pics = asked.filter(u=>u.startsWith('/weather/rain/'));
assert.equal(pics.length,12); assert.equal(new Set(pics).size,12);   // each once, without the one of ten minutes ago
run('loadPictures(); renderRadar(D)'); assert.equal(asked.filter(u=>u.startsWith('/weather/rain/')).length,12);
assert.ok(said.includes('© OpenStreetMap · KNMI'));
run('delete RAIN.map; delete RAIN.frames; SET=null; RAIN.source="Open-Meteo"; renderRadar(D)');      // outside KNMI's radar
run('openedAt=Date.now()-300001; frame()'); assert.equal(run('radar'),false);
console.log('Weather page: rain texts, radar pictures and fallback are right.');
