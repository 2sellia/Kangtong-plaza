-- ============================================================
-- 깡통광장 3D (Kangtong Plaza) — Realtime 채널 보안 + profiles RLS 보정
-- Supabase Dashboard > SQL Editor 에 **전체를 그대로** 붙여넣고 Run 하세요.
--
-- ▶ 이 SQL이 하는 일
--   1) Realtime 브로드캐스트/프레즌스를 '로그인한(authenticated) 사용자'만,
--      깡통광장 토픽(kangtong-plaza-main / ch2 / ch3 / room-*)에서만 쓰고 읽게 제한
--      → 로그인 세션이 없는 anon(익명 publishable 키만 쓴 클라이언트)은 전부 차단
--   2) public.profiles 테이블을 본인 행만 읽고/쓰게 정리 + authenticated 권한 부여
--   ※ 재화(P) RPC(adjust_points 등)는 이 파일에서 만들지 않습니다.
--     재화는 supabase-points-schema.sql(서버 권위 구조)이 전담하며, 그 파일이 옛 adjust_points를 삭제합니다.
--
-- ▶ 실행 후 클라이언트 쪽에서 필요한 것
--   - 게임은 채널을 `private: true`로 붙습니다(코드에 반영됨). 이 정책이 없으면
--     private 채널 구독이 거부되어 실시간만 꺼지고, 게임 자체는 정상 동작합니다.
--   - 게스트 자동 로그인(익명 세션)을 쓰려면 Dashboard >
--     Authentication > Sign In / Providers > **Anonymous Sign-Ins** 를 켜야 합니다.
--     (꺼져 있으면 게임은 로컬/혼자 하기 모드로 정상 동작하고 채팅만 잠깁니다.)
--   - (권장) Dashboard > Realtime > Settings 에서 "Allow public access"를 끄면
--     public 채널 경로까지 함께 닫힙니다.
--
-- ▶ 범위 밖 (중요)
--   - **재화(P)의 서버 이전은 이번 실시간 보안 작업 범위가 아닙니다.**
--     재화·로그인 저장·보상 RPC는 별도 파일 supabase-points-schema.sql 이 전담합니다.
--     (그 파일이 임의 증액 RPC adjust_points 를 삭제하고, claim_reward/spend_points/buy_item 등으로 대체합니다.)
--     실행 순서: (1) 이 파일(supabase-realtime-rls.sql) → (2) supabase-points-schema.sql → (3) supabase-social-schema.sql
--   - profiles 컬럼명은 기존 supabase-schema.sql 기준 `nickname` 입니다
--     (클라이언트도 profiles.nickname 을 읽습니다). 테이블 구조(컬럼)는 바꾸지 않습니다.
--   - realtime.messages 테이블은 RLS가 이미 켜져 있습니다. 문서에 따라
--     ALTER TABLE ... ENABLE ROW LEVEL SECURITY 는 넣지 않습니다(소유자 오류로 전체가 롤백됨).
-- ============================================================


-- ============================================================
-- 1) Realtime Authorization — realtime.messages RLS 정책
--    ※ Supabase Realtime은 클라이언트 채널이 config.private = true 일 때만
--      이 정책으로 발신/수신/프레즌스를 검사합니다.
--    ※ 정책 대상에 authenticated 만 넣고 anon 은 아무 정책도 주지 않으므로
--      anon 역할은 읽기/쓰기 모두 거부됩니다.
-- ============================================================

-- 재실행해도 안전하도록 기존 정책 제거
drop policy if exists "kt realtime authenticated read"  on "realtime"."messages";
drop policy if exists "kt realtime authenticated write" on "realtime"."messages";

-- 읽기(수신): broadcast + presence, 허용된 토픽만
create policy "kt realtime authenticated read"
on "realtime"."messages"
for select
to authenticated
using (
  realtime.messages.extension in ('broadcast', 'presence')
  and (
    (select realtime.topic()) in (
      'kangtong-plaza-main',
      'kangtong-plaza-ch2',
      'kangtong-plaza-ch3'
    )
    or (select realtime.topic()) like 'kangtong-plaza-room-%'
  )
);

-- 쓰기(발신 + presence track): broadcast + presence, 허용된 토픽만
create policy "kt realtime authenticated write"
on "realtime"."messages"
for insert
to authenticated
with check (
  realtime.messages.extension in ('broadcast', 'presence')
  and (
    (select realtime.topic()) in (
      'kangtong-plaza-main',
      'kangtong-plaza-ch2',
      'kangtong-plaza-ch3'
    )
    or (select realtime.topic()) like 'kangtong-plaza-room-%'
  )
);

-- 확인용(선택): 아래 주석을 풀고 실행하면 정책이 보입니다.
-- select policyname, cmd, roles, qual, with_check
--   from pg_policies
--  where schemaname = 'realtime' and tablename = 'messages';

-- ※ 참고 한계: Realtime Broadcast의 payload(닉네임·id 등)는 서버가 필드 단위로
--   검증하지 않습니다. 여기서는 "로그인한 사용자만 이 토픽에 보낼 수 있다"까지를
--   서버에서 보장하고, payload.uid 위조/닉네임 중간 변경은 클라이언트 수신 측에서
--   같은 uid의 첫 닉네임으로 고정하는 최소 방어를 합니다. 완전한 위조 방지는
--   후속 작업(브로드캐스트 DB 발신 / 서버 닉네임 등록제)이 필요합니다.


-- ============================================================
-- 2) public.profiles — 본인 행만 읽기/쓰기 + authenticated 권한
--    (기존엔 anon에게 권한이 없어 클라우드 저장 upsert가 401로 실패하던 상태)
-- ============================================================

-- authenticated 역할에만 권한 부여, anon 은 명시적으로 회수
-- ※ 테이블 전체 UPDATE 권한을 주면 pts 를 직접 바꿀 수 있으므로 컬럼 단위로만 허용합니다.
--    (최종 권한/컬럼 제한은 ② supabase-points-schema.sql 이 다시 설정합니다.)
grant usage on schema public to authenticated;
grant select on table public.profiles to authenticated;
grant insert (id, nickname, likes, kind, eq, guild, updated_at) on table public.profiles to authenticated;
grant update (nickname, likes, kind, eq, guild, updated_at) on table public.profiles to authenticated;
revoke all on table public.profiles from anon;

-- 기존 정책 정리(중복/과도한 전체 읽기 제거)
drop policy if exists "profiles read all"         on public.profiles;
drop policy if exists "profiles update own safe"  on public.profiles;
drop policy if exists "kt profiles select own"    on public.profiles;
drop policy if exists "kt profiles insert own"    on public.profiles;
drop policy if exists "kt profiles update own"    on public.profiles;

alter table public.profiles enable row level security;

-- 자기 행만 SELECT
create policy "kt profiles select own"
on public.profiles
for select
to authenticated
using ((select auth.uid()) = id);

-- 자기 행만 INSERT (신규 게스트/회원 첫 저장)
create policy "kt profiles insert own"
on public.profiles
for insert
to authenticated
with check ((select auth.uid()) = id);

-- 자기 행만 UPDATE (본인 행 유지 조건 포함)
create policy "kt profiles update own"
on public.profiles
for update
to authenticated
using ((select auth.uid()) = id)
with check ((select auth.uid()) = id);

-- 이 SQL은 profiles 컬럼/구조를 바꾸지 않습니다.
-- (id, nickname, pts, likes, kind, eq, guild, updated_at — supabase-schema.sql 정의 그대로)
--
-- ※ 옛 3) adjust_points(임의 증액) 섹션은 제거했습니다.
--    재화(P)는 supabase-points-schema.sql 의 서버 권위 RPC(claim_reward/spend_points/buy_item/bet_play)를
--    따르며, 그 파일이 기존 adjust_points(integer/bigint) 함수를 모두 drop 합니다.
--    (이 파일만 단독으로 실행해도 P를 임의 증액하는 함수는 만들어지지 않습니다.)
