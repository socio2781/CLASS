/* 우리반: 화면(index.html)은 저장해 둔 것으로 바로 열고 새 버전은 뒤에서 확인해요. 나머지 파일(일정·대학 자료 등)은 최신을 먼저 받고, 인터넷이 없을 때만 저장해 둔 것을 써요 */
const CACHE='uriban-v1';
/* 켤 때 꼭 필요한 것. 설치하면서 미리 받아 둬요 (주소는 index.html 과 같게) */
const LIBS=['https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.120.0/dist/umd/supabase.js','https://cdn.jsdelivr.net/npm/pretendard@1.3.9/dist/web/variable/pretendardvariable-dynamic-subset.css'];
const HOME=new URL('./',self.location).href;
self.addEventListener('install',e=>{self.skipWaiting();e.waitUntil(caches.open(CACHE).then(c=>Promise.all([
  c.add(new Request(HOME,{cache:'no-cache'})).catch(()=>{}),
  ...LIBS.map(u=>c.match(u).then(m=>m||c.add(u)).catch(()=>{}))])))});
self.addEventListener('activate',e=>e.waitUntil((async()=>{
  for(const k of await caches.keys())if(k!==CACHE&&k!=='uriban-auth')await caches.delete(k);
  await self.clients.claim();
})()));
const put=(r,res)=>{if(res.ok){const c=res.clone();caches.open(CACHE).then(x=>x.put(r,c))}return res};
/* 새 화면을 받아 저장하고, 보여 준 것과 다르면 열린 화면에 'new'를 알려요 */
async function freshHome(old,id){
  const res=await fetch(HOME,{cache:'no-cache'});if(!res.ok)return res;
  const c=await caches.open(CACHE),neu=res.clone(),diff=old&&await old.text()!==await res.clone().text();
  if(!old||diff)await c.put(HOME,neu);
  if(diff&&id){const w=await self.clients.get(id);if(w)w.postMessage('new')}
  return res;
}
self.addEventListener('fetch',e=>{
  const r=e.request;if(r.method!=='GET')return;
  const u=new URL(r.url);
  if(r.mode==='navigate'&&(u.origin+u.pathname===HOME||u.origin+u.pathname===HOME+'index.html')){
    const hit=caches.open(CACHE).then(c=>c.match(HOME)),net=hit.then(m=>freshHome(m&&m.clone(),e.resultingClientId));
    e.waitUntil(net.catch(()=>{}));
    e.respondWith(hit.then(m=>m||net));
  }else if(u.origin===location.origin){
    e.respondWith(fetch(r).then(res=>put(r,res))
      .catch(()=>caches.match(r,{ignoreSearch:true}).then(m=>m||(r.mode==='navigate'?caches.match('./'):undefined)).then(m=>m||Response.error())));
  }else if((u.hostname==='cdn.jsdelivr.net'||u.hostname==='cdnjs.cloudflare.com')&&/\d+\.\d+/.test(u.pathname)){
    /* 버전이 고정된 라이브러리·글꼴: 저장해 둔 것을 먼저 씀 */
    e.respondWith(caches.match(r).then(m=>m||fetch(r).then(res=>put(r,res))));
  }
});
/* 휴대폰 알림: 선생님 공지나 학생 알림이 오면 띄우고, 누르면 우리반을 열어요 */
self.addEventListener('push',e=>{
  let d={};try{d=e.data?e.data.json():{}}catch(_){d={body:e.data?e.data.text():''}}
  e.waitUntil((async()=>{
    let body=d.body||'새 공지가 올라왔어요',n=d.n||0;
    /* 우리반을 보고 있으면 새 채팅은 화면 안의 창으로 바로 보여 줘요. 애플 기기는 알림을 안 띄우면 등록이 끊길 수 있어서 늘 띄워요 */
    if(/[?&](chat|alerts)/.test(d.url||'')){const w=await self.clients.matchAll({type:'window'});w.forEach(c=>c.postMessage('chat'));
      if(/[?&]chat/.test(d.url)&&w.some(c=>c.visibilityState==='visible'&&c.focused)&&!/iPhone|iPad|Macintosh/.test(self.navigator.userAgent))return}
    /* 선생님에게 오는 학생 알림(tag stu)은 한 칸에 모아요. 아직 안 연 것이 있으면 몇 건인지 덧붙여요 */
    if(d.tag==='stu')try{const old=(await self.registration.getNotifications({tag:'stu'})).reduce((a,x)=>a+(x.data&&x.data.n||0),0);if(old){body+='\n앞서 온 알림 '+old+'건 더';n+=old}}catch(_){}
    await self.registration.showNotification(d.title||'우리반 공지',{body,icon:'icon-192.png',badge:'icon-192.png',tag:d.tag||'notice',renotify:true,data:{url:d.url||'./',n},lang:'ko'});
  })());
});
self.addEventListener('notificationclick',e=>{
  e.notification.close();
  const url=new URL(e.notification.data&&e.notification.data.url||'./',self.registration.scope).href;
  e.waitUntil((async()=>{
    const all=await self.clients.matchAll({type:'window',includeUncontrolled:true});
    for(const c of all){if(c.url.startsWith(self.registration.scope)&&'focus' in c){try{await c.navigate(url)}catch(_){}return c.focus()}}
    return self.clients.openWindow(url);
  })());
});
/* 휴대폰이 알림 주소를 새로 바꾸면(가끔 생겨요) 앱을 열지 않아도 새 주소를 서버에 알려서 알림이 끊기지 않게 해요 */
self.addEventListener('pushsubscriptionchange',e=>{
  e.waitUntil((async()=>{
    const r=await (await caches.open('uriban-auth')).match('auth');if(!r)return;
    const a=await r.json(),H={apikey:a.key,'Content-Type':'application/json'};
    let sub=e.newSubscription;
    if(!sub){
      let key=e.oldSubscription&&e.oldSubscription.options&&e.oldSubscription.options.applicationServerKey;
      if(!key){const p=await (await fetch(a.url+'/rest/v1/rpc/push_pub',{method:'POST',headers:H,body:'{}'})).json();if(!p)return;
        const s=p.replace(/-/g,'+').replace(/_/g,'/');key=Uint8Array.from(atob(s+'='.repeat((4-s.length%4)%4)),c=>c.charCodeAt(0))}
      sub=await self.registration.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:key});
    }
    await fetch(a.url+'/rest/v1/rpc/stu_push_sub',{method:'POST',headers:H,body:JSON.stringify({p_token:a.tok,p_sub:sub.toJSON()})});
  })().catch(()=>{}));
});
