-- ============================================================
-- 깡통광장 3D — 이웃 방문 · 방명록 · 하트(소셜) 스키마
-- Supabase Dashboard > SQL Editor 에 **전체를 그대로** 붙여넣고 Run 하세요.
-- 실행 순서: (1) supabase-realtime-rls.sql  →  (2) supabase-points-schema.sql  →  (3) 이 파일
-- 이 파일은 여러 번 실행해도 안전합니다(idempotent).
-- ============================================================
--
-- ▶ 설계 요약
--   1) 방문(visits)·방명록(guestbook)·하트(house_hearts)는 profiles.data jsonb(본인만 쓰기)에
--      넣지 않고 별도 테이블로 둔다. → 다른 사람이 내 집에 기록을 남길 수 있고,
--      profiles 행(잔액·계정 정보)은 하나도 열지 않는다.
--   2) 클라이언트는 테이블을 직접 읽지/쓰지 않는다(anon·authenticated 모두 테이블 권한 회수).
--      모든 접근은 아래 SECURITY DEFINER RPC 로만 하며, RPC가 돌려주는 값에는
--      이메일·auth uid·실명·방문자 계정 id 를 넣지 않는다(닉네임/내용/개수만).
--   3) 하루 상한: 방문 보상(5P)은 supabase-points-schema.sql 의 reward_rules 에
--      reason='visit' (5P, daily_limit=6 → 하루 최대 30P) 규칙으로 넣는다.
--      클라이언트는 같은 상대를 하루 두 번 방문하면 다시 보상하지 않으며,
--      서버는 claim_reward('visit') 의 daily_limit=6 으로 하루 최대 30P 를 강제한다.
--   4) 재화(P)는 supabase-points-schema.sql 의 서버 권위 구조(claim_reward + points_ledger)를
--      그대로 따르며, 이 파일은 P를 직접 조작하는 RPC를 만들지 않는다.
--      ※ supabase-points-schema.sql 이 먼저 적용돼 있어야 한다(reward_rules/profiles 사용).
--   5) 서버가 아직 없거나 로그인 전이면 게임은 로컬스토리지 폴백으로 동일하게 동작한다.
-- ============================================================

-- ============================================================
-- 1) 테이블
-- ============================================================

-- 1-1) 방문 기록: 방문자 1명이 같은 집에 하루 한 번(중복 upsert)
create table if not exists public.visits (
  id bigserial primary key,
  host_id uuid not null references auth.users(id) on delete cascade,
  visitor_id uuid not null references auth.users(id) on delete cascade,
  visitor_nick text not null default '플레이어',
  venue text not null default 'home' check (venue in ('home', 'plaza')),
  visit_day date not null default ((now() at time zone 'Asia/Seoul')::date),
  message text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (host_id, visitor_id, visit_day)          -- 같은 상대 반복 방문은 하루 1회만 인정
);
create index if not exists visits_host_created_idx on public.visits (host_id, created_at desc);
create index if not exists visits_visitor_day_idx on public.visits (visitor_id, visit_day);
create index if not exists visits_visit_day_idx on public.visits (visit_day);

-- 1-2) 방명록: 한 줄 메시지
create table if not exists public.guestbook (
  id bigserial primary key,
  host_id uuid not null references auth.users(id) on delete cascade,
  author_id uuid references auth.users(id) on delete set null,
  author_nick text not null default '플레이어',
  body text not null check (char_length(btrim(body)) between 1 and 60),
  created_at timestamptz not null default now()
);
create index if not exists guestbook_host_created_idx on public.guestbook (host_id, created_at desc);

-- 1-3) 집 하트: 한 사람이 한 집에 하트 1개(반복 눌러도 안 늘어남)
create table if not exists public.house_hearts (
  host_id uuid not null references auth.users(id) on delete cascade,
  liker_id uuid not null references auth.users(id) on delete cascade,
  liker_nick text not null default '플레이어',
  created_at timestamptz not null default now(),
  primary key (host_id, liker_id)
);
create index if not exists house_hearts_host_idx on public.house_hearts (host_id);

-- 직접 접근 전면 차단(RPC 전용). anon·authenticated 모두 회수.
alter table public.visits enable row level security;
alter table public.guestbook enable row level security;
alter table public.house_hearts enable row level security;
revoke all on table public.visits from anon;
revoke all on table public.visits from authenticated;
revoke all on table public.guestbook from anon;
revoke all on table public.guestbook from authenticated;
revoke all on table public.house_hearts from anon;
revoke all on table public.house_hearts from authenticated;
revoke all on sequence public.visits_id_seq from anon;
revoke all on sequence public.visits_id_seq from authenticated;
revoke all on sequence public.guestbook_id_seq from anon;
revoke all on sequence public.guestbook_id_seq from authenticated;


-- ============================================================
-- 1-4) 방문 보상 규칙 — 포인트 스키마의 claim_reward('visit') 용
--      · 5P 고정, 하루 6회(= 30P) 상한, 쿨다운 없음
-- ============================================================
insert into public.reward_rules (reason, title, min_amount, max_amount, choices, cooldown_sec, daily_limit, total_limit, max_balance_lt, active)
values ('visit', '이웃 집 방문', 5, 5, null, 0, 6, null, null, true)
on conflict (reason) do update set
  title = excluded.title, min_amount = excluded.min_amount, max_amount = excluded.max_amount,
  choices = excluded.choices, cooldown_sec = excluded.cooldown_sec, daily_limit = excluded.daily_limit,
  total_limit = excluded.total_limit, max_balance_lt = excluded.max_balance_lt, active = true;


-- ============================================================
-- 2) 내부 헬퍼 — 공개용 프로필(닉네임·꾸민 모습만! 이메일/uid/실명/잔액 제외)
--    ※ auth uid 는 RPC 호출 대상 지정용으로만 기계적으로 쓰이고 UI에는 표시하지 않는다.
-- ============================================================
create or replace function public.kt_public_home_json(p public.profiles)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'uid', p.id,
    'nickname', left(coalesce(nullif(btrim(p.nickname), ''), '플레이어'), 20),
    'kind', coalesce(p.kind, 'starter'),
    'eq', coalesce(p.eq, ''),
    'guild', coalesce(p.guild, ''),
    'likes', coalesce(p.likes, 0),
    'room', coalesce(p.data -> 'room', '{}'::jsonb),          -- 벽지·바닥·배치 가구만
    'home', coalesce(p.data -> 'home', '0'::jsonb),
    'ownedLots', coalesce(p.data -> 'ownedLots', p.data -> 'own', '[]'::jsonb),
    'hearts', (select count(*) from public.house_hearts h where h.host_id = p.id),
    'updated_at', p.updated_at
  )
$$;
revoke all on function public.kt_public_home_json(public.profiles) from public;
revoke all on function public.kt_public_home_json(public.profiles) from anon;
revoke all on function public.kt_public_home_json(public.profiles) from authenticated;


-- ============================================================
-- 3) RPC ① list_public_homes — 구경할 이웃 집 목록 (공개 정보만)
-- ============================================================
create or replace function public.list_public_homes(p_limit integer default 24)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_limit integer := greatest(1, least(coalesce(p_limit, 24), 50));
  v_out jsonb;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select coalesce(jsonb_agg(s.j order by (s.j ->> 'hearts')::int desc, (s.j ->> 'updated_at') desc nulls last), '[]'::jsonb)
    into v_out
  from (
    select public.kt_public_home_json(p) as j
      from public.profiles p
     where p.id <> v_uid
       and coalesce(btrim(p.nickname), '') <> ''
     order by p.updated_at desc
     limit v_limit
  ) s;

  return v_out;
end;
$$;
revoke all on function public.list_public_homes(integer) from public;
revoke all on function public.list_public_homes(integer) from anon;
grant execute on function public.list_public_homes(integer) to authenticated;


-- ============================================================
-- 4) RPC ② get_public_home — 한 이웃 집 공개 정보 + 최근 방명록(공개 메시지)
-- ============================================================
create or replace function public.get_public_home(p_host uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_row public.profiles%rowtype;
  v_gb jsonb;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select * into v_row from public.profiles where id = p_host;
  if not found then
    raise exception 'host_not_found';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', g.id,
           'author_nick', left(coalesce(nullif(btrim(g.author_nick), ''), '이웃'), 20),
           'body', g.body,
           'created_at', g.created_at
         ) order by g.created_at desc), '[]'::jsonb)
    into v_gb
  from (
    select * from public.guestbook
     where host_id = p_host
     order by created_at desc
     limit 10
  ) g;

  return public.kt_public_home_json(v_row) || jsonb_build_object('guestbook', v_gb);
end;
$$;
revoke all on function public.get_public_home(uuid) from public;
revoke all on function public.get_public_home(uuid) from anon;
grant execute on function public.get_public_home(uuid) to authenticated;


-- ============================================================
-- 5) RPC ③ record_visit — 방문 기록(같은 상대·같은 날 1행으로 upsert)
--    ※ P 보상은 하지 않는다. 보상은 클라이언트가 방문 직후 claim_reward('visit')로 받는다.
--    반환: { ok, new_today, host_nick }
-- ============================================================
create or replace function public.record_visit(
  p_host uuid,
  p_venue text default 'home',
  p_message text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_venue text := case when p_venue = 'plaza' then 'plaza' else 'home' end;
  v_day date := (now() at time zone 'Asia/Seoul')::date;
  v_nick text;
  v_host_nick text;
  v_existed boolean;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;
  if p_host is null or p_host = v_uid then
    raise exception 'invalid_host';
  end if;

  select left(coalesce(nullif(btrim(nickname), ''), '플레이어'), 20)
    into v_nick from public.profiles where id = v_uid;
  if v_nick is null then
    raise exception 'profile_not_found';
  end if;

  select left(coalesce(nullif(btrim(nickname), ''), '플레이어'), 20)
    into v_host_nick from public.profiles where id = p_host;
  if v_host_nick is null then
    raise exception 'host_not_found';
  end if;

  select exists(
    select 1 from public.visits
     where host_id = p_host and visitor_id = v_uid and visit_day = v_day
  ) into v_existed;

  insert into public.visits (host_id, visitor_id, visitor_nick, venue, visit_day, message, updated_at)
  values (p_host, v_uid, v_nick, v_venue, v_day, left(nullif(btrim(coalesce(p_message, '')), ''), 60), now())
  on conflict (host_id, visitor_id, visit_day) do update
    set visitor_nick = excluded.visitor_nick,
        venue = excluded.venue,
        message = coalesce(excluded.message, public.visits.message),
        updated_at = now();

  return jsonb_build_object('ok', true, 'new_today', (not v_existed), 'host_nick', v_host_nick);
end;
$$;
revoke all on function public.record_visit(uuid, text, text) from public;
revoke all on function public.record_visit(uuid, text, text) from anon;
grant execute on function public.record_visit(uuid, text, text) to authenticated;
drop function if exists public.record_visit(uuid, text, text, boolean);


-- ============================================================
-- 6) RPC ④ leave_guestbook — 한 줄 방명록 남기기
--    최소 필터: 길이(1~60), 도배 방지(같은 집에 하루 5개까지).
--    금칙어/신고 처리는 후속 서버 작업(클라이언트에서 1차 금칙어 필터 적용).
-- ============================================================
create or replace function public.leave_guestbook(p_host uuid, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_body text := left(btrim(coalesce(p_body, '')), 60);
  v_day date := (now() at time zone 'Asia/Seoul')::date;
  v_nick text;
  v_row public.guestbook%rowtype;
  v_cnt integer;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;
  if p_host is null or p_host = v_uid then
    raise exception 'invalid_host';
  end if;
  if char_length(v_body) = 0 then
    raise exception 'empty_message';
  end if;
  if not exists (select 1 from public.profiles where id = p_host) then
    raise exception 'host_not_found';
  end if;

  select left(coalesce(nullif(btrim(nickname), ''), '플레이어'), 20)
    into v_nick from public.profiles where id = v_uid;
  if v_nick is null then
    raise exception 'profile_not_found';
  end if;

  select count(*) into v_cnt
    from public.guestbook
   where author_id = v_uid and host_id = p_host
     and (created_at at time zone 'Asia/Seoul')::date = v_day;
  if v_cnt >= 5 then
    raise exception 'guestbook_daily_limit';
  end if;

  insert into public.guestbook(host_id, author_id, author_nick, body)
  values (p_host, v_uid, v_nick, v_body)
  returning * into v_row;

  return jsonb_build_object(
    'id', v_row.id, 'author_nick', v_row.author_nick,
    'body', v_row.body, 'created_at', v_row.created_at
  );
end;
$$;
revoke all on function public.leave_guestbook(uuid, text) from public;
revoke all on function public.leave_guestbook(uuid, text) from anon;
grant execute on function public.leave_guestbook(uuid, text) to authenticated;


-- ============================================================
-- 7) RPC ⑤ give_house_heart — 남의 집에 하트 1개 (사람당 집당 1회)
--    반환: { ok, hearts, new_heart }
-- ============================================================
create or replace function public.give_house_heart(p_host uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_nick text;
  v_existed boolean;
  v_cnt integer;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;
  if p_host is null or p_host = v_uid then
    raise exception 'invalid_host';
  end if;
  if not exists (select 1 from public.profiles where id = p_host) then
    raise exception 'host_not_found';
  end if;

  select left(coalesce(nullif(btrim(nickname), ''), '플레이어'), 20)
    into v_nick from public.profiles where id = v_uid;
  if v_nick is null then
    raise exception 'profile_not_found';
  end if;

  select exists(select 1 from public.house_hearts where host_id = p_host and liker_id = v_uid)
    into v_existed;

  insert into public.house_hearts(host_id, liker_id, liker_nick)
  values (p_host, v_uid, v_nick)
  on conflict (host_id, liker_id) do update
    set liker_nick = excluded.liker_nick;

  select count(*)::int into v_cnt from public.house_hearts where host_id = p_host;

  return jsonb_build_object('ok', true, 'hearts', v_cnt, 'new_heart', (not v_existed));
end;
$$;
revoke all on function public.give_house_heart(uuid) from public;
revoke all on function public.give_house_heart(uuid) from anon;
grant execute on function public.give_house_heart(uuid) to authenticated;


-- ============================================================
-- 8) RPC ⑥ my_social_inbox — 내 집에 다녀간 이웃·받은 방명록·받은 하트
--    ※ 방문자/작성자/하트 누른 사람의 auth uid 는 반환하지 않는다(닉네임만).
-- ============================================================
create or replace function public.my_social_inbox(p_limit integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_limit integer := greatest(1, least(coalesce(p_limit, 30), 100));
  v_visits jsonb;
  v_gb jsonb;
  v_hearts integer;
  v_hearts_by jsonb;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', v.id,
           'by', v.visitor_nick,
           'venue', v.venue,
           'day', v.visit_day,
           'message', v.message,
           'at', v.created_at
         ) order by v.created_at desc), '[]'::jsonb)
    into v_visits
  from (
    select * from public.visits
     where host_id = v_uid
     order by created_at desc
     limit v_limit
  ) v;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', g.id,
           'by', g.author_nick,
           'text', g.body,
           'at', g.created_at
         ) order by g.created_at desc), '[]'::jsonb)
    into v_gb
  from (
    select * from public.guestbook
     where host_id = v_uid
     order by created_at desc
     limit v_limit
  ) g;

  select count(*)::int into v_hearts from public.house_hearts where host_id = v_uid;

  select coalesce(jsonb_agg(jsonb_build_object('by', h.liker_nick, 'at', h.created_at) order by h.created_at desc), '[]'::jsonb)
    into v_hearts_by
  from (
    select * from public.house_hearts
     where host_id = v_uid
     order by created_at desc
     limit 10
  ) h;

  return jsonb_build_object(
    'visits', v_visits,
    'guestbook', v_gb,
    'hearts', v_hearts,
    'hearts_by', v_hearts_by
  );
end;
$$;
revoke all on function public.my_social_inbox(integer) from public;
revoke all on function public.my_social_inbox(integer) from anon;
grant execute on function public.my_social_inbox(integer) to authenticated;


-- ============================================================
-- 9) RPC ⑦ social_weekly_ranking — 이번 주(월요일 시작, KST) 방문왕 / 인기 집
-- ============================================================
create or replace function public.social_weekly_ranking()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_week_start date := date_trunc('week', now() at time zone 'Asia/Seoul')::date;
  v_top_visitors jsonb;
  v_top_homes jsonb;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('nickname', nickname, 'count', cnt, 'me', is_me) order by cnt desc, nickname), '[]'::jsonb)
    into v_top_visitors
  from (
    select coalesce(nullif(btrim(p.nickname), ''), '플레이어') as nickname,
           count(*)::int as cnt,
           bool_or(v.visitor_id = v_uid) as is_me
      from public.visits v
      left join public.profiles p on p.id = v.visitor_id
     where v.visit_day >= v_week_start
     group by 1
     order by cnt desc, nickname
     limit 10
  ) a;

  select coalesce(jsonb_agg(jsonb_build_object('nickname', nickname, 'hearts', cnt, 'me', is_me) order by cnt desc, nickname), '[]'::jsonb)
    into v_top_homes
  from (
    select coalesce(nullif(btrim(p.nickname), ''), '플레이어') as nickname,
           count(*)::int as cnt,
           bool_or(h.host_id = v_uid) as is_me
      from public.house_hearts h
      left join public.profiles p on p.id = h.host_id
     where (h.created_at at time zone 'Asia/Seoul')::date >= v_week_start
     group by 1
     order by cnt desc, nickname
     limit 10
  ) b;

  return jsonb_build_object(
    'week_start', v_week_start,
    'top_visitors', v_top_visitors,
    'top_homes', v_top_homes
  );
end;
$$;
revoke all on function public.social_weekly_ranking() from public;
revoke all on function public.social_weekly_ranking() from anon;
grant execute on function public.social_weekly_ranking() to authenticated;


-- ============================================================
-- 10) 확인용(선택) — 주석을 풀고 실행해 눈으로 확인
-- ============================================================
-- select proname, prosecdef, proacl from pg_proc
--  where proname in ('list_public_homes','get_public_home','record_visit',
--                    'leave_guestbook','give_house_heart','my_social_inbox','social_weekly_ranking');
-- select tablename, rowsecurity from pg_tables where schemaname='public' and tablename in ('visits','guestbook','house_hearts');
--
-- ※ profiles.data 에는 벽지/바닥/가구 배치(S.room)와 ownedLots/home/kind/eq 가 들어 있어야
--   남의 집 구경 화면에 인테리어·부동산·캐릭터가 보입니다(supabase-points-schema.sql 의 data jsonb).
-- ※ 서버 금칙어·신고·차단은 후속 작업입니다. 이 파일은 길이/도배/중복 방문 최소 방지만 합니다.
