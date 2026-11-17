# 검토: 남은 미결정 사항 정리 (5단계 착수 시점)

- 날짜: 2026-11-17
- 상태: 결정 (2026-11-17). 아래 §6 결과를 design.md 와 ADR 0016·0020 에 옮겼다.
- 관련: design.md §2.3, §3.3.3, §3.5.1, §3.8, §3.12.2, §3.13.6, §3.13.7, §3.13.9, §3.13.10, §3.16.4, §6.4, §8.2, ADR 0016·0017
- 표기: `[제안]`, `[미결정]`, `(라이브 미검증)` 은 design.md §2.1 규약을 따른다.

## 1. 목적

ADR 0016~0019 로 5단계 선행 결정을 마친 뒤, design.md 에 남은 `[미결정]` 전부를 다시 보고 다음 셋으로 나눈다.

- **지금 결정**: 5단계 묶음 착수 전에 정해야 하고, 판단 근거가 이미 있다.
- **해당 시점에 결정**: 실측이나 대상 환경이 있어야 정할 수 있다. 결정 시점과 판단 입력을 고정한다.
- **정리**: 본문에서 이미 정해졌는데 미결정 목록에 남은 것.

## 2. 전체 목록 (2026-11-17)

```mermaid
flowchart LR
    Now["지금 결정 (5단계 착수 전)"]
    Later["해당 시점에 결정"]
    Clean["정리 (이미 결정됨)"]
    Now --> N1["E7 cosign 서명 경로"]
    Now --> N2["OpenBao 자동 실행 신원"]
    Now --> N3["SBOM 형식, 취약점 차단 기준"]
    Now --> N4["토큰 회전 주기, 감사 기록 보관"]
    Later --> L1["5-2 이후: 일회성 Job 훅"]
    Later --> L2["6단계: 동시 빌드, 선택 역할 구현체, kubectl 규칙"]
    Later --> L3["6-5: 환경별 승인, RTO·RPO"]
    Later --> L4["대상 환경: 배포판, Terraform 백엔드, Harbor 저장소"]
    Clean --> C1["플랫폼 애드온 설치 주체"]
    Clean --> C2["서비스 메시"]
```

## 3. 지금 결정

### 3.1 E7 cosign 서명 호출 경로 (5-2)

| 안 | 동작 | 장점 | 비용 |
|---|---|---|---|
| A. Controller 대행 서명 | trusted 라이브러리가 cosign 페이로드(digest 포함)를 만들고, Controller 신원으로 OpenBao Transit `sign` 을 호출해 서명을 받은 뒤 게시 컨테이너에서 `cosign attach signature` 로 레지스트리에 붙인다 | 서명 대상 digest 를 trusted 코드가 정한다. Agent 에 OpenBao 자격 증명이 전혀 가지 않는다(ADR 0016 "Agent 는 OpenBao 인증 수단 없음" 유지). 빌드 네임스페이스 → OpenBao 경로를 닫을 수 있다 | 페이로드 생성, Transit 서명 형식 변환(`vault:v1:` 접두사 제거, 해시 알고리즘 일치), `attach` 흐름을 실측해야 한다 |
| B. 단기 child token | Controller 가 테넌트 키 `sign` 만 가능한 child token(TTL 5분, 사용 횟수 제한)을 만들어 0600 파일로 넘기고, cosign 이 `hashivault://` KMS 로 직접 서명한다 | cosign 기본 기능만 쓴다 | Agent → OpenBao 경로가 필요하다. 토큰이 살아 있는 동안 게시 컨테이너 안에서 임의 페이로드에 테넌트 키로 서명할 수 있다 |

권장 [제안]: **A 를 기본 방향으로 정하고 5-2 에서 실측으로 확정**한다. 실측이 실패하면 B 로 내려가되 TTL·사용 횟수·정책 범위를 ADR 0016 에 보완한다.

### 3.2 OpenBao 자동 실행 신원 (5-3 이후)

문제: Keycloak 이후 운영자는 OIDC 로 OpenBao 에 들어오지만, ADR 0017 에서 사람의 최대 수준을 `operate` 로 정했다. Ansible 기반 설정은 인증 마운트·정책을 바꾸는 `configure` 다. 운영자 세션으로 Ansible 을 돌리면 규칙이 깨진다.

| 안 | 동작 | 판단 |
|---|---|---|
| A. 운영자 OIDC 로 실행 | 운영자 정책에 `configure` 를 넣는다 | ADR 0017 결정 2 위반 |
| B. 장기 관리자 토큰 보관 | `telos-bootstrap` 같은 토큰을 계속 둔다 | Runbook R5 의 폐기 원칙 위반, 장기 비밀 |
| C. AppRole + 실행마다 secret_id | 역할 `telos-ansible`(정책 = 기반 설정 범위). role_id 는 비밀이 아니므로 설정에 두고, secret_id 는 **운영자가 실행 직전에 발급**(TTL 15분, 1회 사용). 발급 권한(`auth/approle/role/telos-ansible/secret-id` 쓰기)만 `telos-operators` 의 `operate` 동작으로 준다 | 사람은 "기반 설정 실행" 이라는 `operate` 동작만 하고, `configure` 는 기계 신원이 한다. 발급자가 감사 기록에 남는다. ADR 0016 이 남겨 둔 "클러스터 밖 자동화는 AppRole" 조건과 맞는다 |
| D. 클러스터 안 Job 으로 실행 | Ansible 을 Management 안 Job 으로 돌리고 JWT 역할을 준다 | 로컬 프로필의 `make configure`(Mac 에서 실행) 흐름을 바꿔야 한다. 대상 환경에서 무인 재실행이 필요해지면 다시 본다 |

권장 [제안]: **C**. 다른 도구의 관리자 자격 증명도 Ansible 이 이 AppRole 토큰으로 OpenBao 에서 읽는다(ADR 0017 P5).

### 3.3 SBOM 형식과 취약점 차단 기준 (5-2)

| 항목 | 권장 [제안] | 근거 |
|---|---|---|
| SBOM 형식 | CycloneDX JSON. 빌드에서 생성해 cosign attestation(`--type cyclonedx`)으로 이미지 digest 에 붙인다 | Kyverno `verifyImages` 의 attestation 조건과 Trivy·Harbor 가 모두 읽는다. 생성 도구(Syft, Trivy)는 5-2 에서 빌드 시간·메모리로 고른다 |
| 차단 기준 | Alpha: 차단 없음, 스캔 결과 표시만. Beta·Prod: Critical 차단 + 프로젝트별 CVE 허용 목록(만료일 필수, PR 로만 변경). 수치 확정은 6-5 | 로컬 프로필은 메모리 때문에 Harbor Trivy 가 꺼져 있다. Alpha 를 차단하면 기반 이미지 CVE 때문에 배포가 계속 막힌다 |

### 3.4 토큰 회전 주기와 감사 기록 보관

| 대상 | 현재 | 권장 [제안] |
|---|---|---|
| Argo CD 대상 클러스터 토큰 (`argocd-deployer`) | 720시간, 20일마다 수동 재발급 | 5단계: 그대로(원본만 OpenBao 로). 6-1 에서 OpenBao Kubernetes secrets engine + ESO 갱신으로 자동화하고 TTL 24시간 |
| Harbor 테넌트 robot | 90일 (`duration: 90`) | 유지. 5-4 부터 프로비저너가 만료 14일 전에 회전 |
| GitHub App 설치 토큰 | 1시간 (GitHub 고정) | 해당 없음 |
| OpenBao 머신 토큰 | ESO projected 토큰 10분, 로그인 토큰 TTL 10분 | 유지 (ADR 0016) |
| 도구 break-glass 비밀번호 | 미정 | 꺼낼 때마다 사용 후 회전, 평시 회전 180일 |
| 감사 기록 보관 | "1년 제안" | **1년** [확정 후보]. 원본은 별도 저장소, Loki 사본은 30일(§3.13.9) |

## 4. 해당 시점에 결정

| 항목 | 결정 시점 | 판단 입력 |
|---|---|---|
| 일회성 Job·DB 마이그레이션 훅 (표준 앱 차트) | 상태 있는 첫 앱이 들어올 때 | 마이그레이션 실패 시 롤백 방식, Argo CD hook 순서 |
| 동시 빌드 한도·가용성 | 캐시 0기 측정 후, 6-2 | 빌드 단계별 시간, 메모리 최고치 |
| 선택 역할 구현체 (`package-repository`, `code-quality`) | 6-2 | Nexus CE 사용량 상한(공식 문서 확인), SonarQube 에디션별 PR 분석 범위, 메모리 |
| 운영자 kubectl 직접 접근 규칙 | 6-5 (kubectl OIDC 도입과 함께) | design.md §3.13.6 표 |
| 환경별 승인, Prod 자동 동기화·prune, RTO·RPO | 6-5 | 배포 속도, 감사, 장애 영향 범위 |
| 대상 환경 배포판, Terraform 백엔드, Harbor 저장소·볼륨 | 대상 환경 확정 시 | 운영 주체, 네트워크, 스토리지 |

## 5. 정리

| 항목 | 현황 | 조치 |
|---|---|---|
| 플랫폼 애드온 설치 주체 | §3.3.2 에서 1안 [확정] (4단계) | §8.2 행 삭제 |
| 서비스 메시 (Istio) | §8.2 에 "지금은 도입하지 않는다" 와 도입 조건이 이미 있다 | [확정]: 도입하지 않음, 재검토 조건 유지. §2.3 미결정 목록에서 뺀다 |

## 6. 결정 (2026-11-17)

| 항목 | 결정 |
|---|---|
| E7 cosign 서명 경로 | Controller 대행 서명을 방향으로 [확정]. 5-2 실측으로 세부 확정, 실패 시 단기 child token |
| OpenBao 자동 실행 신원 | AppRole `telos-ansible` + 실행마다 secret_id (ADR 0020) |
| SBOM, 취약점 차단 | CycloneDX attestation. 취약점 스캐너(Trivy)는 별도로 구축하고(시점 미정), 구축 전에는 스캔·차단 없음. 구축 후 Alpha 표시만, Beta·Prod Critical 차단 + 만료일 CVE 허용 목록(수치 6-5). SBOM 생성은 스캐너와 독립적으로 동작해야 한다 |
| 토큰 회전 | 권장안대로 확정 (§3.4) |
| 감사 기록 보관 | 1년 |
| 플랫폼 애드온 설치 주체 | §8.2 행 삭제 (§3.3.2 1안 [확정]) |
| 서비스 메시 | 이번에는 확정하지 않음. §8.2 의 미결정 행과 도입 조건을 유지 |
