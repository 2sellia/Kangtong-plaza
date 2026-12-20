# 🚀 깡통광장 3D — 출시 준비 체크리스트 (1·2·3·4·6번 완료)

라이브 주소: https://2sellia.github.io/Kangtong-plaza/

## 1. 서버 저장 & 부정행위 방지 (`supabase-schema.sql`)
- [x] `profiles` · `owned_lots` · `guild_city` · `house_votes` 테이블 + RLS 정책 SQL 완성
- [x] 서버 검증 포인트 증감 RPC (`adjust_points`) 작성
- [ ] **사용자 1회 작업**: Supabase Dashboard → SQL Editor에 `supabase-schema.sql` 붙여넣고 **Run** 클릭

## 2. 실시간 멀티플레이 확장
- [x] 광장 실시간 위치·채팅 브로드캐스트
- [x] 도시 부지 매입 / 길드도시 증축 / 카피바라 온천 실시간 알림 브로드캐스트 연동 (`mpCh`)

## 3. 첫 30초 온보딩 & 밸런스
- [x] 신규 유저 1회용 3단계 웰컴 온보딩 팝업 (`#onboardModal`)
- [ ] 출시 직전 테스트 지급(`test10k` 10,000P)을 `300P` 스타터 지원금으로 전환 권장

## 4. 모바일 최적화 & 모듈 분리 준비
- [x] `⚡ 저사양 모드` 토글 추가 (`setPixelRatio(1)` 고정으로 구형 안드로이드 프레임 방어)
- [ ] 향후 대규모 확장 시 Vite 구조로 분리 권장: `src/scenes/{plaza,city,guildCity,capy,room}.js`, `src/char/buildChar.js`, `src/net/supabase.js`

## 6. 카톡 공유 OG 카드 & PWA
- [x] `og-thumb.png` 공식 3D 키아트 썸네일 생성
- [x] `og:title`, `og:description`, `og:image`, `twitter:card` 메타태그 삽입
- [x] `manifest.json` 추가 ("홈 화면에 추가" PWA 설치 지원)
