/* 우리반: 화면 파일은 항상 최신을 먼저 받고, 인터넷이 없을 때만 저장해 둔 것을 씀 */
const CACHE='uriban-v1';
self.addEventListener('install',()=>self.skipWaiting());
self.addEventListener('activate',e=>e.waitUntil((async()=>{
  for(const k of await caches.keys())if(k!==CACHE)await caches.delete(k);
  await self.clients.claim();
})()));
const put=(r,res)=>{if(res.ok){const c=res.clone();caches.open(CACHE).then(x=>x.put(r,c))}return res};
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const u=new URL(r.url);
  if(u.origin===location.origin){
    e.respondWith(fetch(r).then(res=>put(r,res))
      .catch(()=>caches.match(r,{ignoreSearch:true}).then(m=>m||(r.mode==='navigate'?caches.match('./'):undefined)).then(m=>m||Response.error())));
  }else if((u.hostname==='cdn.jsdelivr.net'||u.hostname==='cdnjs.cloudflare.com')&&/\d+\.\d+/.test(u.pathname)){
    /* 버전이 고정된 라이브러리·글꼴: 저장해 둔 것을 먼저 씀 */
    e.respondWith(caches.match(r).then(m=>m||fetch(r).then(res=>put(r,res))));
  }
});
