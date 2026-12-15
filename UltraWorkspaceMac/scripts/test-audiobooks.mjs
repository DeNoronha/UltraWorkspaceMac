// Run with node scripts/test-audiobooks.mjs. No network or player required.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const source = name => readFileSync(new URL('../Sources/UltraWorkspaceApp/Resources/pages/'+name,import.meta.url),'utf8');
const page = source('shell.html').split('<script>')[1].split('</script>')[0]
  .replace('{{JS}}',source('audiobooks.js')).replace('loop(); frame();','');
const calls = [];
const canvas = {
  addEventListener(type, handler){ this[type]=handler; },
  getBoundingClientRect(){ return {left:0,top:0,width:1424,height:280}; },
  getContext(){ return new Proxy({measureText:s=>({width:s.length*10})},{get:(obj,key)=>obj[key]||(()=>{})}); }
};
const room='1234567812345678', book='abcdef01abcdef01';
const data={rooms:[{id:room,name:'Listening room'}],books:[{id:book,name:'Book'}],room,book,
  current:true,playing:false,volume:8,index:13,count:18,chapter:'Kapitel 13',
  duration:2514,position:1594,remaining:5400,artID:''};
const ctx=vm.createContext({document:{getElementById:()=>canvas},data,calls});
const run=code=>vm.runInContext(code,ctx);
run(page);
run('D=data; okAt=Date.now(); act=async path=>{ calls.push(path);return {ok:true}; }; poll=async()=>true; render(D)');
assert.equal(run('clockTime(D.remaining)'),'1:30:00');
const tap=async(x,y)=>{
  run('render(D)');
  canvas.click({clientX:x,clientY:y});
  await new Promise(resolve=>setImmediate(resolve));
};
await tap(660,216);
assert.equal(calls.pop(),'/audiobooks/cmd/play-'+room+'-'+book);
data.playing=true;
await tap(660,216);
assert.equal(calls.pop(),'/audiobooks/cmd/pause-'+room+'-'+book);
await tap(150,160);
await tap(120,100);
assert.equal(calls.pop(),'/audiobooks/cmd/book-'+book);
await tap(1150,123);
await tap(120,100);
assert.equal(calls.pop(),'/audiobooks/cmd/room-'+room);
data.current=false;
await tap(812,215);
assert.equal(calls.length,0);
data.rooms=[]; data.books=[];
await tap(660,216);
assert.equal(calls.length,0);
console.log('Audiobooks touchscreen checks passed');
