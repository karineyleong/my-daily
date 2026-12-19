const C='plan-v114';
const SHELL=['./','index.html','supabase.js','course-it.js','manifest.json','app-icon-192.png','app-icon-180.png'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(C).then(c=>Promise.allSettled(SHELL.map(u=>c.add(u)))).then(()=>self.skipWaiting()))});
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==C).map(k=>caches.delete(k)))).then(()=>clients.claim())));
self.addEventListener('fetch',e=>{
  if(e.request.method!=='GET'||!e.request.url.startsWith(self.location.origin))return;
  const isNav=e.request.mode==='navigate';
  e.respondWith(caches.match(isNav?'index.html':e.request,{ignoreSearch:true}).then(hit=>{
    const net=fetch(e.request).then(r=>{if(r&&r.ok){const c=r.clone();caches.open(C).then(x=>x.put(isNav?'index.html':e.request,c))}return r}).catch(()=>hit||caches.match('index.html'));
    return hit||net;
  }));
});
