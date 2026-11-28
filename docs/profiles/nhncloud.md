# nhncloud 프로필 실측 (NHN Cloud NKS)

## 목적

nhncloud 프로필(ADR 0024·0025, 대상 환경)의 노드 구성, 메모리 예산, 실측값을 남긴다. 2026-11-25 부터 시험·검증은 이 프로필에서만 한다(로컬 프로필은 더 진행하지 않는다). 클러스터·FIP 는 Terraform(`make tf-*`)이 만든다.

## 토폴로지

```mermaid
flowchart LR
    subgraph mgmt ["mgmt-kr1 (Management)"]
        P["플랫폼 워커 3대 (workload=platform)"]
        B["빌드 노드 1대 (workload=ci-build, taint dedicated)"]
        OPS["ops Gateway (NHN LB)"]
        OBS["Prometheus·Loki·Grafana"]
    end
    subgraph alpha ["alpha-kr1 (대상)"]
        A["워커 1대"]
        AL["Alloy·kube-state-metrics·node-exporter"]
    end
    AL -->|"ingest.ops (basicAuth) remote write·Loki push"| OPS
    OPS --> OBS
```

| 클러스터 | 노드 | vCPU | 메모리 | 라벨 |
|---|---|---|---|---|
| mgmt-kr1 | default-worker ×3 | 4 | 8 GiB | `workload=platform` |
| mgmt-kr1 | ci-build ×1 | 8 | 16 GiB | `workload=ci-build`, taint `dedicated=ci-build:NoSchedule` |
| alpha-kr1 | default-worker ×1 | 2 | 4 GiB | 없음 |

Kubernetes v1.34.3, amd64, 기본 StorageClass `cinder-csi`(블록, `WaitForFirstConsumer`).

주소 대역: 두 클러스터 모두 NKS 기본값 Pod `10.100.0.0/16`(Calico IPPool), Service `10.254.0.0/16` 이다. 겹치지만 클러스터 안에서만 쓰여 예외로 둔다 (design.md §6.1, 인벤토리 `addressOverlap: cluster-internal-only`, `make verify-stage1` 은 WARN 으로 남긴다).

## 메모리 예산 (2026-11-25 실측, 관측 1차 포함)

| 대상 | 사용 | requests | 메모 |
|---|---|---|---|
| mgmt-kr1 플랫폼 워커 3대 합계 | 14.6 GiB / 24 GiB (51%, 68%, 63%) | 8.0 GiB | 관측 전 12.1 GiB |
| mgmt-kr1 관측(`telos-observability`) | 2.2 GiB | 2.3 GiB | Prometheus 약 0.45 GiB 에서 시작해 대상이 늘며 증가. Alloy DaemonSet 4개 포함 |
| mgmt-kr1 Harbor Trivy·exporter | 76 MiB (대기 시) | 256 MiB + | 스캔 중에는 더 쓴다 (limit 1 GiB) |
| alpha-kr1 노드 | 2.8 GiB / 3.8 GiB (71%) | 1.8 GiB | 관측 전 2.4 GiB (62%) |
| alpha-kr1 수집기 3종 | 256 MiB | 234 MiB | Alloy 221 MiB (limit 320 MiB), kube-state-metrics 22 MiB, node-exporter 16 MiB |

- alpha 노드 판단(2026-11-25): 증설하지 않는다. 빌드는 Management 에서만 돌고 alpha 는 테넌트 앱 2개와 애드온뿐이다. 노드 사용률이 80% 를 넘거나 앱이 늘면 Terraform 노드 증설을 plan 으로 보여 결정받는다.
- Alloy 가 limit 에 가까워지면(로그 양 증가) 먼저 수집 범위(네임스페이스)를 좁히고, 그다음 limit 을 올린다.

## 실측 기록

| 날짜 | 항목 | 값 |
|---|---|---|
| 2026-11-28 | W4 재설치 (계획 infra-solver-backup-drift) | 클러스터 안 정리(두 클러스터 각 3~4분, 인증서 ops·public 보존) → `make bootstrap` 30분 failed=0 → `make provision` 첫 빌드 6건 + 솔버 1건. 빌드 시간: portal-api 7.2분, portal-web 15.4분, 솔버 12.4분, 샘플·prove 3분대. Argo CD 40개(prove-connect 1개 앱 불일치로 Unknown) |
| 2026-11-28 | W4 검증 | `make verify-all` (bootstrap 토큰 폐기 뒤) PASS 395, FAIL 0, 약 25분. AppRole configure 480 작업 changed=0 |
| 2026-11-28 | 애드온 드리프트 점검 | alpha-kr1 오브젝트 229개, 클러스터 안 1회 8초, 경보는 마지막 성공 + 21분(07:09:53Z)에 발생하고 다음 성공 직후(07:30:29Z) 해제 |
| 2026-11-28 | Terraform 드리프트 | `make tf-drift` 두 env 각 1분 안쪽, "기록만"(CCM FIP 연결 `port_id`·`fixed_ip`, 클러스터 상태 필드) |
| 2026-11-26 | 무개입 재구축 3회차 (관측 2차 포함) | 정리 → `make bootstrap` 20분 → `make provision` 1분 → 첫 빌드 4건 배포까지 9분, Argo CD 33/33 Synced/Healthy(Tempo 추가). 두 번째 실행: provision 첫 빌드 0건, bootstrap changed=1(Gateway API CRD server-side 적용의 알려진 거짓 변경). `make verify-all` PASS 326 / FAIL 0 (22분, verify-observe 32) |
| 2026-11-26 | 관측 2차 차트 | grafana-community/tempo 3.2.1 (Tempo 3.1.1), Alertmanager 는 kube-prometheus-stack 93.1.1 내장, 표준 앱 차트 telos-app 0.3.1, 샘플 앱 Spring Boot 4.1.2 `spring-boot-starter-opentelemetry`, promtool 3.16.0 (verify-observe) |
| 2026-11-26 | 관측 2차 메모리 (재구축 직후) | mgmt-kr1 워커 54~60%(각 8 GiB 중 4.3~4.8 GiB), Tempo 281Mi, Alertmanager 41Mi, Alloy 97~125Mi(limit 384Mi), Prometheus 954Mi. alpha-kr1 노드 69%(2710Mi), Alloy 210Mi(limit 400Mi), OTel 계측 샘플 앱 172Mi |
| 2026-11-25 | 관측 차트 | prometheus-operator-crds 33.0.1, kube-prometheus-stack 93.1.1 (Prometheus v3.16.0), grafana/loki 7.6.0 (이미지 3.6.11), grafana-community/grafana 14.4.1 (13.3.1), grafana/alloy 1.15.0 (v1.21.3), kube-state-metrics 9.0.0, prometheus-node-exporter 5.0.0 |
| 2026-11-25 | Prometheus 수집 대상 | mgmt 31개 전부 up (도구 메트릭 포함: Argo CD 4, Harbor 4, Jenkins 1, Keycloak 1), alpha 는 remote write (kubelet·cAdvisor·node-exporter·kube-state-metrics) |
| 2026-11-25 | 수집 호스트 | 인증 없음·잘못된 비밀번호 401, `/api/v1/write`·`/loki/api/v1/push` 외 경로 404 |
| 2026-11-25 | Loki 첫 수집 | 노드의 과거 로그 일부가 `reject_old_samples_max_age`(168h) 밖이거나 스트림 순서보다 오래돼 400 으로 한 번 버려진다. 이후 없음 |
| 2026-11-25 | Harbor Trivy 스캔 | 샘플 앱 이미지(index) 약 70초, 취약점 79개 (Low 5, Medium 74). DB 는 `mirror.gcr.io/aquasec/trivy-db:2` 에서 받는다. cosign attestation(`.att`) 은 스캔 실패(`invalid tar header`)로 표시된다 |
| 2026-11-25 | Harbor 프로젝트 메타데이터 API (v2.16.0) | 없는 키 PUT 은 200 이지만 바뀌지 않는다, 있는 키 POST 는 409 |
| 2026-11-26 | 무개입 재구축 2회차 (관측 포함) | 정리 5분 → `make bootstrap` 21분(failed=0) → `make provision` 1분 → 첫 빌드 4건·배포 16분. Argo CD 32/32 Synced/Healthy. Let's Encrypt 인증서 Secret 2개만 보존(같은 이름 묶음 발급 한도) |
| 2026-11-26 | 두 번째 실행 | provision 7건 `changed=false`·첫 빌드 0, bootstrap `changed=1` 은 alpha Gateway CRD server-side apply 의 보고뿐(generation·적용 시각 그대로) |
| 2026-11-26 | `make verify-all` | stage1 20, stage2 30, tenancy 28, stage3 30, stage4 27, provisioner-identity 71, portal-identity 59, provisioner 29. 합계 PASS 294 / FAIL 0, 27분 |
| 2026-11-26 | 관측 신호 (재구축 직후) | Prometheus 대상 mgmt 41·alpha 4 모두 up, Loki 두 클러스터 로그, Grafana 302(SSO), 수집 호스트 인증 없이 401 |
