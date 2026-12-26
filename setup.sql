-- 우리반 학급 홈페이지: Supabase 데이터베이스 설정 (무료 요금제)
-- Supabase 대시보드 → SQL Editor → New query 에 이 파일 전체를 붙여넣고 Run 을 누르세요.
-- 여러 번 실행해도 안전해요(이미 있는 것은 건너뜀). 학생 자료는 지워지지 않아요.
--
-- 구조
--  · 선생님: Supabase 로그인(이메일·비밀번호). 처음 가입한 한 사람만 선생님이 돼요.
--  · 학생: 학번 + 비밀번호. 비밀번호는 암호화(bcrypt)해서 저장, 선생님도 볼 수 없어요.
--  · 학급 자료(cls): 선생님만 읽고 쓰기. 학생은 아래 함수로 '자기 것'만 받아요.
--  · 학생이 낸 것(inbox): 학생은 함수로 넣기만, 선생님은 실시간으로 받아요.
--  · 1:1 채팅(chat): 선생님과 그 학생만 봐요. 학생은 함수로 자기 대화만 받아요.
--  · 학급은 여러 개(학년도별) 만들 수 있어요. cls 한 줄이 학급 하나이고, 그중 하나만 '올해 학급'(cur)이에요.
--    학생 로그인·제출·휴대폰 알림은 올해 학급에서만 돼요. 지난 학급은 선생님만 열어 볼 수 있어요.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.teachers (uid uuid primary key, created_at timestamptz default now());
create table if not exists public.cls (id int primary key, doc jsonb, ver int not null default 0, updated_at timestamptz default now());
insert into public.cls (id, doc, ver) select 1, null, 0 where not exists (select 1 from public.cls);
create table if not exists public.accounts (sid int primary key, pw text not null, must_change boolean not null default true,
  fails int not null default 0, locked_until timestamptz, changed_at timestamptz, last_login timestamptz);
create table if not exists public.sessions (token uuid primary key default gen_random_uuid(), sid int not null references public.accounts(sid) on delete cascade,
  created_at timestamptz default now(), last_at timestamptz default now());
create table if not exists public.inbox (id bigserial primary key, sid int not null, kind text not null, ref text not null default '',
  payload jsonb not null default '{}'::jsonb, at timestamptz not null default now());
create index if not exists inbox_sid_idx on public.inbox (sid, id);

-- 학급 여러 개 쓰기(2026-12-23 추가): 전에 쓰던 자료는 모두 1번 학급이 되고, 1번이 올해 학급이 돼요
alter table public.cls drop constraint if exists cls_id_check;
alter table public.cls alter column id drop default;
alter table public.cls add column if not exists cur boolean not null default false;
create unique index if not exists cls_cur_idx on public.cls (cur) where cur;
update public.cls set cur = true where id = (select max(id) from public.cls) and not exists (select 1 from public.cls where cur);
create sequence if not exists public.cls_id_seq start 2;
revoke all on sequence public.cls_id_seq from anon, authenticated;
do $$ begin
  -- 해마다 같은 학번이 나올 수 있어서 계정·로그인·제출을 '학급 + 학번'으로 나눠요 (처음 한 번만 실행돼요)
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'accounts' and column_name = 'cid') then
    alter table if exists public.push_subs drop constraint if exists push_subs_sid_fkey;
    alter table public.sessions drop constraint if exists sessions_sid_fkey;
    alter table public.accounts add column cid int not null default 1 references public.cls(id) on delete cascade;
    alter table public.accounts drop constraint accounts_pkey;
    alter table public.accounts add primary key (cid, sid);
    alter table public.accounts alter column cid drop default;
    alter table public.sessions add column cid int not null default 1;
    alter table public.sessions add constraint sessions_acc_fkey foreign key (cid, sid) references public.accounts (cid, sid) on delete cascade;
    alter table public.sessions alter column cid drop default;
    alter table public.inbox add column cid int not null default 1 references public.cls(id) on delete cascade;
    alter table public.inbox alter column cid drop default;
  end if;
end $$;
create index if not exists inbox_cid_idx on public.inbox (cid, id);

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

-- 학급 목록·만들기·올해 학급 정하기·지우기
create or replace function public.t_classes() returns table (id int, cur boolean, info jsonb, n int) language sql stable security definer set search_path = public as $$
  select c.id, c.cur, coalesce(c.doc->'cls', '{}'::jsonb), jsonb_array_length(coalesce(c.doc->'stu', '[]'::jsonb)) from public.cls c where public.is_teacher() order by c.id
$$;

create or replace function public.t_class_new(p_doc jsonb) returns int language plpgsql security definer set search_path = public as $$
declare i int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if p_doc is null or jsonb_typeof(p_doc) <> 'object' then raise exception 'bad_doc'; end if;
  insert into public.cls (id, doc) values (nextval('public.cls_id_seq'), p_doc) returning id into i;
  return i;
end $$;

create or replace function public.t_class_cur(p_cid int) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if not exists (select 1 from public.cls where id = p_cid) then raise exception 'no_class'; end if;
  update public.cls set cur = false where cur and id <> p_cid;
  update public.cls set cur = true where id = p_cid;
  return true;
end $$;

-- 학급을 지우면 그 학급의 학생 계정·제출·알림 등록도 함께 지워져요. 올해 학급은 지울 수 없어요
create or replace function public.t_class_delete(p_cid int) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if exists (select 1 from public.cls where id = p_cid and cur) then raise exception 'is_current'; end if;
  delete from public.cls where id = p_cid;
  return found;
end $$;

drop function if exists public.t_save(jsonb, int);
create or replace function public.t_save(p_doc jsonb, p_ver int, p_cid int default 1) returns int language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  update public.cls set doc = p_doc, ver = ver + 1, updated_at = now() where id = p_cid and ver = p_ver returning ver into v;
  if v is null then raise exception 'conflict'; end if;
  return v;
end $$;

-- p_rows: [{"sid":20301,"pw":"임시비번"}, ...]  비밀번호는 여기서 암호화
drop function if exists public.t_set_passwords(jsonb);
create or replace function public.t_set_passwords(p_rows jsonb, p_cid int default 1) returns int language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb; n int := 0; s int; p text;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    s := (r->>'sid')::int; p := r->>'pw';
    if s is null or p is null or length(p) < 4 then continue; end if;
    insert into public.accounts (cid, sid, pw, must_change, fails, locked_until, changed_at)
      values (p_cid, s, extensions.crypt(p, extensions.gen_salt('bf')), true, 0, null, null)
      on conflict (cid, sid) do update set pw = excluded.pw, must_change = true, fails = 0, locked_until = null, changed_at = null;
    delete from public.sessions where cid = p_cid and sid = s;
    n := n + 1;
  end loop;
  return n;
end $$;

drop function if exists public.t_delete_accounts(int[]);
create or replace function public.t_delete_accounts(p_sids int[], p_cid int default 1) returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  delete from public.accounts where cid = p_cid and sid = any(p_sids);
  get diagnostics n = row_count;
  -- 삭제한 학생이 냈던 것도 함께 지워요
  delete from public.inbox where cid = p_cid and sid = any(p_sids);
  return n;
end $$;

drop function if exists public.t_accounts();
create or replace function public.t_accounts(p_cid int default 1) returns table (sid int, must_change boolean, last_login timestamptz, locked boolean) language sql security definer set search_path = public as $$
  select a.sid, a.must_change, a.last_login, coalesce(a.locked_until > now(), false) from public.accounts a where public.is_teacher() and a.cid = p_cid order by a.sid
$$;

------------------------------------------------------------------ 학생
-- 로그인 표 확인. 지난 학급이면 'class_closed' (로그인 표는 지우지 않아서, 다시 올해 학급이 되면 그대로 들어와요)
drop function if exists public._sid(uuid);
create or replace function public._who(p_token uuid) returns public.sessions language plpgsql security definer set search_path = public as $$
declare w public.sessions;
begin
  update public.sessions set last_at = now() where token = p_token and last_at > now() - interval '120 days' returning * into w;
  if w.token is null then raise exception 'no_session'; end if;
  if not exists (select 1 from public.cls where id = w.cid and cur) then raise exception 'class_closed'; end if;
  return w;
end $$;
revoke all on function public._who(uuid) from public, anon, authenticated;

create or replace function public.stu_login(p_sid int, p_pw text) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare a public.accounts; t uuid;
begin
  select * into a from public.accounts where sid = p_sid and cid = (select id from public.cls where cur);
  -- 틀렸을 때는 오류 대신 결과로 알려 줘야 틀린 횟수가 저장돼요 (10번 틀리면 10분 잠김)
  if a.sid is null then perform pg_sleep(0.4); return jsonb_build_object('error', 'bad_login'); end if;
  if a.locked_until is not null and a.locked_until > now() then return jsonb_build_object('error', 'locked'); end if;
  if a.pw <> extensions.crypt(coalesce(p_pw, ''), a.pw) then
    update public.accounts set fails = fails + 1, locked_until = case when fails + 1 >= 10 then now() + interval '10 minutes' else null end where cid = a.cid and sid = p_sid;
    return jsonb_build_object('error', 'bad_login');
  end if;
  update public.accounts set fails = 0, locked_until = null, last_login = now() where cid = a.cid and sid = p_sid;
  delete from public.sessions where cid = a.cid and sid = p_sid and last_at < now() - interval '120 days';
  insert into public.sessions (cid, sid) values (a.cid, p_sid) returning token into t;
  return jsonb_build_object('token', t, 'must_change', a.must_change);
end $$;

create or replace function public.stu_change_pw(p_token uuid, p_old text, p_new text) returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare w public.sessions; a public.accounts;
begin
  w := public._who(p_token);
  select * into a from public.accounts where cid = w.cid and sid = w.sid;
  if a.pw <> extensions.crypt(coalesce(p_old, ''), a.pw) then raise exception 'bad_old'; end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'too_short'; end if;
  update public.accounts set pw = extensions.crypt(p_new, extensions.gen_salt('bf')), must_change = false, changed_at = now() where cid = w.cid and sid = w.sid;
  delete from public.sessions where cid = w.cid and sid = w.sid and token <> p_token;
  return true;
end $$;

create or replace function public.stu_logout(p_token uuid) returns void language sql security definer set search_path = public as $$
  delete from public.sessions where token = p_token
$$;

-- 학생에게 보낼 것: 공지·제출함·양식·투표·목록 + 자기 학생 기록 + 자기 제출만
create or replace function public.stu_view(p_token uuid) returns jsonb language plpgsql security definer set search_path = public as $$
declare w public.sessions; s int; d jsonb; me jsonb; subs jsonb; v jsonb; ev jsonb; mc boolean;
begin
  w := public._who(p_token); s := w.sid;
  select must_change into mc from public.accounts where cid = w.cid and sid = s;
  select doc into d from public.cls where id = w.cid;
  if d is null then return jsonb_build_object('empty', true, 'sid', s); end if;
  select e - 'memo' into me from jsonb_array_elements(coalesce(d->'stu', '[]'::jsonb)) e where (e->>'id')::int = s limit 1;
  select coalesce(jsonb_object_agg(k, case when val ? s::text then jsonb_build_object(s::text, val->s::text) else '{}'::jsonb end), '{}'::jsonb)
    into subs from jsonb_each(coalesce(d->'subs', '{}'::jsonb)) as x(k, val);
  v := coalesce(d->'vote', '{}'::jsonb);
  v := (v - 'ballots') || jsonb_build_object('ballots', case when v->'ballots' ? s::text then jsonb_build_object(s::text, v->'ballots'->s::text) else '{}'::jsonb end);
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'sid', i.sid, 'kind', i.kind, 'ref', i.ref, 'payload', i.payload, 'at', i.at) order by i.id), '[]'::jsonb)
    into ev from public.inbox i where i.cid = w.cid and i.sid = s and i.id > coalesce((d->>'appliedId')::bigint, 0);
  return jsonb_build_object('sid', s, 'must_change', mc, 'me', me, 'cls', d->'cls', 'notices', d->'notices', 'tasks', d->'tasks', 'forms', d->'forms',
    'lists', d->'lists', 'vote', v, 'subs', subs,
    'reqs', coalesce((select jsonb_agg(r) from jsonb_array_elements(coalesce(d->'reqs', '[]'::jsonb)) r where (r->>'sid')::int = s), '[]'::jsonb),
    'gNew', case when d->'gNew' ? s::text then jsonb_build_object(s::text, d->'gNew'->s::text) else '{}'::jsonb end,
    'lastImp', d->'lastImp', 'events', ev);
end $$;

create or replace function public.stu_send(p_token uuid, p_kind text, p_ref text, p_payload jsonb) returns bigint language plpgsql security definer set search_path = public as $$
declare w public.sessions; s int; n int; i bigint;
begin
  w := public._who(p_token); s := w.sid;
  if p_kind not in ('sub', 'ballot', 'req', 'info', 'gconf', 'down') then raise exception 'bad_kind'; end if;
  if length(coalesce(p_payload, '{}'::jsonb)::text) > 20000 or length(coalesce(p_ref, '')) > 200 then raise exception 'too_big'; end if;
  select count(*) into n from public.inbox where cid = w.cid and sid = s and at > now() - interval '1 day';
  if n >= 300 then raise exception 'too_many'; end if;
  insert into public.inbox (cid, sid, kind, ref, payload) values (w.cid, s, p_kind, coalesce(p_ref, ''), coalesce(p_payload, '{}'::jsonb)) returning id into i;
  return i;
end $$;

revoke all on function public.claim_teacher(), public.t_classes(), public.t_class_new(jsonb), public.t_class_cur(int), public.t_class_delete(int),
  public.t_save(jsonb, int, int), public.t_set_passwords(jsonb, int), public.t_delete_accounts(int[], int), public.t_accounts(int) from anon, public;
grant execute on function public.claim_teacher(), public.t_classes(), public.t_class_new(jsonb), public.t_class_cur(int), public.t_class_delete(int),
  public.t_save(jsonb, int, int), public.t_set_passwords(jsonb, int), public.t_delete_accounts(int[], int), public.t_accounts(int), public.is_teacher() to authenticated;
grant execute on function public.stu_login(int, text), public.stu_change_pw(uuid, text, text), public.stu_logout(uuid), public.stu_view(uuid), public.stu_send(uuid, text, text, jsonb) to anon, authenticated;

------------------------------------------------------------------ 휴대폰 알림(푸시) — 2026-12-21 추가
-- 공지를 올리면 알림을 켠 학생 휴대폰에 바로 떠요. 보내기는 Edge Function 'push' 가 해요(무료).
-- 알림 열쇠(push_keys)는 선생님 화면이 처음 한 번 자동으로 만들어요. 학생은 공개 열쇠만 받아요.
create table if not exists public.push_keys (id int primary key default 1 check (id = 1), pub text not null, priv text not null, created_at timestamptz default now());
create table if not exists public.push_subs (endpoint text primary key, sid int not null,
  sub jsonb not null, created_at timestamptz default now(), last_at timestamptz default now());
create index if not exists push_subs_sid_idx on public.push_subs (sid);
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'push_subs' and column_name = 'cid') then
    alter table public.push_subs add column cid int not null default 1;
    alter table public.push_subs add constraint push_subs_acc_fkey foreign key (cid, sid) references public.accounts (cid, sid) on delete cascade;
    alter table public.push_subs alter column cid drop default;
  end if;
end $$;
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

-- 올해 학급 학생에게만 보내요. p_sids 를 주면 그 학생들(예: 미제출 학생)의 기기만, 안 주면 모두
drop function if exists public.t_push_get();
create or replace function public.t_push_get(p_sids int[] default null) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  return jsonb_build_object('pub', (select pub from public.push_keys where id = 1), 'priv', (select priv from public.push_keys where id = 1),
    'subs', coalesce((select jsonb_agg(jsonb_build_object('endpoint', endpoint, 'sub', sub)) from public.push_subs where cid = (select id from public.cls where cur) and (p_sids is null or sid = any(p_sids))), '[]'::jsonb));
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
  select case when public.is_teacher() then (select count(distinct sid)::int from public.push_subs where cid = (select id from public.cls where cur)) else 0 end
$$;

create or replace function public.stu_push_sub(p_token uuid, p_sub jsonb) returns boolean language plpgsql security definer set search_path = public as $$
declare w public.sessions; s int; ep text;
begin
  w := public._who(p_token); s := w.sid;
  ep := p_sub->>'endpoint';
  if ep is null or ep !~ '^https://' or length(ep) > 1000 or p_sub->'keys'->>'p256dh' is null or p_sub->'keys'->>'auth' is null
     or length(p_sub::text) > 3000 then raise exception 'bad_sub'; end if;
  insert into public.push_subs (endpoint, cid, sid, sub) values (ep, w.cid, s, jsonb_build_object('endpoint', ep, 'keys', p_sub->'keys'))
    on conflict (endpoint) do update set cid = excluded.cid, sid = excluded.sid, sub = excluded.sub, last_at = now();
  -- 한 학생당 기기 5대까지
  delete from public.push_subs where cid = w.cid and sid = s and endpoint in (select endpoint from public.push_subs where cid = w.cid and sid = s order by last_at desc offset 5);
  return true;
end $$;

create or replace function public.stu_push_unsub(p_token uuid, p_endpoint text) returns boolean language plpgsql security definer set search_path = public as $$
declare w public.sessions;
begin
  w := public._who(p_token);
  delete from public.push_subs where cid = w.cid and sid = w.sid and endpoint = p_endpoint;
  return true;
end $$;

revoke all on function public.t_push_setkeys(text, text), public.t_push_get(int[]), public.t_push_drop(text[]), public.t_push_count() from anon, public;
grant execute on function public.t_push_setkeys(text, text), public.t_push_get(int[]), public.t_push_drop(text[]), public.t_push_count() to authenticated;
grant execute on function public.push_pub(), public.stu_push_sub(uuid, jsonb), public.stu_push_unsub(uuid, text) to anon, authenticated;

------------------------------------------------------------------ 선생님 휴대폰 알림 — 2026-12-24 추가
-- 학생이 내거나 고치면 알림을 켠 선생님 기기에 떠요. 홈페이지를 닫아 두어도 와요.
-- inbox 에 새 줄이 생기면 데이터베이스가 Edge Function 'push' 를 부르고(pg_net, 무료), 그 함수가 휴대폰으로 보내요.
do $$ begin
  create extension if not exists pg_net with schema extensions;
exception when others then raise warning '선생님 휴대폰 알림에 필요한 pg_net 을 켜지 못했어요: %', sqlerrm;
end $$;

create table if not exists public.t_push_subs (endpoint text primary key, uid uuid not null references public.teachers(uid) on delete cascade,
  sub jsonb not null, created_at timestamptz default now(), last_at timestamptz default now());
-- 데이터베이스와 push 함수만 아는 암호(저절로 만들어져요)와 함수 주소
create table if not exists public.push_hook (id int primary key default 1 check (id = 1), url text not null,
  secret text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''));
insert into public.push_hook (id, url) values (1, 'https://xdfijhhpiwwjpsvshtcz.supabase.co/functions/v1/push') on conflict (id) do update set url = excluded.url;
alter table public.t_push_subs enable row level security;
alter table public.push_hook enable row level security;
revoke all on public.t_push_subs, public.push_hook from anon, authenticated;

-- 이미 들어와 있던 것은 '보냄'으로 두고, 새로 들어오는 것부터 보내요
alter table public.inbox add column if not exists pushed boolean not null default true;
alter table public.inbox alter column pushed set default false;

create or replace function public.t_push_sub(p_sub jsonb) returns boolean language plpgsql security definer set search_path = public as $$
declare ep text := p_sub->>'endpoint';
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if ep is null or ep !~ '^https://' or length(ep) > 1000 or p_sub->'keys'->>'p256dh' is null or p_sub->'keys'->>'auth' is null
     or length(p_sub::text) > 3000 then raise exception 'bad_sub'; end if;
  insert into public.t_push_subs (endpoint, uid, sub) values (ep, auth.uid(), jsonb_build_object('endpoint', ep, 'keys', p_sub->'keys'))
    on conflict (endpoint) do update set uid = excluded.uid, sub = excluded.sub, last_at = now();
  delete from public.t_push_subs where endpoint in (select endpoint from public.t_push_subs where uid = auth.uid() order by last_at desc offset 10);
  return true;
end $$;

create or replace function public.t_push_unsub(p_endpoint text) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  delete from public.t_push_subs where endpoint = p_endpoint;
  return true;
end $$;

-- push 함수 부르기. 알림이 안 되더라도 학생의 제출은 꼭 저장되도록 오류는 넘겨요
create or replace function public._push_call(p_test boolean) returns boolean language plpgsql security definer set search_path = public as $$
declare h public.push_hook;
begin
  if not exists (select 1 from public.t_push_subs) then return false; end if;
  select * into h from public.push_hook where id = 1;
  perform net.http_post(url := h.url, body := jsonb_build_object('hook', h.secret, 'test', p_test), timeout_milliseconds := 10000);
  return true;
exception when others then
  raise warning 'push: %', sqlerrm;
  return false;
end $$;

create or replace function public._inbox_push() returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public._push_call(false);
  return null;
end $$;
drop trigger if exists inbox_push on public.inbox;
-- 양식 내려받기와 투표는 한꺼번에 많이 와서 보내지 않아요
create trigger inbox_push after insert on public.inbox for each row when (new.kind not in ('down', 'ballot')) execute function public._inbox_push();

create or replace function public.t_push_test() returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  return public._push_call(true);
end $$;

-- 아래 둘은 push 함수가 암호를 대고 불러요. 아직 안 보낸 것을 한 번만 꺼내 글로 만들어 줘요(이름·제목은 학급 자료에서 가져와요)
create or replace function public.hook_push_get(p_secret text, p_test boolean default false) returns jsonb language plpgsql security definer set search_path = public as $$
declare ids bigint[]; cids bigint[]; lines jsonb := '[]'::jsonb; talk jsonb := '[]'::jsonb;
begin
  if not exists (select 1 from public.push_hook where secret = p_secret) then raise exception 'bad_secret'; end if;
  if not p_test then
    with q as (select id from public.inbox where not pushed and kind not in ('down', 'ballot') and at > now() - interval '1 day' order by id limit 200 for update skip locked),
      u as (update public.inbox i set pushed = true from q where i.id = q.id returning i.id)
      select array_agg(id) into ids from u;
    -- 학생이 보낸 채팅. 선생님이 이미 읽었으면 보내지 않아요
    with q as (select id from public.chat where frm = 's' and not pushed and not seen and at > now() - interval '1 day' order by id limit 200 for update skip locked),
      u as (update public.chat c set pushed = true from q where c.id = q.id returning c.id)
      select array_agg(id) into cids from u;
    if ids is null and cids is null then return jsonb_build_object('lines', lines, 'subs', '[]'::jsonb); end if;
    select coalesce(jsonb_agg(coalesce((select e->>'name' from jsonb_array_elements(k.doc->'stu') e where (e->>'id')::int = c.sid limit 1), c.sid::text)
        || ' 학생 채팅: ' || left(c.body, 100) order by c.id desc), '[]'::jsonb)
      into talk from public.chat c join public.cls k on k.id = c.cid where c.id = any(cids);
    select coalesce(jsonb_agg(left(x.line, 120) order by x.id desc), '[]'::jsonb) into lines from (
      select i.id, coalesce((select e->>'name' from jsonb_array_elements(c.doc->'stu') e where (e->>'id')::int = i.sid limit 1), i.sid::text) || ' 학생이 ' ||
        case i.kind
          when 'sub' then case when i.ref like 'a:%' then case when jsonb_typeof(i.payload->'L') = 'array' and i.payload->'L' <> '[]'::jsonb then '출결을 적었어요: ' else '적은 출결을 지웠어요: ' end || replace(substr(i.ref, 8, 5), '-', '/')
            when exists (select 1 from public.inbox b where b.cid = i.cid and b.sid = i.sid and b.kind = 'sub' and b.ref = i.ref and b.id < i.id) then '답을 고쳤어요' else '제출했어요' end
            || coalesce(': ' || (select t->>'title' from jsonb_array_elements(c.doc->'tasks') t where t->>'id' = i.ref limit 1), '')
          when 'info' then '내 정보를 고쳤어요'
          when 'req' then '상담을 신청했어요'
          when 'gconf' then case when i.payload->>'ok' = 'true' then '성적을 확인했어요' else '성적에 틀린 곳이 있다고 했어요' end
          else '새로 보낸 것이 있어요' end as line
      from public.inbox i join public.cls c on c.id = i.cid where i.id = any(ids)) x;
    lines := talk || lines;
  end if;
  return jsonb_build_object('lines', lines, 'pub', (select pub from public.push_keys where id = 1), 'priv', (select priv from public.push_keys where id = 1),
    'subs', coalesce((select jsonb_agg(jsonb_build_object('endpoint', endpoint, 'sub', sub)) from public.t_push_subs), '[]'::jsonb));
end $$;

create or replace function public.hook_push_drop(p_secret text, p_endpoints text[]) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.push_hook where secret = p_secret) then raise exception 'bad_secret'; end if;
  delete from public.t_push_subs where endpoint = any(p_endpoints);
end $$;

revoke all on function public._push_call(boolean), public._inbox_push() from public, anon, authenticated;
revoke all on function public.t_push_sub(jsonb), public.t_push_unsub(text), public.t_push_test() from anon, public;
grant execute on function public.t_push_sub(jsonb), public.t_push_unsub(text), public.t_push_test() to authenticated;
revoke all on function public.hook_push_get(text, boolean), public.hook_push_drop(text, text[]) from public;
grant execute on function public.hook_push_get(text, boolean), public.hook_push_drop(text, text[]) to anon, authenticated;

------------------------------------------------------------------ 선생님과 학생 1:1 채팅 — 2026-12-26 추가
-- 선생님은 모든 대화를, 학생은 자기 대화만 봐요. 학생 계정이나 학급을 지우면 대화도 함께 지워져요.
create table if not exists public.chat (id bigserial primary key, cid int not null, sid int not null, frm text not null check (frm in ('t', 's')),
  body text not null, at timestamptz not null default now(), seen boolean not null default false, pushed boolean not null default false,
  foreign key (cid, sid) references public.accounts (cid, sid) on delete cascade);
create index if not exists chat_who_idx on public.chat (cid, sid, id);
create index if not exists chat_new_idx on public.chat (cid, sid) where not seen;
-- 학생마다 다른 신호 주소. 신호에는 '새 것이 있어요'만 담고 내용은 담지 않아요
alter table public.accounts add column if not exists chat_key uuid not null default gen_random_uuid();
alter table public.chat enable row level security;
revoke all on public.chat from anon, authenticated;
grant select on public.chat to authenticated;
drop policy if exists chat_t on public.chat;
create policy chat_t on public.chat for select to authenticated using (public.is_teacher());
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'chat') then
    execute 'alter publication supabase_realtime add table public.chat';
  end if;
end $$;

-- 열려 있는 학생 화면에 '새로 읽어 가세요' 신호. 신호가 안 가도 학생 화면이 가끔 스스로 확인해요
create or replace function public._chat_ping(p_cid int, p_sid int) returns void language plpgsql security definer set search_path = public as $$
begin
  perform realtime.send('{}'::jsonb, 'new', 'chat-' || (select chat_key from public.accounts where cid = p_cid and sid = p_sid), false);
exception when others then
  raise warning 'chat: %', sqlerrm;
end $$;

-- 선생님: 학생별 마지막 말과 안 읽은 수
create or replace function public.t_chat_list(p_cid int) returns table (sid int, id bigint, frm text, body text, at timestamptz, n int) language sql stable security definer set search_path = public as $$
  select m.sid, m.id, m.frm, left(m.body, 200), m.at,
    (select count(*)::int from public.chat u where u.cid = p_cid and u.sid = m.sid and u.frm = 's' and not u.seen)
  from (select distinct on (c.sid) c.* from public.chat c where c.cid = p_cid and public.is_teacher() order by c.sid, c.id desc) m
$$;

create or replace function public.t_chat_send(p_cid int, p_sid int, p_body text) returns bigint language plpgsql security definer set search_path = public as $$
declare i bigint; b text := btrim(coalesce(p_body, ''), E' \n\r\t');
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  if not exists (select 1 from public.cls where id = p_cid and cur) then raise exception 'class_closed'; end if;
  if not exists (select 1 from public.accounts where cid = p_cid and sid = p_sid) then raise exception 'no_account'; end if;
  if b = '' or length(b) > 1000 then raise exception 'bad_body'; end if;
  insert into public.chat (cid, sid, frm, body, pushed) values (p_cid, p_sid, 't', b, true) returning id into i;
  perform public._chat_ping(p_cid, p_sid);
  return i;
end $$;

-- 선생님이 p_id 까지 읽었어요
create or replace function public.t_chat_seen(p_cid int, p_sid int, p_id bigint) returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_teacher() then raise exception 'not_teacher'; end if;
  update public.chat set seen = true where cid = p_cid and sid = p_sid and frm = 's' and not seen and id <= p_id;
  get diagnostics n = row_count;
  if n > 0 then perform public._chat_ping(p_cid, p_sid); end if;
  return n;
end $$;

-- 학생: 자기 대화 60개씩. p_before 를 주면 그보다 앞의 것
create or replace function public.stu_chat(p_token uuid, p_before bigint default null) returns jsonb language plpgsql security definer set search_path = public as $$
declare w public.sessions;
begin
  w := public._who(p_token);
  return jsonb_build_object(
    'msgs', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'frm', m.frm, 'body', m.body, 'at', m.at, 'seen', m.seen) order by m.id) from
      (select * from public.chat where cid = w.cid and sid = w.sid and (p_before is null or id < p_before) order by id desc limit 60) m), '[]'::jsonb),
    'n', (select count(*) from public.chat where cid = w.cid and sid = w.sid and frm = 't' and not seen),
    'key', (select chat_key from public.accounts where cid = w.cid and sid = w.sid));
end $$;

create or replace function public.stu_chat_seen(p_token uuid, p_id bigint) returns int language plpgsql security definer set search_path = public as $$
declare w public.sessions; n int;
begin
  w := public._who(p_token);
  update public.chat set seen = true where cid = w.cid and sid = w.sid and frm = 't' and not seen and id <= p_id;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.stu_chat_send(p_token uuid, p_body text) returns bigint language plpgsql security definer set search_path = public as $$
declare w public.sessions; i bigint; b text := btrim(coalesce(p_body, ''), E' \n\r\t');
begin
  w := public._who(p_token);
  if b = '' or length(b) > 1000 then raise exception 'bad_body'; end if;
  -- 장난으로 쏟아 내지 못하게: 1분에 30개, 하루 500개까지
  if (select count(*) from public.chat where cid = w.cid and sid = w.sid and frm = 's' and at > now() - interval '1 minute') >= 30
     or (select count(*) from public.chat where cid = w.cid and sid = w.sid and frm = 's' and at > now() - interval '1 day') >= 500 then raise exception 'too_many'; end if;
  insert into public.chat (cid, sid, frm, body) values (w.cid, w.sid, 's', b) returning id into i;
  perform public._push_call(false);
  return i;
end $$;

revoke all on function public._chat_ping(int, int) from public, anon, authenticated;
revoke all on function public.t_chat_list(int), public.t_chat_send(int, int, text), public.t_chat_seen(int, int, bigint) from anon, public;
grant execute on function public.t_chat_list(int), public.t_chat_send(int, int, text), public.t_chat_seen(int, int, bigint) to authenticated;
grant execute on function public.stu_chat(uuid, bigint), public.stu_chat_seen(uuid, bigint), public.stu_chat_send(uuid, text) to anon, authenticated;
