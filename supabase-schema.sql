-- =====================================================================
-- ⚠️ DEPRECATED / 실행 금지 (보안 취약점 포함)
-- 이 파일의 adjust_points(integer)는 로그인한 누구나 포인트를 임의로
-- 올릴 수 있어 폐기되었습니다.
-- 대신 아래 4개 SQL을 순서대로 실행하세요:
--   1) supabase-realtime-rls.sql
--   2) supabase-points-schema.sql  (기존 adjust_points 삭제 포함)
--   3) supabase-social-schema.sql
--   4) supabase-ads-schema.sql
-- =====================================================================

-- ============================================================
-- 깡통광장 3D (Kangtong Plaza) — 구버전 초기 스키마 (참고용)

-- 1. 유저 프로필 (포인트 · 닉네임 · 캐릭터 · 티어 · 길드)
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null default '플레이어',
  pts integer not null default 100 check (pts >= 0),
  likes integer not null default 0,
  kind text not null default 'blob',
  eq text not null default '',
  guild text not null default '황금깡통단',
  updated_at timestamptz not null default now()
);

-- 2. 도시 분양 부동산 부지 소유권
create table if not exists public.owned_lots (
  lot_id text primary key,
  owner_id uuid not null references public.profiles(id) on delete cascade,
  owner_name text not null,
  price_paid integer not null,
  purchased_at timestamptz not null default now()
);

-- 3. 길드 도시 상태
create table if not exists public.guild_city (
  guild_name text primary key,
  castle_lv integer not null default 1,
  flags_count integer not null default 0,
  has_statue boolean not null default false,
  weekly_score integer not null default 0,
  updated_at timestamptz not null default now()
);

-- 기본 4대 길드 시드
insert into public.guild_city (guild_name) values
  ('황금깡통단'), ('네온폭주족'), ('종이박스파'), ('주사위교단')
on conflict (guild_name) do nothing;

-- 4. 주간 베스트 하우스 투표 로그
create table if not exists public.house_votes (
  id bigserial primary key,
  voter_id uuid not null references public.profiles(id) on delete cascade,
  target_key text not null,
  voted_at timestamptz not null default now()
);

-- RLS 활성화 (클라이언트 임의 조작 차단!)
alter table public.profiles enable row level security;
alter table public.owned_lots enable row level security;
alter table public.guild_city enable row level security;
alter table public.house_votes enable row level security;

create policy "profiles read all" on public.profiles for select using (true);
create policy "profiles update own safe" on public.profiles for update using (auth.uid() = id);
create policy "lots read all" on public.owned_lots for select using (true);
create policy "guild_city read all" on public.guild_city for select using (true);
create policy "house_votes insert own" on public.house_votes for insert with check (auth.uid() = voter_id);

-- 5. 서버 검증 포인트 증감 RPC (부정행위/F12 조작 방지!)
create or replace function public.adjust_points(delta integer)
returns integer
language plpgsql
security definer
as $$
declare
  new_pts integer;
begin
  if auth.uid() is null then
    raise exception 'login_required';
  end if;
  if abs(delta) > 50000 then
    raise exception 'delta_out_of_range';
  end if;
  update public.profiles
     set pts = greatest(0, pts + delta),
         updated_at = now()
   where id = auth.uid()
   returning pts into new_pts;
  return new_pts;
end;
$$;
