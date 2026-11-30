# Telos 가이드 사이트

`https://docs.telos-srep.cloud` 의 원본이다. Docusaurus 3, 한국어만 둔다. 계획은 작업 공간 `docs/plans/guide-site/`.

> Telos 는 개인 기술 검증을 위한 프로젝트다. 사이트 모든 페이지 상단에 이 고지가 닫을 수 없게 붙는다 (`docusaurus.config.ts` 의 `NOTICE`).

## 실행

```bash
cd site
mise install            # Node 24.18.0 (포털 FE 와 같음)
npm ci
npm run check           # 원고 검사
npm start               # 개발 서버 (검색은 build 뒤에만 동작)
npm run build && npm run serve -- --port <빈 포트>
```

- 배포는 `main` push 때 `.github/workflows/guide-site.yml` 이 한다. `site/**` 가 바뀔 때만 돈다.
- PR 은 검사와 빌드만 한다.

## 디자인

- 포털과 같은 디자인 토큰을 쓴다. `src/css/telos-tokens.css` 는 `npm run sync-tokens` 로 만드는 사본이다(머리에 포털 커밋 SHA). 직접 고치지 않는다.
- `src/css/custom.css` 가 Docusaurus 테마 변수(`--ifm-*`)를 토큰에 잇는다. 색 값을 여기에 직접 쓰지 않는다.
- 포털 토큰이 바뀌면 포털 릴리스 때 `npm run sync-tokens` 를 돌리고 화면 캡처와 함께 확인한다. worktree 등 작업 공간 밖에서는 경로를 준다: `npm run sync-tokens -- <telos-portal>/frontend/src/design/tokens.css`.

## 작성 규칙

- 한국어. 독자 행동 중심(무엇을 하면 되나)으로 쓴다.
- em-dash 를 쓰지 않는다. "박았다"류 표현을 쓰지 않는다.
- Mermaid 노드·엣지·subgraph 라벨은 큰따옴표로 감싼다.
- 페이지에서 "프로덕션 레디", "운영 환경에 바로 적용" 같은 표현을 쓰지 않는다. Beta·Prod 는 "설계상 환경 이름"으로만 설명한다.
- 본문 그림(캡처 `![...](...)`, Mermaid 다이어그램)은 누르면 크게보기 팝업이 뜬다(`src/clientModules/zoom.ts`). 따로 표시할 것은 없고, 링크로 감싼 이미지는 링크 동작을 따른다.
- 쓴 페이지만 사이드바(`sidebars.ts`)에 넣는다. 빈 페이지를 미리 만들지 않는다.

### 공개 금지 (사이트는 저장소 공개 여부와 무관하게 공개다)

| 금지 | 이유 |
|---|---|
| 사내 환경 서술, 사내 식별자 | 개인 프로젝트 범위 밖 |
| 사설 IP, 로컬 Mac 경로, 상태 디렉토리 경로 | 환경 노출 |
| 비밀값, 토큰, 비밀값 저장 경로의 실제 값 | 보안 |
| 운영자 런북의 비밀값·긴급 절차 상세 | 운영자 가이드에는 절차의 모양만, 값은 자리표시 |

`npm run check`(`scripts/check-docs.sh`)가 이 중 기계로 잡을 수 있는 것을 막는다. CI 는 `site/` 에 gitleaks 도 돌린다.

## 목차 계획

| 섹션 | 공개 단계 | 상태 |
|---|---|---|
| 소개 (프로젝트 성격 고지 포함) | 0 | 작성 |
| 아키텍처 (한눈에, 클러스터, 배포 흐름, 권한) | 0 | 작성 |
| 시작하기 | 1 (v0.1) | 작성 |
| 포털 가이드 (역할별 캡처) | 1~2 | 작성 (배포 전략: 블루그린·카나리 2026-11-30 추가) |
| 역할별 할 수 있는 일 | 1 | 작성 |
| 문제 해결 | 1 | 작성 |
| 운영자 가이드 (설치, 운영) | 4 (v1.0, 철수 전 재설치로 검증) | 관측, 팀 등록, 대조 실행, 드리프트 대응 작성 |
| 관측 가이드 | 3 | |
| 변경 내역 | 1 | |

## 알려진 처리

- `@docusaurus/theme-mermaid` 3.10.2 는 선택 패키지 `@mermaid-js/layout-elk` 가 없으면 클라이언트 빌드가 `Module not found` 로 실패한다. ELK 레이아웃을 쓰지 않으므로 `docusaurus.config.ts` 의 작은 플러그인이 그 모듈을 빈 모듈로 막는다. 0.1.x 는 mermaid 12 와 peer 가 맞지 않아 설치하지 않는다.
- 검색(`@easyops-cn/docusaurus-search-local`)은 한국어 번역이 없어 `i18n/ko/code.json` 에 문구를 둔다.
