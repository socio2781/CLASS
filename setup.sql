-- 우리반 학급 홈페이지: Supabase 데이터베이스 설정 (무료 요금제)
-- Supabase 대시보드 → SQL Editor → New query 에 이 파일 전체를 붙여넣고 Run 을 누르세요.
-- 여러 번 실행해도 안전해요(이미 있는 것은 건너뜀). 학생 자료는 지워지지 않아요.
--
-- 구조
--  · 선생님: Supabase 로그인(이메일·비밀번호). 처음 가입한 한 사람만 선생님이 돼요.
--  · 학생: 학번 + 비밀번호. 비밀번호는 암호화(bcrypt)해서 저장, 선생님도 볼 수 없어요.
--  · 학급 자료(cls): 선생님만 읽고 쓰기. 학생은 아래 함수로 '자기 것'만 받아요.
--  · 학생이 낸 것(inbox): 학생은 함수로 넣기만, 선생님은 실시간으로 받아요.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.teachers (uid uuid primary key, created_at timestamptz default now());
create table if not exists public.cls (id int primary key default 1 check (id = 1), doc jsonb, ver int not null default 0, updated_at timestamptz default now());
insert into public.cls (id, doc, ver) values (1, null, 0) on conflict (id) do nothing;
create table if not exists public.accounts (sid int primary key, pw text not null, must_change boolean not null default true,
  fails int not null default 0, locked_until timestamptz, changed_at timestamptz, last_login timestamptz);
create table if not exists public.sessions (token uuid primary key default gen_random_uuid(), sid int not null references public.accounts(sid) on delete cascade,
  created_at timestamptz default now(), last_at timestamptz default now());
create table if not exists public.inbox (id bigserial primary key, sid int not null, kind text not null, ref text not null default '',
  payload jsonb not null default '{}'::jsonb, at timestamptz not null default now());
create index if not exists inbox_sid_idx on public.inbox (sid, id);

alter table public.teachers enable row level security;
alter table public.cls enable row level security;
alter table public.accounts enable row level security;
alter table public.sessions enable row level security;
alter table public.inbox enable row level security;

create or replace function public.is_teacher() returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.teachers where uid = auth.uid()) $$;

drop policy if exists t_self on public.teachers;
create policy t_self on public.teachers for select to authenticated using (uid = auth.uid());
drop policy if exists cls_t on public.cls;
create policy cls_t on public.cls for select to authenticated using (public.is_teacher());
drop policy if exists inbox_t on public.inbox;
create policy inbox_t on public.inbox for select to authenticated using (public.is_teacher());
-- accounts, sessions: 정책 없음 = 아무도 직접 못 읽음 (함수로만)

revoke all on public.teachers, public.cls, public.accounts, public.sessions, public.inbox from anon;
revoke all on public.accounts, public.sessions from authenticated;
grant select on public.teachers, public.cls, public.inbox to authenticated;

-- 실시간 알림: 학생이 내면 선생님 화면에 바로 뜨게
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'inbox') then
    execute 'alter publication supabase_realtime add table public.inbox';
  end if;
end $$;

------------------------------------------------------------------ 선생님
create or replace function public.claim_teacher() returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return false; end if;
  if exists (select 1 from public.teachers where uid = auth.uid()) then return true; end if;
  if exists (select 1 from public.teachers) then return false; end if;
  insert into public.teachers (uid) values (auth.uid());
  return true;
end $$;

create or replace function public.t_save(p_doc jsonb, p_ver int) returns int language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  update public.cls set doc = p_doc, ver = ver + 1, updated_at = now() where id = 1 and ver = p_ver returning ver into v;
  if v is null then raise exception 'conflict'; end if;
  return v;
end $$;

-- p_rows: [{"sid":20301,"pw":"임시비번"}, ...]  비밀번호는 여기서 암호화
create or replace function public.t_set_passwords(p_rows jsonb) returns int language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; n int := 0; s int; p text;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    s := (r->>'sid')::int; p := r->>'pw';
    if s is null or p is null or length(p) < 4 then continue; end if;
    insert into public.accounts (sid, pw, must_change, fails, locked_until, changed_at)
      values (s, extensions.crypt(p, extensions.gen_salt('bf')), true, 0, null, null)
      on conflict (sid) do update set pw = excluded.pw, must_change = true, fails = 0, locked_until = null, changed_at = null;
    delete from public.sessions where sid = s;
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.t_delete_accounts(p_sids int[]) returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  delete from public.accounts where sid = any(p_sids);
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.t_accounts() returns table (sid int, must_change boolean, last_login timestamptz, locked boolean) language sql security definer set search_path = public as $$
  select a.sid, a.must_change, a.last_login, coalesce(a.locked_until > now(), false) from public.accounts a where public.is_teacher() order by a.sid
$$;

------------------------------------------------------------------ 학생
create or replace function public._sid(p_token uuid) returns int language plpgsql security definer set search_path = public as $$
declare s int;
begin
  update public.sessions set last_at = now() where token = p_token and last_at > now() - interval '120 days' returning sid into s;
  if s is null then raise exception 'no_session'; end if;
  return s;
end $$;
revoke all on function public._sid(uuid) from public, anon, authenticated;

create or replace function public.stu_login(p_sid int, p_pw text) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a public.accounts; t uuid;
begin
  select * into a from public.accounts where sid = p_sid;
  -- 틀렸을 때는 오류 대신 결과로 알려 줘야 틀린 횟수가 저장돼요 (10번 틀리면 10분 잠김)
  if a.sid is null then perform pg_sleep(0.4); return jsonb_build_object('error', 'bad_login'); end if;
  if a.locked_until is not null and a.locked_until > now() then return jsonb_build_object('error', 'locked'); end if;
  if a.pw <> extensions.crypt(coalesce(p_pw, ''), a.pw) then
    update public.accounts set fails = fails + 1, locked_until = case when fails + 1 >= 10 then now() + interval '10 minutes' else null end where sid = p_sid;
    return jsonb_build_object('error', 'bad_login');
  end if;
  update public.accounts set fails = 0, locked_until = null, last_login = now() where sid = p_sid;
  delete from public.sessions where sid = p_sid and last_at < now() - interval '120 days';
  insert into public.sessions (sid) values (p_sid) returning token into t;
  return jsonb_build_object('token', t, 'must_change', a.must_change);
end $$;

create or replace function public.stu_change_pw(p_token uuid, p_old text, p_new text) returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare s int; a public.accounts;
begin
  s := public._sid(p_token);
  select * into a from public.accounts where sid = s;
  if a.pw <> extensions.crypt(coalesce(p_old, ''), a.pw) then raise exception 'bad_old'; end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'too_short'; end if;
  update public.accounts set pw = extensions.crypt(p_new, extensions.gen_salt('bf')), must_change = false, changed_at = now() where sid = s;
  delete from public.sessions where sid = s and token <> p_token;
  return true;
end $$;

create or replace function public.stu_logout(p_token uuid) returns void language sql security definer set search_path = public as $$
  delete from public.sessions where token = p_token
$$;

-- 학생에게 보낼 것: 공지·제출함·양식·투표·목록 + 자기 학생 기록 + 자기 제출만
create or replace function public.stu_view(p_token uuid) returns jsonb language plpgsql security definer set search_path = public as $$
declare s int; d jsonb; me jsonb; subs jsonb; v jsonb; ev jsonb; mc boolean;
begin
  s := public._sid(p_token);
  select must_change into mc from public.accounts where sid = s;
  select doc into d from public.cls where id = 1;
  if d is null then return jsonb_build_object('empty', true, 'sid', s); end if;
  select e - 'memo' into me from jsonb_array_elements(coalesce(d->'stu', '[]'::jsonb)) e where (e->>'id')::int = s limit 1;
  select coalesce(jsonb_object_agg(k, case when val ? s::text then jsonb_build_object(s::text, val->s::text) else '{}'::jsonb end), '{}'::jsonb)
    into subs from jsonb_each(coalesce(d->'subs', '{}'::jsonb)) as x(k, val);
  v := coalesce(d->'vote', '{}'::jsonb);
  v := (v - 'ballots') || jsonb_build_object('ballots', case when v->'ballots' ? s::text then jsonb_build_object(s::text, v->'ballots'->s::text) else '{}'::jsonb end);
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'sid', i.sid, 'kind', i.kind, 'ref', i.ref, 'payload', i.payload, 'at', i.at) order by i.id), '[]'::jsonb)
    into ev from public.inbox i where i.sid = s and i.id > coalesce((d->>'appliedId')::bigint, 0);
  return jsonb_build_object('sid', s, 'must_change', mc, 'me', me, 'cls', d->'cls', 'notices', d->'notices', 'tasks', d->'tasks', 'forms', d->'forms',
    'lists', d->'lists', 'vote', v, 'subs', subs,
    'reqs', coalesce((select jsonb_agg(r) from jsonb_array_elements(coalesce(d->'reqs', '[]'::jsonb)) r where (r->>'sid')::int = s), '[]'::jsonb),
    'gNew', case when d->'gNew' ? s::text then jsonb_build_object(s::text, d->'gNew'->s::text) else '{}'::jsonb end,
    'lastImp', d->'lastImp', 'events', ev);
end $$;

create or replace function public.stu_send(p_token uuid, p_kind text, p_ref text, p_payload jsonb) returns bigint language plpgsql security definer set search_path = public as $$
declare s int; n int; i bigint;
begin
  s := public._sid(p_token);
  if p_kind not in ('sub', 'ballot', 'req', 'info', 'gconf', 'down') then raise exception 'bad_kind'; end if;
  if length(coalesce(p_payload, '{}'::jsonb)::text) > 20000 or length(coalesce(p_ref, '')) > 200 then raise exception 'too_big'; end if;
  select count(*) into n from public.inbox where sid = s and at > now() - interval '1 day';
  if n >= 300 then raise exception 'too_many'; end if;
  insert into public.inbox (sid, kind, ref, payload) values (s, p_kind, coalesce(p_ref, ''), coalesce(p_payload, '{}'::jsonb)) returning id into i;
  return i;
end $$;

revoke all on function public.claim_teacher(), public.t_save(jsonb, int), public.t_set_passwords(jsonb), public.t_delete_accounts(int[]), public.t_accounts() from anon, public;
grant execute on function public.claim_teacher(), public.t_save(jsonb, int), public.t_set_passwords(jsonb), public.t_delete_accounts(int[]), public.t_accounts(), public.is_teacher() to authenticated;
grant execute on function public.stu_login(int, text), public.stu_change_pw(uuid, text, text), public.stu_logout(uuid), public.stu_view(uuid), public.stu_send(uuid, text, text, jsonb) to anon, authenticated;

------------------------------------------------------------------ 휴대폰 알림(푸시) — 2026-12-21 추가
-- 공지를 올리면 알림을 켠 학생 휴대폰에 바로 떠요. 보내기는 Edge Function 'push' 가 해요(무료).
-- 알림 열쇠(push_keys)는 선생님 화면이 처음 한 번 자동으로 만들어요. 학생은 공개 열쇠만 받아요.
create table if not exists public.push_keys (id int primary key default 1 check (id = 1), pub text not null, priv text not null, created_at timestamptz default now());
create table if not exists public.push_subs (endpoint text primary key, sid int not null references public.accounts(sid) on delete cascade,
  sub jsonb not null, created_at timestamptz default now(), last_at timestamptz default now());
create index if not exists push_subs_sid_idx on public.push_subs (sid);
alter table public.push_keys enable row level security;
alter table public.push_subs enable row level security;
revoke all on public.push_keys, public.push_subs from anon, authenticated;

create or replace function public.push_pub() returns text language sql stable security definer set search_path = public as $$
  select pub from public.push_keys where id = 1
$$;

create or replace function public.t_push_setkeys(p_pub text, p_priv text) returns text language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if length(coalesce(p_pub, '')) < 80 or length(coalesce(p_priv, '')) < 40 then raise exception 'bad_key'; end if;
  -- 이미 있으면 바꾸지 않아요(바꾸면 학생들이 켜 둔 알림이 모두 끊겨요)
  insert into public.push_keys (id, pub, priv) values (1, p_pub, p_priv) on conflict (id) do nothing;
  select pub into v from public.push_keys where id = 1;
  return v;
end $$;

-- p_sids 를 주면 그 학생들(예: 미제출 학생)의 기기만, 안 주면 모두
drop function if exists public.t_push_get();
create or replace function public.t_push_get(p_sids int[] default null) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  return jsonb_build_object('pub', (select pub from public.push_keys where id = 1), 'priv', (select priv from public.push_keys where id = 1),
    'subs', coalesce((select jsonb_agg(jsonb_build_object('endpoint', endpoint, 'sub', sub)) from public.push_subs where p_sids is null or sid = any(p_sids)), '[]'::jsonb));
end $$;

create or replace function public.t_push_drop(p_endpoints text[]) returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  delete from public.push_subs where endpoint = any(p_endpoints);
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.t_push_count() returns int language sql stable security definer set search_path = public as $$
  select case when public.is_teacher() then (select count(distinct sid)::int from public.push_subs) else 0 end
$$;

create or replace function public.stu_push_sub(p_token uuid, p_sub jsonb) returns boolean language plpgsql security definer set search_path = public as $$
declare s int; ep text;
begin
  s := public._sid(p_token);
  ep := p_sub->>'endpoint';
  if ep is null or ep !~ '^https://' or length(ep) > 1000 or p_sub->'keys'->>'p256dh' is null or p_sub->'keys'->>'auth' is null
     or length(p_sub::text) > 3000 then raise exception 'bad_sub'; end if;
  insert into public.push_subs (endpoint, sid, sub) values (ep, s, jsonb_build_object('endpoint', ep, 'keys', p_sub->'keys'))
    on conflict (endpoint) do update set sid = excluded.sid, sub = excluded.sub, last_at = now();
  -- 한 학생당 기기 5대까지
  delete from public.push_subs where sid = s and endpoint in (select endpoint from public.push_subs where sid = s order by last_at desc offset 5);
  return true;
end $$;

create or replace function public.stu_push_unsub(p_token uuid, p_endpoint text) returns boolean language plpgsql security definer set search_path = public as $$
declare s int;
begin
  s := public._sid(p_token);
  delete from public.push_subs where sid = s and endpoint = p_endpoint;
  return true;
end $$;

revoke all on function public.t_push_setkeys(text, text), public.t_push_get(int[]), public.t_push_drop(text[]), public.t_push_count() from anon, public;
grant execute on function public.t_push_setkeys(text, text), public.t_push_get(int[]), public.t_push_drop(text[]), public.t_push_count() to authenticated;
grant execute on function public.push_pub(), public.stu_push_sub(uuid, jsonb), public.stu_push_unsub(uuid, text) to anon, authenticated;
