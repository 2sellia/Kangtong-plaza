-- ============================================================
-- 깡통광장 3D · 광고 보상(보상형 광고) 서버 보상표 · SQL 초안 (2026-12-21)
-- 파일: supabase-ads-schema.sql
-- 실행 위치: Supabase Dashboard → SQL Editor
-- 실행 순서: ① supabase-realtime-rls.sql → ② supabase-points-schema.sql → ③ supabase-social-schema.sql → ④ (이 파일)
--   · 이 파일은 ② points-schema 가 만든 public.reward_rules · public.claim_state · public.profiles(tickets, tickets_date)
--     · public.points_ledger · public.claim_reward(p_reason) 를 그대로 이어받아 확장한다.
--   · ② points-schema 를 나중에 다시 실행하면 claim_reward 가 '포인트 전용' 구버전으로 덮어써지므로
--     그 뒤에 이 파일을 한 번 더 실행할 것.
--   · 여러 번 실행해도 안전(idempotent)하도록 작성했다.
--
-- 무엇을 바꾸나
--   1) reward_rules 에 두 컬럼 추가: reward_kind ('points' | 'ticket'), ticket_amount (지급 티켓 수)
--   2) 보상 규칙 두 줄 추가:
--        · ad_ticket — "오늘 티켓을 다 쓴 뒤 광고 보고 티켓 +1"   (하루 3회)
--        · ad_retry  — "대결 패배 후 광고 보고 한 번 더"          (하루 3회, 재도전용 티켓 +1)
--   3) claim_reward(p_reason) 를 확장: reward_kind='ticket' 이면 P 대신 profiles.tickets 를 +1 한다.
--      클라이언트는 지금처럼 claim_reward 를 부른다(예: rpc('claim_reward', { p_reason: 'ad_ticket' })).
--
-- 보안 모델 (클라이언트가 "광고 봤다"고 보내는 값을 믿지 않는다)
--   · 이 파일의 어떤 함수도 클라이언트가 보낸 금액·"시청함" 플래그를 받지 않는다.
--     받는 값은 p_reason(정해진 두 문자열) 뿐이고, 금액·1일 상한·티켓 상한은 전부 서버가 정한다.
--   · 1인 1일 상한(ad_ticket 3회 + ad_retry 3회 = 최대 +6장/일, 보유 티켓 8장 상한)은
--     claim_state 행을 profiles 행과 같은 트랜잭션 안에서 잠가(for update) 동시 요청에도 정확하다.
--   · P 적립 1일 상한(3000P)과는 분리되어 있어 티켓 보상이 포인트 상한을 먹지 않는다.
--   · 웹(AdSense H5 Games Ads)은 광고 시청 완료를 서버가 전자 서명으로 확인하는 콜백(SSV)이 없다.
--     그래서 웹에서는 "광고를 봤다"는 사실 자체는 클라이언트 콜백(adViewed)에 의존한다.
--     서버가 보장하는 것은 ① 상한(하루 6장, 보유 8장) ② 재요청 방지 ③ 감사 기록이다.
--     즉, 클라이언트를 조작해도 얻을 수 있는 최대치는 '하루 3+3장의 무료 티켓'이고,
--     티켓은 현금·P 환전이 불가능하도록 설계되어 있어 금전적 피해 반경이 0에 가깝다.
--   · 더 강한 서버 검증이 필요해지면 맨 아래 "부록 A (선택)" 구조를 켠다.
--     (AdMob SSV 웹훅 또는 자체 서버 검증을 쓸 때: 1회용 nonce + 검증 영수증 테이블)
-- ============================================================


-- ============================================================
-- 1) reward_rules 확장 — 보상 종류(포인트/티켓)
-- ============================================================
grant usage on schema public to authenticated;
alter table public.reward_rules add column if not exists reward_kind text not null default 'points';
alter table public.reward_rules add column if not exists ticket_amount integer not null default 0;

do $$
begin
  if not exists (
    select 1 from pg_constraint where conname = 'reward_rules_reward_kind_check'
  ) then
    alter table public.reward_rules
      add constraint reward_rules_reward_kind_check check (reward_kind in ('points', 'ticket'));
  end if;
end $$;


-- ============================================================
-- 2) 광고 보상 규칙 2줄 — 하루 3회씩, 지급은 티켓 1장, P는 0
-- ============================================================
insert into public.reward_rules
  (reason, title, min_amount, max_amount, choices, cooldown_sec, daily_limit, total_limit, max_balance_lt, reward_kind, ticket_amount)
values
  ('ad_ticket', '보상형 광고: 티켓 +1',    0, 0, null, 0, 3, null, null, 'ticket', 1),
  ('ad_retry',  '보상형 광고: 대결 한 번 더', 0, 0, null, 0, 3, null, null, 'ticket', 1)
on conflict (reason) do update set
  title = excluded.title, min_amount = excluded.min_amount, max_amount = excluded.max_amount,
  choices = excluded.choices, cooldown_sec = excluded.cooldown_sec, daily_limit = excluded.daily_limit,
  total_limit = excluded.total_limit, max_balance_lt = excluded.max_balance_lt,
  reward_kind = excluded.reward_kind, ticket_amount = excluded.ticket_amount, active = true;

-- 참고: 기존의 ('ad', '보상형 광고 구호금', 50P …) 규칙은 그대로 둔다(구호금 50P 버튼이 계속 사용).


-- ============================================================
-- 2-b) ad_reward_log — 광고 보상 지급 원장 (통계·이상 탐지용)
--      · claim_reward 가 실제로 지급한 광고 보상만 1줄씩 쌓인다. 클라이언트는 INSERT 불가.
--      · 본인 행만 SELECT 가능.
-- ============================================================
create table if not exists public.ad_reward_log (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  reason text not null check (reason in ('ad_ticket', 'ad_retry')),
  tickets_after integer not null,
  created_at timestamptz not null default now()
);
create index if not exists ad_reward_log_user_created_idx on public.ad_reward_log (user_id, created_at desc);
alter table public.ad_reward_log enable row level security;
drop policy if exists "ad_reward_log select own" on public.ad_reward_log;
create policy "ad_reward_log select own" on public.ad_reward_log
  for select to authenticated using ((select auth.uid()) = user_id);
revoke all on table public.ad_reward_log from anon;
revoke all on table public.ad_reward_log from authenticated;
grant select on table public.ad_reward_log to authenticated;


-- ============================================================
-- 3) claim_reward(p_reason) 확장 — reward_kind='ticket' 이면 티켓 지급
--    반환: { awarded, pts, reason, count_today, daily_earned, daily_cap,
--            reward_kind, ticket_amount, tickets, ticket_cap }
--    · 포인트 보상 동작은 기존과 100% 동일(금액·쿨다운·1일/누적 한도·3000P 상한).
--    · 티켓 보상은 P를 적립하지 않고 profiles.tickets 를 +1 (기본 5장 + 광고 3장 = 8장 상한).
-- ============================================================
create or replace function public.claim_reward(p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_daily_cap constant bigint := 3000;      -- 모든 적립 합계 1일 상한 (P)
  v_daily_tickets constant integer := 5;    -- 매일 무료 지급 티켓 (bet_play 와 같은 값)
  v_ticket_cap constant integer := 8;       -- 5장 + 광고 최대 3장
  v_rule public.reward_rules%rowtype;
  v_row public.profiles%rowtype;
  v_state public.claim_state%rowtype;
  v_pts bigint;
  v_daily bigint;
  v_count integer;
  v_total integer;
  v_award bigint := 0;
  v_roll bigint;
  v_rem bigint;
  v_is_ticket boolean := false;
  v_ticket_award integer := 0;
  v_tickets integer;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select * into v_rule from public.reward_rules where reason = p_reason and active = true;
  if not found then
    raise exception 'unknown_reward';
  end if;

  v_is_ticket := (coalesce(v_rule.reward_kind, 'points') = 'ticket');
  v_ticket_award := case when v_is_ticket then greatest(0, coalesce(v_rule.ticket_amount, 0)) else 0 end;

  select * into v_row from public.profiles where id = v_uid for update;
  if not found then
    raise exception 'profile_not_found';
  end if;

  v_daily := case when v_row.earned_date < current_date then 0 else v_row.daily_earned end;

  if v_rule.max_balance_lt is not null and v_row.pts >= v_rule.max_balance_lt then
    raise exception 'balance_too_high' using detail = v_row.pts::text;
  end if;

  select * into v_state from public.claim_state where user_id = v_uid and reason = p_reason for update;
  if found then
    if v_state.last_at is not null and v_rule.cooldown_sec > 0
       and now() < v_state.last_at + make_interval(secs => v_rule.cooldown_sec) then
      raise exception 'cooldown' using detail = v_row.pts::text;
    end if;
    v_count := case when v_state.last_day = current_date then v_state.count_today else 0 end;
    v_total := v_state.total_count;
  else
    v_count := 0;
    v_total := 0;
  end if;

  if v_count >= v_rule.daily_limit then
    raise exception 'daily_limit' using detail = v_row.pts::text;
  end if;
  if v_rule.total_limit is not null and v_total >= v_rule.total_limit then
    raise exception 'total_limit' using detail = v_row.pts::text;
  end if;

  if v_is_ticket then
    -- === 광고 보상: 티켓 지급 (P 적립·일일 P 상한과 무관) ===
    v_tickets := case when v_row.tickets_date < current_date then v_daily_tickets else v_row.tickets end;
    if v_tickets >= v_ticket_cap then
      raise exception 'ticket_cap' using detail = v_row.pts::text;
    end if;
    v_tickets := least(v_ticket_cap, v_tickets + v_ticket_award);

    update public.profiles
       set tickets = v_tickets,
           tickets_date = current_date,
           updated_at = now()
     where id = v_uid
     returning pts into v_pts;

    insert into public.ad_reward_log(user_id, reason, tickets_after)
    values (v_uid, p_reason, v_tickets);
  else
    -- === 포인트 보상 (기존 로직 그대로) ===
    if v_rule.amount_series is not null and jsonb_array_length(v_rule.amount_series) > 0 then
      v_roll := (v_total % jsonb_array_length(v_rule.amount_series))::int;
      v_award := (v_rule.amount_series ->> v_roll)::bigint;
    elsif v_rule.choices is not null and jsonb_array_length(v_rule.choices) > 0 then
      v_roll := floor(random() * jsonb_array_length(v_rule.choices))::int;
      v_award := (v_rule.choices ->> v_roll)::bigint;
    elsif v_rule.max_amount >= v_rule.min_amount then
      v_award := v_rule.min_amount + floor(random() * (v_rule.max_amount - v_rule.min_amount + 1))::bigint;
    end if;

    v_rem := greatest(0::bigint, v_daily_cap - v_daily);
    v_award := least(greatest(v_award, 0::bigint), v_rem);

    update public.profiles
       set pts = pts + v_award,
           daily_earned = v_daily + v_award,
           earned_date = current_date,
           updated_at = now()
     where id = v_uid
     returning pts into v_pts;
  end if;

  insert into public.claim_state(user_id, reason, last_at, last_day, count_today, total_count)
  values (v_uid, p_reason, now(), current_date, v_count + 1, v_total + 1)
  on conflict (user_id, reason) do update
    set last_at = now(), last_day = current_date,
        count_today = v_count + 1, total_count = v_total + 1;

  if v_award > 0 then
    insert into public.points_ledger(user_id, delta, reason, balance_after)
    values (v_uid, v_award, left('claim:' || p_reason, 64), v_pts);
  elsif v_is_ticket then
    -- P 변동은 0이지만 감사 흔적은 남긴다 (누가 언제 어떤 광고 보상으로 티켓을 받았는지)
    insert into public.points_ledger(user_id, delta, reason, balance_after)
    values (v_uid, 0, left('claim:' || p_reason, 64), v_pts);
  end if;

  return jsonb_build_object(
    'awarded', v_award, 'pts', v_pts, 'reason', p_reason,
    'count_today', v_count + 1, 'daily_earned', v_daily + v_award, 'daily_cap', v_daily_cap,
    'reward_kind', case when v_is_ticket then 'ticket' else 'points' end,
    'ticket_amount', v_ticket_award,
    'tickets', case when v_is_ticket then v_tickets
                    else case when v_row.tickets_date < current_date then v_daily_tickets else v_row.tickets end end,
    'ticket_cap', v_ticket_cap
  );
end;
$$;

revoke all on function public.claim_reward(text) from public;
revoke all on function public.claim_reward(text) from anon;
grant execute on function public.claim_reward(text) to authenticated;


-- ============================================================
-- 4) (선택) 이상 사용 조회
--    select reason, count(*) from public.ad_reward_log where created_at >= current_date group by reason;
-- ============================================================


-- ============================================================
-- 부록 A (선택 · 지금은 주석) — "정말 봤는지" 서버 검증을 강화하는 구조
--   웹 AdSense H5 Games Ads 는 시청 완료를 서버 서명으로 보내주지 않는다(SSV 없음).
--   네이티브 앱(AdMob 보상형)으로 나가면 AdMob SSV 웹훅이 서버로 서명된 콜백을 보내준다.
--   그때 아래 2단계를 켜면 "클라이언트 콜백"이 아니라 "서버가 받은 영수증"으로만 지급한다.
--
--   A-1) 1회용 nonce: 광고를 틀기 직전 서버가 nonce 를 발급한다.
--        create table if not exists public.ad_nonce (
--          nonce text primary key,
--          user_id uuid not null references auth.users(id) on delete cascade,
--          reason text not null,
--          used boolean not null default false,
--          expires_at timestamptz not null default now() + interval '3 minutes'
--        );
--        create or replace function public.ad_begin(p_reason text) returns text ... -- nonce 발급 (보상 상한 미리 확인)
--   A-2) 지급 시 nonce 필수화: claim_reward 대신 claim_ad_verified(p_reason, p_nonce) 가
--        · ad_nonce 가 유효·미사용·만료 전인지 확인하고 used=true 로 잠근 뒤
--        · (AdMob 이면) ad_verified 테이블에 SSV 웹훅이 남긴 transaction_id 가 있는지 확인한 뒤
--        · 위 3)의 티켓 지급 로직(profiles.tickets +1, ad_reward_log 기록)을 그대로 실행한다.
--        · 실패 시 nonce 는 소모되지 않는다.
-- ============================================================


-- ============================================================
-- 5) 실행 후 확인 쿼리 (주석 풀고 눈으로 확인)
-- ============================================================
-- select reason, title, reward_kind, ticket_amount, daily_limit, cooldown_sec, active
--   from public.reward_rules where reason in ('ad_ticket','ad_retry','ad') order by reason;
-- select proname, prosecdef, proacl from pg_proc where proname in ('claim_reward','bet_play','buy_item');
-- ※ claim_reward 는 security definer(true) 이고, authenticated 만 execute 가능해야 한다.
-- ※ anon 키로 rpc('claim_reward', {p_reason:'ad_ticket'}) 를 부르면 401/거부 나는 것이 정상.
