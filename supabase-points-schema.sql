-- ============================================================
-- 깡통광장 3D (Kangtong Plaza) — 서버 권위 재화(P) · 티켓 대결 · 포인트 원장 스키마 v2
-- Supabase Dashboard > SQL Editor 에 **전체를 그대로** 붙여넣고 Run 하세요!
-- 실행 순서: (1) supabase-realtime-rls.sql  →  (2) 이 파일(supabase-points-schema.sql)
-- 이 파일은 여러 번 실행해도 안전합니다(idempotent).
-- ============================================================
--
-- ▶ 설계 원칙
--   1) P(pts)는 서버가 진실이다. 클라이언트가 보낸 "증액" 요청은 받지 않는다.
--      - 임의 증액 RPC(adjust_points)는 **삭제**한다.
--      - 소비는 spend_points(음수 전용) / buy_item(서버 가격표) 만 허용.
--      - 수입은 claim_reward(서버 보상표 + 쿨다운 + 1일 상한) / bet_play(티켓 + 서버 RNG + 1일 상한)만 허용.
--   2) 대결(전 배팅·PvP)은 P를 걸지 않는다. 하루 무료 티켓(5장)으로 참가하고,
--      승리 보상은 고정 소량 + 1일 상한(BET_DAILY_CAP)만 지급한다. P 차감 없음.
--   3) 모든 변동은 points_ledger 에 reason 과 함께 기록된다.
--   4) profiles.pts / tickets / wins / losses / daily_earned 는 클라이언트가 직접 UPDATE 할 수 없다
--      (컬럼 단위 GRANT 로 막고, SECURITY DEFINER RPC 로만 바꾼다).
--   5) 최초 로그인 1회에 한해 로컬 저장(localStorage) 잔액을 서버 시작 잔액 상한으로 잘라서 이관한다.
--      (migrated 플래그로 1회만. 그 뒤에는 서버 값이 항상 이긴다.)
--
-- ▶ 시작 잔액 메모
--   - 지금은 테스트 지갑 200,000P (클라이언트 DEF.pts 와 동일).
--   - 출시 전 300P 로 되돌릴 때: ensure_profile 안의 v_start 와 클라이언트 DEF.pts 를 함께 300 으로 바꾼다.
-- ============================================================


-- ============================================================
-- 0) 구형 RPC 제거 — 클라이언트가 임의로 P를 만들 수 있는 경로를 남기지 않는다
-- ============================================================
drop function if exists public.adjust_points(integer);
drop function if exists public.adjust_points(bigint);
drop function if exists public.adjust_points(bigint, text);
drop function if exists public.bet_settle(text, bigint, boolean); -- 옛 초안(있다면) 제거


-- ============================================================
-- 1) profiles — 기존 테이블(컬럼 nickname/pts/likes/kind/eq/guild) 유지 + 컬럼 보강
-- ============================================================
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null default '플레이어',
  pts bigint not null default 0 check (pts >= 0),
  likes integer not null default 0,
  kind text not null default 'starter',
  eq text not null default '',
  guild text not null default '황금깡통단',
  updated_at timestamptz not null default now()
);

alter table public.profiles add column if not exists nickname text not null default '플레이어';
alter table public.profiles add column if not exists pts bigint not null default 0;
alter table public.profiles add column if not exists likes integer not null default 0;
alter table public.profiles add column if not exists kind text not null default 'starter';
alter table public.profiles add column if not exists eq text not null default '';
alter table public.profiles add column if not exists guild text not null default '황금깡통단';
alter table public.profiles add column if not exists updated_at timestamptz not null default now();
-- 재화 서버 이전용 추가 컬럼
alter table public.profiles add column if not exists data jsonb not null default '{}'::jsonb;          -- 보유 부동산·캐릭터·집·장식 등 S 직렬화(pts 제외)
alter table public.profiles add column if not exists tickets integer not null default 5;               -- 오늘 남은 무료 대결 티켓
alter table public.profiles add column if not exists tickets_date date not null default current_date;  -- 티켓 지급 기준일
alter table public.profiles add column if not exists daily_earned bigint not null default 0;           -- 오늘 적립한 P (수입 상한 계산용)
alter table public.profiles add column if not exists earned_date date not null default current_date;
alter table public.profiles add column if not exists bet_earned bigint not null default 0;      -- 오늘 대결 보상으로 받은 P (BET_DAILY_CAP 계산용)
alter table public.profiles add column if not exists bet_date date not null default current_date;
alter table public.profiles add column if not exists wins integer not null default 0;                  -- 대결 전적
alter table public.profiles add column if not exists losses integer not null default 0;
alter table public.profiles add column if not exists migrated boolean not null default false;          -- 로컬 1회 이관 완료 여부
alter table public.profiles add column if not exists lifetime_earned bigint not null default 0;     -- KT-CORELOOP: 누적 명성(활동으로 번 P 합계, 지출해도 감소 없음). 티어 승급 기준. 클라이언트 UPDATE 불가, 원장 트리거로만 적립

-- 기존 pts(integer) → bigint 승격 (이미 bigint면 no-op)
do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'profiles'
       and column_name = 'pts' and data_type = 'integer'
  ) then
    alter table public.profiles alter column pts type bigint;
  end if;
end $$;

-- 클라이언트가 직접 INSERT 해도 pts 는 0 에서 시작하게 (시작 잔액은 ensure_profile RPC 에서만 지급)
alter table public.profiles alter column pts set default 0;

alter table public.profiles enable row level security;

-- 기존 정책 전부 정리 (구 스키마 + realtime-rls.sql 이 만든 정책 포함)
drop policy if exists "profiles read all"        on public.profiles;
drop policy if exists "profiles update own safe" on public.profiles;
drop policy if exists "kt profiles select own"   on public.profiles;
drop policy if exists "kt profiles insert own"   on public.profiles;
drop policy if exists "kt profiles update own"   on public.profiles;
drop policy if exists "profiles select own"      on public.profiles;
drop policy if exists "profiles insert own"      on public.profiles;
drop policy if exists "profiles update own"      on public.profiles;

create policy "profiles select own" on public.profiles
  for select to authenticated
  using ((select auth.uid()) = id);

create policy "profiles insert own" on public.profiles
  for insert to authenticated
  with check ((select auth.uid()) = id);

create policy "profiles update own" on public.profiles
  for update to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

-- 테이블 권한: anon 전면 차단. authenticated 는 "읽기 + 본인 행의 안전한 컬럼만" 쓰기.
-- pts / tickets / tickets_date / daily_earned / earned_date / wins / losses / migrated 는
-- 직접 UPDATE/INSERT 불가 (아래 GRANT 목록에 없음) → RPC 로만 변경된다.
grant usage on schema public to authenticated;
revoke all on table public.profiles from anon;
revoke all on table public.profiles from authenticated;
grant select on table public.profiles to authenticated;
grant insert (id, nickname, data, likes, kind, eq, guild, updated_at) on table public.profiles to authenticated;
grant update (nickname, data, likes, kind, eq, guild, updated_at) on table public.profiles to authenticated;


-- ============================================================
-- 2) points_ledger — 모든 P 변동 원장 (분쟁·감사 근거)
-- ============================================================
create table if not exists public.points_ledger (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  delta bigint not null,
  reason text not null default 'game',
  balance_after bigint,
  created_at timestamptz not null default now()
);
create index if not exists points_ledger_user_created_idx on public.points_ledger (user_id, created_at desc);

alter table public.points_ledger enable row level security;
drop policy if exists "points_ledger select own" on public.points_ledger;
create policy "points_ledger select own" on public.points_ledger
  for select to authenticated
  using ((select auth.uid()) = user_id);

revoke all on table public.points_ledger from anon;
revoke all on table public.points_ledger from authenticated;
grant select on table public.points_ledger to authenticated;
-- INSERT/UPDATE/DELETE 는 아무에게도 주지 않는다 (SECURITY DEFINER RPC 만 기록)

-- ============================================================
-- 2-b) KT-CORELOOP: 누적 명성(lifetime_earned) 자동 적립 트리거
--   · points_ledger 에 양수(+) 적립이 기록될 때마다 profiles.lifetime_earned 를 같은 만큼 올린다.
--   · 시작 잔액 이관(reason='migration')은 '번 돈'이 아니므로 제외한다 → 신규 유저 명성 0에서 시작.
--   · claim_reward(포인트/티켓 어느 버전이든) · bet_play · 앞으로의 모든 적립 경로가 자동으로 이 축에 모인다.
--   · 클라이언트는 이 값을 직접 바꿀 수 없다 (profiles UPDATE GRANT 목록에 없음).
-- ============================================================
create or replace function public.kt_ledger_accrue_lifetime()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.delta > 0 and new.reason <> 'migration' then
    update public.profiles
       set lifetime_earned = lifetime_earned + new.delta
     where id = new.user_id;
  end if;
  return new;
end;
$$;
drop trigger if exists kt_ledger_accrue_lifetime on public.points_ledger;
create trigger kt_ledger_accrue_lifetime
after insert on public.points_ledger
for each row execute function public.kt_ledger_accrue_lifetime();
revoke all on function public.kt_ledger_accrue_lifetime() from public;
revoke all on function public.kt_ledger_accrue_lifetime() from anon;
revoke all on function public.kt_ledger_accrue_lifetime() from authenticated;


-- ============================================================
-- 3) items — 서버 가격표 (buy_item 이 클라이언트 가격을 무시하고 여기서 가격을 찾는다)
-- ============================================================
create table if not exists public.items (
  id text primary key,
  kind text not null,                 -- acc | char | pet | home | ride | furn | wall | floor | lot
  name text not null,
  price bigint not null check (price >= 0),
  active boolean not null default true
);

alter table public.items enable row level security;
drop policy if exists "items select auth" on public.items;
create policy "items select auth" on public.items
  for select to authenticated using (true);
revoke all on table public.items from anon;
revoke all on table public.items from authenticated;
grant select on table public.items to authenticated;

insert into public.items (id, kind, name, price) values
  -- 액세서리 (SHOP)
  ('acc_crown','acc','왕관',50), ('acc_shades','acc','선글라스',30), ('acc_beanie','acc','비니',25),
  ('acc_ribbon','acc','리본',20), ('acc_mushhat','acc','주황버섯 모자',50), ('acc_wings','acc','천사 날개',80),
  ('acc_djhead','acc','DJ 헤드셋',95), ('acc_devil','acc','악마 뿔',110), ('acc_wizhat','acc','마법사 모자',140),
  ('acc_halo','acc','레인보우 후광',260), ('acc_goggle','acc','네온 고글',120), ('acc_sakura','acc','벚꽃 핀',85),
  ('acc_cape','acc','황금 망토',210), ('acc_viking','acc','바이킹 투구',190), ('acc_bfly','acc','나비 날개',240),
  -- 캐릭터 (P 상점; 무료 3종·티어 해금 5종은 서버 판매 대상 아님) — 하이패션 절차 캐릭터 3종(2026-12-21) 추가
  ('char_blob','char','파스텔 깡통',80), ('char_duck','char','하찮은 오리',100), ('char_doll','char','고퀄 여캐 아바타',500),
  ('char_midnight','char','미드나잇 고딕',500), ('char_burgundy','char','버건디 히메',500), ('char_ivory','char','아이보리 발레코어',500),
  -- 펫 (PETS)
  ('pet_chick','pet','병아리',40), ('pet_slime','pet','슬라임',70), ('pet_star','pet','별똥이',100),
  ('pet_ghost','pet','유령 꼬마',140), ('pet_fox','pet','불여우',160), ('pet_uni','pet','유니콘',280),
  ('pet_dragon','pet','미니 드래곤',320), ('pet_pengu','pet','아기 펭귄',150), ('pet_panda','pet','판다',190),
  ('pet_lion','pet','아기 사자',260), ('pet_frog','pet','개구리 왕자',130), ('pet_eagle','pet','황금 독수리',380),
  -- 주거 (HOUSES[1..10])
  ('home_1','home','원룸',200), ('home_2','home','단독주택',600), ('home_3','home','펜트하우스',1500),
  ('home_4','home','다이아 별장',3000), ('home_5','home','황금 궁전',6000), ('home_6','home','우주 정거장',9000),
  ('home_7','home','해저 궁전',12000), ('home_8','home','천공 성',16000), ('home_9','home','은하계 맨션',22000),
  ('home_10','home','신화의 제국',35000),
  -- 탈것 (RIDE_PRICES; cart 0P 기본)
  ('ride_kick','ride','킥보드',25), ('ride_bike','ride','자전거',40), ('ride_scoot','ride','스쿠터',65),
  ('ride_board','ride','스케이트보드',90), ('ride_kart','ride','카트',130), ('ride_moto','ride','오토바이',170),
  ('ride_suv','ride','SUV',220), ('ride_car','ride','슈퍼카',290), ('ride_ufo','ride','황금 UFO',400),
  -- 내 집 가구 (FURN)
  ('furn_bed','furn','포근한 침대',40), ('furn_desk','furn','원목 책상',35), ('furn_plant','furn','초록 화분',20),
  ('furn_sofa','furn','푹신한 소파',50), ('furn_lamp','furn','무드등 스탠드',25), ('furn_frame','furn','벽 액자',18),
  -- 벽지 (WALLS; cream 0P 기본)
  ('wall_mint','wall','민트 벽지',20), ('wall_sunset','wall','노을 벽지',25), ('wall_navy','wall','네이비 벽지',30),
  -- 바닥재 (FLOORS; wood 0P 기본)
  ('floor_tile','floor','체크 타일',25), ('floor_rug','floor','포근 러그',30), ('floor_slate','floor','모던 그레이',20),
  -- 도시 분양 부지 (cityLots)
  ('lot_lot1','lot','리버뷰 A구역',300), ('lot_lot2','lot','스카이라인 B구역',500),
  ('lot_lot3','lot','코너 상가 C구역',800), ('lot_lot4','lot','펜트하우스 특구 D',1200)
on conflict (id) do update set kind = excluded.kind, name = excluded.name, price = excluded.price, active = true;


-- ============================================================
-- 4) profile_items — 서버가 기록하는 보유 목록 (buy_item 만 쓴다)
-- ============================================================
create table if not exists public.profile_items (
  user_id uuid not null references auth.users(id) on delete cascade,
  item_id text not null references public.items(id),
  acquired_at timestamptz not null default now(),
  primary key (user_id, item_id)
);

alter table public.profile_items enable row level security;
drop policy if exists "profile_items select own" on public.profile_items;
create policy "profile_items select own" on public.profile_items
  for select to authenticated using ((select auth.uid()) = user_id);

revoke all on table public.profile_items from anon;
revoke all on table public.profile_items from authenticated;
grant select on table public.profile_items to authenticated;
-- 쓰기는 buy_item(SECURITY DEFINER) 만 가능


-- ============================================================
-- 5) reward_rules / claim_state — 서버가 정하는 수입(적립) 규칙
--    claim_reward(reason) 는 이 표의 금액·쿨다운·1일/누적 한도만 따른다.
--    클라이언트가 금액을 보내는 경로는 없다.
-- ============================================================
create table if not exists public.reward_rules (
  reason text primary key,
  title text not null default '',
  min_amount bigint not null default 0,
  max_amount bigint not null default 0,
  choices jsonb,                  -- 있으면 이 목록 중에서 서버가 균등 추첨 (min/max 대신)
  amount_series jsonb,            -- 있으면 total_count 순번으로 이 배열에서 금액 선택 (30일 출석 보드 등)
  cooldown_sec integer not null default 0,
  daily_limit integer not null default 1,
  total_limit integer,            -- null = 무제한
  max_balance_lt bigint,          -- 있으면 잔액 < 이 값일 때만 허용 (구호금·부활)
  active boolean not null default true
);

alter table public.reward_rules enable row level security;
drop policy if exists "reward_rules select auth" on public.reward_rules;
create policy "reward_rules select auth" on public.reward_rules
  for select to authenticated using (true);
revoke all on table public.reward_rules from anon;
revoke all on table public.reward_rules from authenticated;
grant select on table public.reward_rules to authenticated;

create table if not exists public.claim_state (
  user_id uuid not null references auth.users(id) on delete cascade,
  reason text not null,
  last_at timestamptz,
  last_day date,
  count_today integer not null default 0,
  total_count integer not null default 0,
  primary key (user_id, reason)
);

alter table public.claim_state enable row level security;
drop policy if exists "claim_state select own" on public.claim_state;
create policy "claim_state select own" on public.claim_state
  for select to authenticated using ((select auth.uid()) = user_id);
revoke all on table public.claim_state from anon;
revoke all on table public.claim_state from authenticated;
grant select on table public.claim_state to authenticated;

insert into public.reward_rules (reason, title, min_amount, max_amount, choices, cooldown_sec, daily_limit, total_limit, max_balance_lt) values
  ('checkin',       '매일 출석 체크',        30,  30,   null, 0,  1,  null, null),
  ('shake',         '깡통 흔들기',           10,  25,   null, 15, 20, null, null),
  ('beg',           '한마디 구걸',           15,  15,   null, 20, 20, null, null),
  ('relief',        '긴급 구호금',           20,  20,   null, 0,  1,  null, 1),
  ('rescue',        '무료 부활',             200, 200,  null, 60, 5,  null, 50),
  ('fish',          '낚시',                  0,   60,   '[60,60,60,60,60,60,60,15,15,15,15,15,15,15,15,15,15,15,15,15,15,8,8,8,8,8,8,8,8,8,8,8,8,8,8,8,1,1,1,1,1,1,1,1,0,0,0,0,0,0]'::jsonb, 3, 80, null, null),
  ('capy_catch',    '카피바라 검거',         25,  25,   null, 2,  60, null, null),
  ('capy_disguise', '카피바라 연기 생존',    30,  30,   null, 5,  40, null, null),
  ('quiz',          'OX 퀴즈 정답',          40,  40,   null, 8,  20, null, null),
  ('quest_drop',    '퀘스트: 50P 뿌리기',    40,  40,   null, 0,  1,  null, null),
  ('quest_capy',    '퀘스트: 카피바라 3마리', 50,  50,   null, 0,  1,  null, null),
  ('quest_pin',     '퀘스트: 피냐타',        60,  60,   null, 0,  1,  null, null),
  ('vote',          '베스트 하우스 투표',    5,   5,    null, 2,  10, null, null),
  ('season1',       '시즌 1 랭킹 보상',      120, 120,  null, 0,  1,  1,    null),
  ('ref',           '친구 초대 보상',        100, 100,  null, 0,  1,  1,    null),
  ('popup',         '공지 팝업 보상',        30,  30,   null, 0,  1,  1,    null),
  ('guild_bonus',   '길드 공동 분수대 보너스', 150, 150, null, 0,  1,  null, null),
  ('loan',          '깡통 은행 대출',        100, 100,  null, 60, 1,  null, null),
  ('airdrop',       '에어드롭 코인 줍기',    8,   21,   null, 1,  40, null, null),
  ('coin_pickup',   '뿌린 동전 줍기',        5,   5,    null, 1,  60, null, null),
  ('race',          '도시 드라이브 완주',    60,  60,   null, 5,  10, null, null),
  ('ad',            '보상형 광고 구호금',    50,  50,   null, 60, 5,  null, null),
  ('dividend',      '주주 배당금',           5,   20,   null, 15, 60, null, null),
  ('stock_sell',    '깡스닥 매도',           10,  10,   null, 1,  30, null, null),
  ('market_sell',   '경매장 매도',           100, 100,  null, 2,  10, null, null),
  ('tutorial',      '튜토리얼 완료',         100, 100,  null, 0,  1,  1,    null),
  ('tournament',    '토너먼트 알림 예약',    50,  50,   null, 0,  1,  1,    null)
on conflict (reason) do update set
  title = excluded.title, min_amount = excluded.min_amount, max_amount = excluded.max_amount,
  choices = excluded.choices, cooldown_sec = excluded.cooldown_sec, daily_limit = excluded.daily_limit,
  total_limit = excluded.total_limit, max_balance_lt = excluded.max_balance_lt, active = true;

-- 30일 출석 보드(하루 1회, 30일 순환): 서버가 지금까지 받은 횟수(total_count)로 금액을 정한다.
insert into public.reward_rules (reason, title, min_amount, max_amount, choices, amount_series, cooldown_sec, daily_limit, total_limit, max_balance_lt) values
  ('attend30', '30일 출석 보드', 0, 0, null,
   '[50,65,80,95,200,50,300,80,95,200,50,65,80,500,200,50,65,80,95,200,700,65,80,95,200,50,65,80,95,1500]'::jsonb,
   0, 1, null, null)
on conflict (reason) do update set
  title = excluded.title, choices = excluded.choices, amount_series = excluded.amount_series,
  cooldown_sec = excluded.cooldown_sec, daily_limit = excluded.daily_limit,
  total_limit = excluded.total_limit, max_balance_lt = excluded.max_balance_lt, active = true;


-- ============================================================
-- 6) RPC ① ensure_profile — 프로필 조회/생성 + 최초 1회 로컬 이관(상한 적용)
-- ============================================================
create or replace function public.ensure_profile(
  p_nickname text default null,
  p_initial_pts bigint default null,   -- 최초 생성 시에만 사용. 서버 시작 잔액 상한으로 clamp.
  p_data jsonb default null            -- 최초 생성 시에만 사용.
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_start constant bigint := 200000;   -- 테스트 지갑. 출시 전 300 으로(DEF.pts 와 함께) 변경.
  v_init bigint;
  v_row public.profiles%rowtype;
  v_rows integer := 0;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  if not exists (select 1 from public.profiles where id = v_uid) then
    v_init := least(greatest(coalesce(p_initial_pts, v_start), 0), v_start);
    insert into public.profiles (id, nickname, pts, data, tickets, tickets_date, daily_earned, earned_date, migrated)
    values (
      v_uid,
      left(coalesce(nullif(trim(p_nickname), ''), '플레이어'), 16),
      v_init,
      coalesce(p_data, '{}'::jsonb),
      5, current_date, 0, current_date,
      (p_initial_pts is not null)
    )
    on conflict (id) do nothing;
    get diagnostics v_rows = row_count;
    if v_rows > 0 and v_init > 0 then
      insert into public.points_ledger(user_id, delta, reason, balance_after)
      values (v_uid, v_init, 'migration', v_init);
    end if;
  end if;

  -- 날짜가 바뀌었으면 티켓 5장·일일 적립 0 으로 초기화
  update public.profiles
     set tickets      = case when tickets_date < current_date then 5 else tickets end,
         tickets_date = current_date,
         daily_earned = case when earned_date < current_date then 0 else daily_earned end,
         earned_date  = current_date,
         bet_earned   = case when bet_date < current_date then 0 else bet_earned end,
         bet_date     = current_date
   where id = v_uid
     and (tickets_date < current_date or earned_date < current_date or bet_date < current_date);

  select * into v_row from public.profiles where id = v_uid;

  return jsonb_build_object(
    'id', v_row.id, 'nickname', v_row.nickname, 'pts', v_row.pts, 'likes', v_row.likes,
    'kind', v_row.kind, 'eq', v_row.eq, 'guild', v_row.guild, 'data', coalesce(v_row.data, '{}'::jsonb),
    'tickets', v_row.tickets, 'wins', v_row.wins, 'losses', v_row.losses,
    'daily_earned', v_row.daily_earned, 'bet_earned', v_row.bet_earned,
    'lifetime_earned', v_row.lifetime_earned,
    'migrated', v_row.migrated, 'updated_at', v_row.updated_at
  );
end;
$$;

revoke all on function public.ensure_profile(text, bigint, jsonb) from public;
revoke all on function public.ensure_profile(text, bigint, jsonb) from anon;
grant execute on function public.ensure_profile(text, bigint, jsonb) to authenticated;


-- ============================================================
-- 7) RPC ② spend_points — 음수(소비) 전용. 증액은 절대 불가.
--    (아이템 구매·대결 보상은 각각 buy_item / bet_play / claim_reward 가 전담)
-- ============================================================
create or replace function public.spend_points(
  p_delta bigint,
  p_reason text default 'spend'
) returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_pts bigint;
  v_reason text := left(coalesce(nullif(trim(p_reason), ''), 'spend'), 64);
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;
  if p_delta is null or p_delta >= 0 then
    raise exception 'spend_only_negative';
  end if;
  if p_delta < -1000000 then
    raise exception 'delta_out_of_range';
  end if;

  update public.profiles
     set pts = pts + p_delta, updated_at = now()
   where id = v_uid and pts + p_delta >= 0
   returning pts into v_pts;

  if not found then
    select pts into v_pts from public.profiles where id = v_uid;
    if not found then
      raise exception 'profile_not_found';
    end if;
    raise exception 'insufficient_points' using detail = v_pts::text;
  end if;

  insert into public.points_ledger(user_id, delta, reason, balance_after)
  values (v_uid, p_delta, v_reason, v_pts);

  return v_pts;
end;
$$;

revoke all on function public.spend_points(bigint, text) from public;
revoke all on function public.spend_points(bigint, text) from anon;
grant execute on function public.spend_points(bigint, text) to authenticated;


-- ============================================================
-- 8) RPC ③ buy_item — 서버 가격표(items)로 차감 + profile_items 갱신 + 원장 기록
--    클라이언트가 보내는 가격은 받지 않는다. (인자: item_id 하나)
-- ============================================================
create or replace function public.buy_item(p_item text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_item public.items%rowtype;
  v_pts bigint;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select * into v_item from public.items where id = p_item and active = true;
  if not found then
    raise exception 'item_not_found';
  end if;

  if exists (select 1 from public.profile_items where user_id = v_uid and item_id = p_item) then
    raise exception 'already_owned';
  end if;

  update public.profiles
     set pts = pts - v_item.price, updated_at = now()
   where id = v_uid and pts >= v_item.price
   returning pts into v_pts;

  if not found then
    select pts into v_pts from public.profiles where id = v_uid;
    if not found then
      raise exception 'profile_not_found';
    end if;
    raise exception 'insufficient_points' using detail = v_pts::text;
  end if;

  insert into public.profile_items(user_id, item_id) values (v_uid, p_item);

  insert into public.points_ledger(user_id, delta, reason, balance_after)
  values (v_uid, -v_item.price, left('buy:' || p_item, 64), v_pts);

  return jsonb_build_object(
    'item_id', v_item.id, 'kind', v_item.kind, 'name', v_item.name,
    'price', v_item.price, 'pts', v_pts
  );
end;
$$;

revoke all on function public.buy_item(text) from public;
revoke all on function public.buy_item(text) from anon;
grant execute on function public.buy_item(text) to authenticated;


-- ============================================================
-- 9) RPC ④ bet_play — 티켓 기반 무료 대결 (P 차감 없음!)
--    · 서버가 티켓(하루 5장)·1일 보상 상한(150P)·결과 난수·보상을 모두 결정
--    · 승리 시에만 고정 소량 지급, points_ledger 에 reason='bet_reward' 로 적립만 기록
--    · p_game: coin | dice | roulette | crowd | pvp
--    · p_pick: coin=head|tail, dice=odd|even|seven, roulette=yellow|blue|gold,
--              crowd=over|under, pvp=0|1|2 (0가위 1바위 2보)
-- ============================================================
create or replace function public.bet_play(p_game text, p_pick text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_daily_tickets constant integer := 5;
  v_daily_cap constant bigint := 150;      -- 대결 보상 1일 상한 (P)
  v_row public.profiles%rowtype;
  v_tickets integer;
  v_daily bigint;
  v_bet_daily bigint;
  v_outcome text := '';
  v_detail jsonb := '{}'::jsonb;
  v_win boolean := false;
  v_base bigint := 0;
  v_reward bigint := 0;
  v_pts bigint;
  v_wins integer;
  v_losses integer;
  v_r double precision;
  v_d1 int; v_d2 int; v_sum int; v_cnt int; v_op int; v_my int;
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select * into v_row from public.profiles where id = v_uid for update;
  if not found then
    raise exception 'profile_not_found';
  end if;

  v_tickets := case when v_row.tickets_date < current_date then v_daily_tickets else v_row.tickets end;
  v_daily   := case when v_row.earned_date  < current_date then 0 else v_row.daily_earned end;
  v_bet_daily := case when v_row.bet_date < current_date then 0 else v_row.bet_earned end;

  if v_tickets <= 0 then
    raise exception 'no_tickets' using detail = v_row.pts::text;
  end if;

  if p_game = 'coin' then
    v_outcome := case when random() < 0.5 then 'head' else 'tail' end;
    v_win := (p_pick = v_outcome);
    v_base := 10;
    v_detail := jsonb_build_object('coin', v_outcome);
  elsif p_game = 'dice' then
    v_d1 := 1 + floor(random() * 6)::int;
    v_d2 := 1 + floor(random() * 6)::int;
    v_sum := v_d1 + v_d2;
    v_win := (p_pick = 'seven' and v_sum = 7)
          or (p_pick = 'odd'   and v_sum % 2 = 1)
          or (p_pick = 'even'  and v_sum % 2 = 0);
    v_base := case when p_pick = 'seven' then 25 else 10 end;
    v_detail := jsonb_build_object('d1', v_d1, 'd2', v_d2, 'sum', v_sum);
  elsif p_game = 'roulette' then
    v_r := random();
    v_outcome := case when v_r < 0.12 then 'gold' when v_r < 0.56 then 'yellow' else 'blue' end;
    v_win := (p_pick = v_outcome);
    v_base := case when v_outcome = 'gold' then 40 else 10 end;
    v_detail := jsonb_build_object('result', v_outcome);
  elsif p_game = 'crowd' then
    v_cnt := 1240 + floor(random() * 140)::int;
    v_outcome := case when v_cnt >= 1300 then 'over' else 'under' end;
    v_win := (p_pick = v_outcome);
    v_base := case when v_outcome = 'over' then 8 else 12 end;
    v_detail := jsonb_build_object('count', v_cnt);
  elsif p_game = 'lottery' then
    v_win := (random() < 0.14);
    v_base := 100;   -- 당첨 시 고정 100P (하루 상한 안에서)
    v_detail := jsonb_build_object('lottery', v_win);
  elsif p_game = 'pvp' then
    v_my := case p_pick when '0' then 0 when '1' then 1 when '2' then 2 else -1 end;
    if v_my < 0 then raise exception 'invalid_pick'; end if;
    v_op := floor(random() * 3)::int;
    if v_op = v_my then
      -- 무승부는 만들지 않는다: 나머지 두 손 중 하나로 서버가 결정
      v_op := (v_my + 1 + floor(random() * 2)::int) % 3;
    end if;
    v_win := (v_my = 0 and v_op = 2) or (v_my = 1 and v_op = 0) or (v_my = 2 and v_op = 1);
    v_base := 0;  -- PvP 는 P 보상 없음(전적만)
    v_detail := jsonb_build_object('op', v_op);
  else
    raise exception 'unknown_game';
  end if;

  if v_win and v_base > 0 then
    v_reward := least(v_base, greatest(0::bigint, v_daily_cap - v_bet_daily));
  end if;

  update public.profiles
     set tickets = v_tickets - 1,
         tickets_date = current_date,
         bet_earned = v_bet_daily + v_reward,
         bet_date = current_date,
         wins = wins + case when v_win then 1 else 0 end,
         losses = losses + case when v_win then 0 else 1 end,
         pts = pts + v_reward,
         updated_at = now()
   where id = v_uid
   returning pts, wins, losses into v_pts, v_wins, v_losses;

  if v_reward > 0 then
    insert into public.points_ledger(user_id, delta, reason, balance_after)
    values (v_uid, v_reward, 'bet_reward', v_pts);
  end if;

  return jsonb_build_object(
    'game', p_game, 'win', v_win, 'reward', v_reward, 'pts', v_pts,
    'tickets', v_tickets - 1, 'wins', v_wins, 'losses', v_losses,
    'bet_earned', v_bet_daily + v_reward, 'bet_cap', v_daily_cap,
    'lifetime_earned', v_row.lifetime_earned + v_reward,
    'detail', v_detail
  );
end;
$$;

revoke all on function public.bet_play(text, text) from public;
revoke all on function public.bet_play(text, text) from anon;
grant execute on function public.bet_play(text, text) to authenticated;


-- ============================================================
-- 10) RPC ⑤ claim_reward — 서버 보상표 기반 적립 (금액은 서버가 정한다)
--     반환: { awarded, pts, reason, count_today, daily_earned }
-- ============================================================
create or replace function public.claim_reward(p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_daily_cap constant bigint := 3000;     -- 모든 적립 합계 1일 상한 (P)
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
begin
  if v_uid is null then
    raise exception 'login_required' using errcode = '28000';
  end if;

  select * into v_rule from public.reward_rules where reason = p_reason and active = true;
  if not found then
    raise exception 'unknown_reward';
  end if;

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

  if v_rule.amount_series is not null and jsonb_array_length(v_rule.amount_series) > 0 then
    -- 30일 출석 보드처럼 순번에 따라 금액이 커지는 보상: 지금까지 받은 횟수(total_count)로 서버가 결정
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

  insert into public.claim_state(user_id, reason, last_at, last_day, count_today, total_count)
  values (v_uid, p_reason, now(), current_date, v_count + 1, v_total + 1)
  on conflict (user_id, reason) do update
    set last_at = now(), last_day = current_date,
        count_today = v_count + 1, total_count = v_total + 1;

  if v_award > 0 then
    insert into public.points_ledger(user_id, delta, reason, balance_after)
    values (v_uid, v_award, left('claim:' || p_reason, 64), v_pts);
  end if;

  return jsonb_build_object(
    'awarded', v_award, 'pts', v_pts, 'reason', p_reason,
    'count_today', v_count + 1, 'daily_earned', v_daily + v_award, 'daily_cap', v_daily_cap,
    'lifetime_earned', v_row.lifetime_earned + v_award
  );
end;
$$;

revoke all on function public.claim_reward(text) from public;
revoke all on function public.claim_reward(text) from anon;
grant execute on function public.claim_reward(text) to authenticated;


-- ============================================================
-- 10-b) KT-CORELOOP 일회성 백필 — 이미 쌓인 원장(+)에서 누적 명성을 복원 (여러 번 실행해도 안전)
-- ============================================================
update public.profiles p
   set lifetime_earned = greatest(p.lifetime_earned,
         coalesce((select sum(l.delta) from public.points_ledger l
                    where l.user_id = p.id and l.delta > 0 and l.reason <> 'migration'), 0))
 where true;

-- ============================================================
-- 11) (선택) 확인용 쿼리 — 실행 후 주석을 풀고 눈으로 확인
-- ============================================================
-- select id, kind, price from public.items order by kind, price;
-- select reason, min_amount, max_amount, cooldown_sec, daily_limit, total_limit from public.reward_rules order by reason;
-- select proname, prosecdef, proacl from pg_proc where proname in ('ensure_profile','spend_points','buy_item','bet_play','claim_reward','adjust_points');
--
-- ※ adjust_points 는 위 0)에서 삭제되므로 결과에 나오면 안 됩니다.
-- ※ anon 키로 profiles 를 읽으면 여전히 401 이 나오는 것이 정상입니다(로그인한 authenticated 만 본인 행 접근).
