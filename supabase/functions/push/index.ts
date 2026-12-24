// 우리반: 공지를 학생 휴대폰에, 학생이 쓰고 고친 것을 선생님 휴대폰에 푸시 알림으로 보내는 함수 (Supabase Edge Function, 무료)
// Supabase 대시보드 → Edge Functions → Deploy a new function → Via Editor
// 함수 이름을 push 로 하고 이 파일 내용을 모두 붙여넣은 뒤 Deploy.
// 그다음 함수 설정(Details)에서 JWT 확인 스위치(Verify JWT)를 끄고 저장해요.
// (선생님인지는 이 함수가 데이터베이스에 직접 물어서 확인해요. 비밀 키를 따로 넣을 필요 없어요)
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const out = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });

type Sub = { endpoint: string; sub: webpush.PushSubscription };
// 모두에게 보내고, 보낸 수와 이제 없는 기기 주소를 돌려줘요
async function sendAll(subs: Sub[], msg: string) {
  const dead: string[] = [];
  let sent = 0;
  for (let i = 0; i < subs.length; i += 50) {
    await Promise.all(subs.slice(i, i + 50).map(async (s) => {
      try {
        await webpush.sendNotification(s.sub, msg, { TTL: 60 * 60 * 24, urgency: "high" });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410 || code === 403) dead.push(s.endpoint);
      }
    }));
  }
  return { sent, dead };
}

// 새 공개 열쇠(publishable)가 있으면 그것을, 없으면 예전 anon 열쇠를 써요
function publicKey() {
  try {
    const k = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}");
    const v = k.default ?? Object.values(k)[0];
    if (v) return String(v);
  } catch (_) { /* 예전 열쇠로 */ }
  return Deno.env.get("SUPABASE_ANON_KEY") ?? "";
}

const SITE = "https://socio2781.github.io/CLASS/";

// 학생이 쓰거나 고치면 데이터베이스가 암호를 대고 불러요 → 선생님 기기로 보내요
async function toTeacher(secret: string, test: boolean) {
  const db = createClient(Deno.env.get("SUPABASE_URL")!, publicKey(), { auth: { persistSession: false } });
  const { data, error } = await db.rpc("hook_push_get", { p_secret: secret, p_test: test });
  if (error) return out({ error: error.message }, 403);
  const lines: string[] = test ? ["시험 알림이에요. 이렇게 떠요"] : data?.lines ?? [];
  const subs: Sub[] = data?.subs ?? [];
  if (!lines.length || !subs.length) return out({ sent: 0, total: subs.length });
  if (!data.pub || !data.priv) return out({ error: "no_keys" }, 400);
  webpush.setVapidDetails(SITE, data.pub, data.priv);
  const body = lines.slice(0, 3).join("\n") + (lines.length > 3 ? `\n외 ${lines.length - 3}건` : "");
  const { sent, dead } = await sendAll(subs, JSON.stringify({ title: "우리반 학생 알림", body, tag: "stu", n: lines.length, url: "./?alerts" }));
  if (dead.length) await db.rpc("hook_push_drop", { p_secret: secret, p_endpoints: dead });
  return out({ sent, total: subs.length, dropped: dead.length });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const body = await req.json().catch(() => ({}));
    if (body.hook) return await toTeacher(String(body.hook), body.test === true);

    const auth = req.headers.get("Authorization") ?? "";
    const key = req.headers.get("apikey") ?? publicKey();
    // 부른 사람의 로그인 그대로 데이터베이스에 물어요: 선생님이 아니면 t_push_get 이 거절해요
    const db = createClient(Deno.env.get("SUPABASE_URL")!, key, {
      global: { headers: { Authorization: auth } },
      auth: { persistSession: false },
    });
    const title = String(body.title ?? "우리반 공지").slice(0, 60);
    const text = String(body.body ?? "").slice(0, 300);
    if (!text) return out({ error: "empty" }, 400);

    // sids 가 있으면 그 학생들(예: 미제출 학생)에게만 보내요
    const sids = Array.isArray(body.sids) ? body.sids.map(Number).filter(Number.isInteger).slice(0, 1000) : null;
    if (sids && !sids.length) return out({ sent: 0, total: 0, dropped: 0, picked: true });
    const { data, error } = await db.rpc("t_push_get", sids ? { p_sids: sids } : {});
    if (error) return out({ error: error.message }, 403);
    if (!data?.pub || !data?.priv) return out({ error: "no_keys" }, 400);
    webpush.setVapidDetails(String(body.site ?? SITE), data.pub, data.priv);

    const msg = JSON.stringify({ title, body: text, tag: "notice-" + Date.now(), url: body.url ?? "./" });
    const subs: Sub[] = data.subs ?? [];
    const { sent, dead } = await sendAll(subs, msg);
    if (dead.length) await db.rpc("t_push_drop", { p_endpoints: dead });
    return out({ sent, total: subs.length, dropped: dead.length, picked: !!sids });
  } catch (e) {
    return out({ error: String(e) }, 500);
  }
});
