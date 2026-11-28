# 검토: Management 백업 복구 (nhncloud)

- 날짜: 2026-11-28
- 상태: 초안, 사용자 검토 대기. **구현 보류** (2026-11-28 사용자 결정: 비용 검토가 먼저, 문서만 남긴다)
- 관련: design.md §6.2, §6.6, §7.2 R4·R5, ADR 0021(PostgreSQL), 0024(nhncloud), 계획 `docs/plans/infra-solver-backup-drift/`(작업 공간)
- 표기: `[제안]`, `[미결정]`, `(라이브 미검증)` 은 design.md §2.1 규약을 따른다. 실측이 아닌 수치는 "추정"으로 적는다.

## 1. 목적

1. Management(mgmt-kr1)를 잃었을 때 무엇을 잃고, 무엇은 Git·재생성으로 되살릴 수 있는지 나눈다.
2. 잃으면 되살릴 수 없는 데이터에 대해 백업 방식과 저장 위치의 대안을 비교한다. 기준은 비용, 복구 가능성, 운영 부담, 보안이다.
3. 지금 바로 구현하지 않더라도, 구현을 시작할 때 다시 조사하지 않아도 되게 결론과 선택 기준을 남긴다.

## 2. 배경

- 6단계 완료 기준에 "백업 복구 시간 기록"이 있다(design.md §7.1). 지금까지 nhncloud 재구축은 모두 "비우고 새로 만들기"였다. 데이터 보존은 시험하지 않았다.
- 백업 리소스(Velero, CNPG 백업, OpenBao 스냅샷)는 하나도 없다.
- 사용자는 백업 저장소를 NKS 와 같은 NHN Cloud 프로젝트의 Object Storage 에 두고 싶어 한다. 다만 비용이 걸려 검토를 먼저 한다.

## 3. 잃는 것과 되살리는 것

| 데이터 | 위치 | 잃으면 | Git·재생성으로 복구 |
|---|---|---|---|
| OpenBao (Transit 서명 키, 테넌트 비밀값, 클러스터 토큰 원본, OIDC·AppRole 설정) | PVC `pebbledb` | 서명 키가 바뀌어 기존 이미지 서명 검증이 모두 깨진다. 테넌트가 넣은 비밀값은 되살릴 수 없다 | 설정(정책, 인증 마운트)은 Ansible 로 재생성. **키와 비밀값은 아니오** |
| PostgreSQL `telos-postgresql` (Keycloak 사용자·세션, 포털 배포 기록·감사 기록·알림) | CNPG PVC 2Gi | 배포 이력·감사 기록 소실. Keycloak 사용자는 프로비저너·Ansible 이 다시 만들지만 비밀번호·2FA 는 초기화 | 일부 (realm·그룹·운영자·시험 사용자). 감사 기록은 아니오 |
| Harbor DB + 레지스트리 | PVC 2Gi + 20Gi | 이미지·서명·SBOM 소실. 배포 중인 digest 를 다시 받을 수 없다 | 이미지는 소스 재빌드로 다시 만들 수 있으나 **digest 가 바뀐다**(재현 빌드 아님). 배포 정의와 어긋난다 |
| JENKINS_HOME | PVC 8Gi | 빌드 기록·로그 소실 | Job·설정은 JCasC·프로비저너로 재생성. 기록은 아니오 (잃어도 되는 데이터) |
| Argo CD | Git + OpenBao | 없음 | 예 (§6.2) |
| 관측 (Prometheus, Loki, Tempo) | PVC | 지표·로그 이력 | 백업하지 않는다 (보관 주기 데이터, §6.5) |

결론: **반드시 지켜야 하는 것은 OpenBao 와 PostgreSQL 이다.** Harbor 는 "재빌드 가능하지만 digest 가 바뀌는" 중간 등급, Jenkins 는 선택이다.

## 4. 대상별 백업 방식

| 대상 | 1안 [제안] | 2안 | 비고 |
|---|---|---|---|
| OpenBao | 저장소를 단일 노드 **raft** 로 옮기고 `operator raft snapshot save` CronJob (6시간) | pebbledb 유지, OpenBao 를 잠시 멈추고 볼륨 백업 | 2026-11-28 사용자 선택: raft. 실행 중 pebbledb 파일 복사는 일관성을 보장하지 않는다. 스냅샷은 암호화된 상태라 unseal 키 없이는 읽을 수 없다 |
| PostgreSQL | CNPG barman-cloud 플러그인: base backup(매일) + WAL 연속 보관 | CronJob `pg_dump` (매일) | 1안은 PITR(수 분 RPO), 저장량이 WAL 만큼 늘어난다. 2안은 RPO 24시간, 저장량 최소 |
| Harbor | DB `pg_dump` → 레지스트리 파일 백업 순서 (Velero kopia) | 백업하지 않고 재빌드 (`ci-first-build.sh`) | 2안은 digest 가 바뀌므로 복구 뒤 모든 앱이 새 digest 로 재배포된다. PoC 에서는 수용 가능 |
| JENKINS_HOME | 백업하지 않음 | Velero kopia (매일) | 설정은 Git, 기록만 잃는다 |

## 5. 저장 위치 대안과 비용

### 5.1 저장량 추정

현재 PVC 사용량은 실측하지 않았다 (W4 일괄 검증 때 `df` 로 잰다). 아래는 PVC 크기 상한 기준 추정이다.

| 대상 | 1회 크기 (추정) | 보관 30일 누적 (추정) |
|---|---|---|
| OpenBao raft 스냅샷 | 10 MB 미만 | 6시간 × 30일 = 120개, 1 GB 미만 |
| PostgreSQL (1안 base + WAL) | base 수십 MB, WAL 하루 수백 MB 추정 | 수 GB |
| PostgreSQL (2안 덤프) | 수십 MB | 1~2 GB |
| Harbor 레지스트리 (kopia, 중복 제거) | 사용량만큼 (상한 20 GB) | 첫 전체 + 증분, 상한 근처 |
| 합계 | | **Harbor 제외 시 수 GB, 포함 시 10~25 GB 추정** |

### 5.2 대안 비교

| # | 위치 | 비용 | 장점 | 단점 |
|---|---|---|---|---|
| L1 | NKS 와 같은 프로젝트의 NHN Object Storage, 버킷 `telos-mgmt-kr1-backup` [제안] | 저장량(GB·월) + API 요청 + 외부 전송 과금. 공개 요금 페이지에 단가가 없어 콘솔 요금 계산기로 확인해야 한다 [미결정] | 같은 리전, S3 호환 API(SigV4, 멀티파트, path-style)라 Velero·barman-cloud 를 쓸 수 있다(§5.4) | 팀 프로젝트 비용으로 잡힌다. 프로젝트 자체 장애·삭제 때 클러스터와 함께 잃는다(같은 장애 영역). S3 API 로 버전 관리·수명 규칙을 걸 수 없다(§5.4) |
| L2 | 개인 소유 외부 S3 호환 저장소 | 사업자 요금표 | 팀 프로젝트와 분리, DNS 철수 계획(guide-site)과 같은 방향. 장애 영역이 다르다 | 인터넷 경유 전송, 외부 계정 자격 증명 관리, 사내 데이터 반출 판단 필요 |
| L3 | 클러스터 안 Cinder 볼륨 스냅샷(CSI VolumeSnapshot) | Block Storage 스냅샷 과금 | 설치가 가볍다 | 클러스터 밖 보관이 아니다. 클러스터·프로젝트를 잃으면 함께 잃는다. 스냅샷 컨트롤러 존재 실측 필요 |
| L4 | 운영자 Mac 로 주기적 내려받기 | 0 | 비용 없음 | 무인 실행 불가, 개인 장비에 비밀값 스냅샷이 쌓인다 |
| L5 | 백업하지 않음 (재생성만) | 0 | 지금 상태 그대로 | §3 의 OpenBao 키·비밀값, 감사 기록을 잃는다 |

### 5.3 비용을 줄이는 조합

비용이 걸리면 "작게 시작해서 넓히는" 조합이 있다.

| 단계 | 백업 범위 | 저장량 (추정) | 지키는 것 |
|---|---|---|---|
| 최소 [제안] | OpenBao raft 스냅샷 + PostgreSQL `pg_dump`, 보관 14일 | 1 GB 미만 | 서명 키, 비밀값, 사용자, 배포·감사 기록 |
| 중간 | 최소 + PostgreSQL WAL(PITR) | 수 GB | 위 + 분 단위 RPO |
| 전체 | 중간 + Harbor 레지스트리 + JENKINS_HOME | 10~25 GB | 위 + digest 보존, 빌드 기록 |

최소 단계는 저장량이 1 GB 미만이라 L1 을 쓰더라도 비용 대부분이 기본 요금·요청 수에서 나온다. 실제 금액은 요금표 단가를 넣어 다시 계산한다.

### 5.4 NHN Object Storage S3 호환 범위 (2026-11-28 공식 문서 확인)

출처: NHN Cloud 사용자 가이드 "AWS S3 호환 API 가이드", Object Storage 개요·릴리스 노트. 실측은 아니다 (라이브 미검증).

| 항목 | 문서 내용 | 백업 설계에 주는 영향 |
|---|---|---|
| 서명·주소 | AWS Signature V4. KR1 엔드포인트, path-style·virtual-hosted 둘 다 | Velero AWS 플러그인·barman-cloud 의 `endpointURL` + path-style 로 붙을 것으로 본다 |
| 오브젝트 API | PUT·GET·HEAD·DELETE Object, PUT Object Copy, DELETE Multiple Objects, 버킷 목록 조회 | 백업 쓰기·목록·보관 기간 삭제에 필요한 것은 있다. ListObjectsV2 는 명시가 없다(SDK 예제는 V2 호출) |
| 멀티파트 | 지원. 파트 10,000개, 최소 5 MiB. 파트는 자동 생성 버킷 `{bucket}+segments` 에 저장되며 S3 API 로 보이지 않는다 | Harbor 레지스트리처럼 큰 백업도 올라간다. segments 버킷도 컨테이너 한도(2,000)에 든다 |
| 버전 관리 | S3 API 목록에 없다. 네이티브 Object Storage API·콘솔의 `X-History-Location`(이전 버전을 보관 컨테이너로) 방식만 있다 | §7 "버전 관리로 덮어쓰기 방지" 를 S3 API 로는 못 건다. 콘솔에서 보관 컨테이너를 걸거나 아래 Object Lock 을 쓴다 |
| 수명 규칙 | S3 API 목록에 없다 | 보관 기간은 도구가 직접 지운다: Velero `ttl`, CNPG barman `retentionPolicy`, 스냅샷 CronJob 의 오래된 파일 삭제 |
| Object Lock | 지원. 모드는 `COMPLIANCE` 만 | 덮어쓰기·삭제 방지는 되지만 보관 기간 동안 누구도 못 지운다. 도구의 보관 기간 삭제와 충돌하므로 쓰려면 보관 기간을 도구 설정과 맞춘다 [미결정] |
| 서버측 암호화 | 문서에 없다 | PostgreSQL 덤프는 올리기 전에 암호화한다(§7) |
| 요청 한도 | 계정당 초당 읽기 5,000·쓰기 500 | 백업 규모에서 문제 없다 |
| 자격 증명 | EC2 형식 S3 API 자격 증명(액세스·시크릿 키)을 따로 발급 | 발급 범위(프로젝트·사용자)는 "S3 API 자격 증명" 문서에서 확인한다 [미결정] |

## 6. 복구 순서 (R4 구체화)

```mermaid
flowchart LR
    I["1. 격리: Jenkins 빌드 중지, Argo CD 자동 동기화 중지"] --> C["2. 부트스트랩 P1~P2 (인증서, 솔버는 GHCR 이미지)"]
    C --> P["3. PostgreSQL 복구 (CNPG bootstrap.recovery 또는 덤프 적재)"]
    P --> B["4. OpenBao raft 스냅샷 복원, unseal"]
    B --> H["5. Harbor DB 복원 후 레지스트리 복원 (전체 단계만)"]
    H --> R["6. 나머지 부트스트랩, 클러스터 Secret 재생성"]
    R --> V["7. 읽기 확인: Alpha 연결, 리비전 비교"]
    V --> T["8. 시험 배포 1건 통과 뒤 재개"]
```

- 복구 때는 OpenBao·ESO 가 아직 없다. 저장소 접근 키와 unseal 키를 운영자 `$HOME/.telos/nhncloud/` (0600)에 둔다. 두 가지를 같은 파일에 두지 않는다.
- OpenBao 를 복구하면 Transit 키가 보존되어 기존 서명이 그대로 검증된다. 이것이 솔버 어드미션 서명 검증(계획 S-D2)을 다시 판단할 조건이다.

## 7. 보안 체크

- 버킷은 비공개, 백업 전용 자격 증명(쓰기·목록만, 삭제는 수명 규칙에 맡김)을 쓴다.
- 자격 증명이 새어도 기존 백업을 덮어쓰거나 지울 수 없게 한다. NHN Object Storage 는 S3 API 로 버전 관리를 걸 수 없으므로(§5.4) 콘솔의 이전 버전 보관 컨테이너 또는 Object Lock(`COMPLIANCE`, 보관 기간을 도구 보관 기간과 같게) 중 하나를 쓴다 [미결정].
- OpenBao 스냅샷은 unseal 키 없이 읽을 수 없지만 키와 같은 위치에 두지 않는다.
- PostgreSQL 덤프는 평문이다. S3 API 문서에 서버측 암호화가 없으므로(§5.4) 덤프를 암호화해 올린다 (barman-cloud 는 클라이언트 측 암호화 옵션을 쓰고, `pg_dump` 는 age 등으로 암호화한 뒤 올린다) [제안].

## 8. 결정할 것 (사용자 검토)

| # | 질문 | 권장 |
|---|---|---|
| R-1 | 백업 범위 단계 (최소·중간·전체) | 최소부터 |
| R-2 | 저장 위치 (L1~L5) | L1. 단가 확인 뒤 월 비용이 기준 이하일 때 |
| R-3 | 비용 기준 (월 얼마까지 허용) | 사용자가 정한다. 단가는 공개 요금 페이지에 없어 콘솔 요금 계산기로 §5.1 저장량을 넣어 본다 |
| R-6 | 덮어쓰기·삭제 방지 방식 (콘솔 이전 버전 보관, Object Lock, 없음) | 최소 단계는 Object Lock 없이 시작하고 백업 전용 키 권한을 좁힌다 |
| R-4 | OpenBao raft 이전을 백업과 따로 먼저 할지 | 백업 구현 때 함께 (이전만 먼저 해도 이득이 없다) |
| R-5 | 복구 시험 시점 | W4 일괄 검증 또는 백업 구현 직후 |

## 9. 확인 필요 (라이브 미검증)

- NHN Cloud Object Storage 단가(저장량, 요청 수, 전송량)와 무료 구간. 공개 요금 페이지(`nhncloud.com/kr/pricing`)에는 Object Storage 단가 표가 없다(2026-11-28 확인). 콘솔 요금 계산기에서 확인한다.
- S3 호환 범위는 §5.4 에 문서 기준으로 정리했다. Velero AWS 플러그인과 barman-cloud 가 실제로 붙는지, ListObjectsV2 가 되는지는 실측이 필요하다.
- NKS 에 CSI 스냅샷 컨트롤러가 있는지 (L3 를 검토할 때만).
- 현재 PVC 실제 사용량.

참고: NHN Cloud Object Storage S3 호환 API 가이드 (https://docs.nhncloud.com/ko/Storage/Object%20Storage/ko/s3-api-guide/). S3 API 자격 증명(EC2 형태)을 따로 발급해야 한다.
