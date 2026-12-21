# 깡통광장 3D · 출시 체크리스트

> **중요:** 예전 `supabase-schema.sql`의 `adjust_points` 함수는 로그인한 사용자가 포인트를 임의로 올릴 수 있는 취약점이 있어 **폐기(실행 금지)** 되었습니다. 아래 **새 SQL 4개**를 순서대로 실행해 주세요.

## 1. 서버 저장 & 부정행위 방지 (Supabase Dashboard → SQL Editor)

1. [ ] `Authentication → Providers → Anonymous Sign-Ins` ON (또는 카카오/이메일 로그인 사용)
2. [ ] `supabase-realtime-rls.sql` 실행 — 실시간 채널 인증·`profiles` RLS
3. [ ] `supabase-points-schema.sql` 실행 — 옛 `adjust_points` 삭제 + 서버 권위 재화(`claim_reward`, `spend_points`, `buy_item`, `bet_play`)·원장(`points_ledger`)·명성 컬럼
4. [ ] `supabase-social-schema.sql` 실행 — 이웃 방문·방명록·하트 RPC
5. [ ] `supabase-ads-schema.sql` 실행 — 보상형 광고 일일 상한 검증 (② 재실행 시 ④도 재실행)
6. [ ] 적용 확인: `SELECT proname FROM pg_proc WHERE proname = 'adjust_points';` → **0건**이어야 정상

## 2. 수익화 · 도메인 · 법무

- [ ] 출시 전 `DEF.pts: 200000` 테스트 지갑을 `300`으로 원복
- [ ] 커스텀 도메인 연결 및 AdSense 승인 후 `KT-ADS-HEAD`·`ads.txt` 추가
- [ ] 유료화/광고 수익화 전 게임물관리위원회(GRAC) 등급분류 확인
- [ ] `privacy.html`·`terms.html`·`licenses.html`·`CREDITS.md` 최종 검수
