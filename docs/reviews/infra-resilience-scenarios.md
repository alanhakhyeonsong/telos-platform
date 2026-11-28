# 인프라 장애 시나리오 점검: 빌드 노드 종료, OpenBao 장애, 제어 평면·네트워크 분할, 관측 저장소

- 작성: 2026-11-28. 상태: [미결정] 점검만 했다. 각 항목은 별도 계획으로 열 때 이 문서에서 출발한다
- 대상 프로필: `nhncloud` (NKS `mgmt-kr1`, `alpha-kr1`)
- 같이 볼 문서: design.md §5(장애 표), §6.2(백업), §6.6(관리 평면 장애 원칙), Runbook R4·R5, `docs/reviews/management-backup-restore.md`(W2)
- Terraform state 와 실제 인프라의 드리프트는 이 문서가 아니라 design.md §6.4 "인프라 자원(Terraform)" 에서 처리했다 (2026-11-28, `make tf-drift`)

## 목적

운영 중 나올 질문 네 가지에 대해 지금 설계·구현이 어디까지 답하는지, 무엇이 비어 있는지를 한곳에 둔다. 해결안은 후보만 적고 결정은 하지 않는다.

## 요약

| # | 질문 | 지금 답할 수 있는 것 | 빈 곳 |
|---|---|---|---|
| Q1 | Jenkins 빌드 중 워커 노드가 종료되면 | 빌드는 실패로 끝나고 사람이 다시 돌린다. 게시 단계는 다시 돌려도 중복 게시가 없다 | 자동 재시도 없음, ci-build 노드 1대(대체 노드 없음), Controller PVC 백업 미구체 |
| Q2 | OpenBao 장애일 때 새 Pod 가 뜨는가 | ESO 로 받은 Secret 은 남으므로 대부분 뜬다(추론, 미시험). 서명 검증은 공개키를 정책에 두어 OpenBao 가 필요 없다 | 프로비저너·Jenkins 게시는 직접 호출이라 멈춘다. 단일 인스턴스, 수동 unseal, 장애 표에 행 없음 |
| Q3 | etcd 장애·네트워크 분할 | "Management 장애는 새 빌드·배포만 멈추고 실행 중 워크로드는 그대로" 원칙과 R4 복구 순서 | 분할 중 alpha 의 새 Pod 가 서명 조회(mgmt Harbor) 실패로 모두 거부될 수 있다. 웹훅 장애 영향, Alloy 버퍼, RTO·RPO 수치 없음 |
| Q4 | 관측 도구 선정 이유, 볼륨·NAS, 고객사 납품 제약 | 선정 이유는 ADR 0029·0030. 저장은 전부 블록 PVC(RWO) 단일 replica | NAS(RWX) 판단 기준, 객체 저장소 전환 조건의 수치, 폐쇄망·고객사 스토리지 제약 시나리오 |

```mermaid
flowchart LR
    subgraph mgmt ["mgmt-kr1"]
        Harbor["Harbor (이미지·서명)"]
        Bao["OpenBao (단일, 수동 unseal)"]
        Jenkins["Jenkins Controller (PVC RWO)"]
        Obs["Prometheus · Loki · Tempo (PVC RWO)"]
        Prov["프로비저너"]
    end
    subgraph alpha ["alpha-kr1"]
        Kyv["Kyverno 서명 검증 (failurePolicy Fail)"]
        ESO["ESO"]
        Alloy["Alloy"]
        App["테넌트 Pod"]
    end
    Agent["빌드 Agent Pod (ci-build 노드 1대)"]
    Jenkins -->|"Agent 생성"| Agent
    Jenkins -->|"JWT 로그인, Transit 서명"| Bao
    Prov -->|"JWT 로그인"| Bao
    App -->|"어드미션"| Kyv
    Kyv -->|"서명 조회 (분할 시 실패)"| Harbor
    ESO -->|"openbao.ops (분할 시 갱신만 실패)"| Bao
    Alloy -->|"ingest.ops (분할 시 버퍼)"| Obs
```

## Q1. 빌드 중 워커 노드 종료

**현재**
- Agent Pod 설정: `podRetention: Never`, `idleMinutes: 0`, `containerCap: 1`, ci-build 노드 toleration (`telos-gitops/clusters/mgmt-kr1/jenkins/values.yaml`).
- ci-build 노드그룹은 1대다(m2.c8m16, `terraform.tfvars`). 노드가 사라지면 새 Agent 는 노드가 돌아올 때까지 Pending 이다.
- 파이프라인에는 `timeout 30분` 만 있다. `retry(conditions: [kubernetesAgent(), nonresumable()])` 같은 노드 상실 재시도는 없다 (`pipeline-library/vars/telosPipeline.groovy`).
- 장애 표의 처리: "노드 복구 뒤 같은 SHA 로 다시 실행, 중복 게시 없음" (design.md §5).
- 다시 돌릴 때: 빌드 태그에 시각이 들어가 새 태그가 붙는다. Harbor 태그는 불변이지만 같은 digest 에 같은 태그 재게시는 성공한다(ADR 0013). GitOps 게시(`publish.sh`)는 같은 SHA·digest 면 할 일 없음, 순서 역전은 생략, push 거부는 3회 다시 시도한다.
- Controller: PVC 8Gi, 기본 StorageClass(cinder 블록, RWO). JENKINS_HOME 백업은 W2 문서 범위다.

**빈 곳과 후보**
| 빈 곳 | 후보 | 고려할 점 |
|---|---|---|
| 노드 상실 자동 재시도 | `telosPipeline` 의 Agent 블록을 `retry(count: 2, conditions: [kubernetesAgent(), nonresumable()])` 로 감싼다 | 게시·서명 단계가 재시도에 안전한지(위 멱등성) 시험. 실제 코드 실패는 재시도하지 않아야 한다 |
| 대체 노드 없음 | ci-build 노드그룹 2대, 또는 platform 노드에 낮은 우선순위로 빌드 허용(PriorityClass, 캐시 3기 6-2) | 비용. 빌드 캐시(BuildKit)가 노드 로컬이라 다른 노드에서는 콜드 빌드 |
| Controller 재시작 중 빌드 | Controller 가 재시작되면 실행 중 빌드는 끊긴다(Durable 하지 않은 단계) | 재시작 시점 제어(업그레이드 창), 끊긴 빌드 재실행 절차를 Runbook 에 |
| 서명 중복 | 같은 digest 를 다시 서명하면 서명이 쌓이는지 | cosign 은 같은 페이로드면 레이어를 합친다(확인 필요). 검증에는 영향 없음 |

## Q2. OpenBao 장애와 새 Pod 기동

**현재**
- OpenBao: standalone 1개, 저장소 PVC 2Gi, injector·CSI 끔, 앱 비밀값은 ESO 만 (`telos-gitops/clusters/mgmt-kr1/openbao/values.yaml`). 재시작하면 봉인되고 unseal 은 수동이다(`make configure`, R5).
- ESO: `refreshInterval: 1h`, `creationPolicy: Owner`, `deletionPolicy: Retain`. 갱신이 실패해도 이미 만든 Secret 은 지우지 않는 것이 ESO 동작이다. 그래서 Keycloak·Grafana·Jenkins OIDC 처럼 Secret 을 읽는 Pod 는 새로 떠도 된다 (추론, 시험 안 함).
- 직접 호출하는 경로는 멈춘다.
  - 프로비저너: JWT 로그인 실패 → readiness 실패 → 팀 설정·대조 중단(이미 만든 도구 상태는 영향 없음).
  - Jenkins 보호 브랜치 빌드: 게시 자격 증명 조회와 Transit 서명이 실패 → 게시 실패. 빌드·시험 단계는 돈다.
  - alpha ESO: `openbao.ops` 경유 갱신 실패, 기존 Secret 은 남음.
- 어드미션 서명 검증: 공개키를 정책 `attestors` 에 두므로 OpenBao 가 필요 없다(ADR 0027). 키 회전은 프로비저너가 맞춘다.

**빈 곳과 후보**
| 빈 곳 | 후보 | 고려할 점 |
|---|---|---|
| 장애 표에 OpenBao 행 없음 | design.md §5 에 "OpenBao 봉인·중단" 행: 영향(게시·서명·프로비저너·비밀값 갱신), 감지(경보), 처리(unseal R5) | 경보 규칙이 지금 있는지 확인 |
| 단일 인스턴스·수동 unseal | raft 3개 HA, auto-unseal(KMS 또는 Transit) | NHN Cloud KMS(SKM) 지원 여부. auto-unseal 키를 어디 두는지가 다시 신뢰 문제 |
| Secret 유지 동작 미검증 | W4 또는 별도 시험: OpenBao 를 0 replica 로 내리고 ESO 를 쓰는 Pod 재시작 | 시험 중 게시가 멈춘다. 시간대 조율 |
| 새 테넌트·새 Secret | 장애 중 새 ExternalSecret 은 Ready 가 되지 않아 그 앱은 못 뜬다 | 운영 공지 수준인지 결정 |

## Q3. 제어 평면(etcd) 장애와 네트워크 분할

**현재**
- NKS 제어 평면(etcd 포함)은 관리형이다. etcd 는 scrape 하지 않는다(design.md §6.5). API 서버가 멈추면 실행 중 Pod 는 계속 돌고(kubelet), 스케줄·재시작·설정 변경·어드미션이 멈춘다. 이것은 Kubernetes 일반 동작이고 Telos 문서에는 적혀 있지 않다.
- 원칙: Management 장애는 새 빌드·배포만 멈추고 대상 워크로드는 그대로 둔다, 대상 클러스터 하나가 끊기면 그 클러스터 작업만 멈춘다(design.md §6.6). 장애 표에 "Alpha API 단절 → Alpha 동기화만 멈춤, 자동 failover 없음" 이 있다.
- 분할 때 걸리는 의존성
  - alpha Kyverno 서명 검증은 `failurePolicy: Fail` 이고 서명을 mgmt Harbor 에서 읽는다. Harbor 에 닿지 못해 Pod 가 거부된 실측이 있다(lessons-log). 분할 중에는 alpha 의 **새 Pod·재스케줄이 모두 거부**될 수 있다. 노드 장애가 겹치면 실행 중 워크로드도 다시 뜨지 못한다.
  - 이미지 pull 도 mgmt Harbor 다. 노드에 캐시된 이미지만 뜬다.
  - alpha Alloy 는 `ingest.ops` 로 보낸다. 끊기면 메모리 버퍼가 차고 넘치면 버린다(ADR 0030 은 버퍼 80% 증설 기준만 있음).
  - ESO 갱신 실패, 기존 Secret 유지(Q2).

**빈 곳과 후보**
| 빈 곳 | 후보 | 고려할 점 |
|---|---|---|
| 분할 중 alpha 새 Pod 전부 거부 | Kyverno 검증 결과 캐시 시간 확인·조정, 서명 조회 실패 시 정책(Fail 유지가 보안상 기본), 이미 검증한 digest 허용 | Fail 을 Ignore 로 바꾸면 분할을 이용한 우회가 된다. 보안과 가용성의 교환이라 ADR 감 |
| 이미지 pull 경로 | alpha 에 pull-through 캐시(Harbor 복제 또는 레지스트리 미러) | 6-2 캐시 3기와 묶을 수 있다. 비용 |
| 웹훅 장애 영향 | cert-manager·ESO·Kyverno 웹훅의 failurePolicy 와 replicas 표 | Kyverno alpha `replicas: 1` 은 Kyverno 자체 장애가 곧 alpha 배포 중단 |
| Alloy 유실 | WAL 영속(PVC)·디스크 버퍼, 유실 허용치 | 대상 클러스터에 상태를 두지 않는 원칙과 충돌 |
| RTO·RPO 수치 | §3.17 Beta·Prod 선행 조건에서 정한다 | 지금은 수치 없음이 명시돼 있다 |

## Q4. 관측 도구 선정, 볼륨·NAS, 고객사 납품 제약

**현재**
- 선정: ADR 0029(Prometheus, Loki SingleBinary, Grafana, Alloy), ADR 0030(Tempo 단일 바이너리, Alertmanager). Mimir·객체 저장소는 "클러스터 2~3개 규모에 불필요" 로 뺐고 재검토 조건이 있다.
- 저장(모두 mgmt-kr1, StorageClass 지정 없음 → 기본 cinder 블록 RWO, 단일 replica)

  | 구성 요소 | 저장소 | 보관 |
  |---|---|---|
  | Prometheus | PVC 20Gi | 30일, 16 GB 상한 |
  | Loki | filesystem PVC 20Gi (`whenDeleted: Retain`) | 720h |
  | Tempo | PVC 10Gi | 720h |
  | Grafana | 없음(대시보드는 Git) | - |

- NFS CSI(`enable_nfs_csi`)는 기본 꺼짐, "RWX 가 필요할 때만". 관측 데이터 백업은 ADR 0029 에서 뺐다. 블록 볼륨은 노드 장애 때 다른 노드에서 바로 열 수 없다고 design.md §6.2 가 적고 있다.

**설명할 때의 요지 (현재 결정 기준)**
- 블록(RWO)을 쓰는 이유: Prometheus TSDB·Loki·Tempo 는 단일 쓰기 프로세스가 로컬 파일시스템을 전제로 하고, NFS 위 TSDB 는 Prometheus 문서가 지원하지 않는다. NAS 는 RWX 가 필요한 곳(공유 캐시 등)만.
- 확장 경로: 규모가 커지면 Loki·Tempo 는 객체 저장소(S3 호환) 백엔드, 메트릭은 Mimir 또는 Thanos. 그때 PVC 는 캐시·WAL 용으로 줄어든다.

**빈 곳과 후보**
| 빈 곳 | 후보 | 고려할 점 |
|---|---|---|
| 객체 저장소 전환 조건의 수치 | 로그 일일 수집량, 보관 기간, PVC 사용률 기준(예: 70%) | NHN Object Storage S3 호환 범위(W2 문서 §5.4) |
| 노드 장애 시 관측 공백 | cinder 볼륨 재부착 시간 실측, 또는 replica·객체 저장소 | 관측 공백 허용치 |
| 고객사 납품 시나리오 | 폐쇄망(이미지·차트 반입, Harbor 복제), 고객 스토리지 종류(블록만, NAS 만, 객체 저장소 없음), 보관 기간 규정(로그 1년 등), 외부 알림 채널 없음 | 고객사 테넌트·납품은 ADR 0019 재검토 조건. 별도 ADR 로 "스토리지 유형별 관측 배치표" 를 두는 안 |
| NAS 만 있는 고객 | Loki·Tempo 는 NAS 위 filesystem 가능하나 성능·잠금 문제, Prometheus 는 비권장 → 고객 블록 볼륨 요구 또는 MinIO 등 객체 저장소 동반 납품 | 납품 범위와 지원 책임 |
| 공공사업 NAS 증설 통제 | 아래 "공공사업 납품 때 NAS 제약" | 용량이 고정이라는 전제로 설계 |

**공공사업 납품 때 NAS 제약 (2026-11-28 사용자 의견)**

- 사정: 공공기관 NAS 는 내부망 전용 공용 스토리지이고 중앙에서 통제한다. 자원을 받더라도 서비스·플랫폼별 증설 권한을 주지 않거나 증설 절차가 크게 제한된다. 즉 **받은 용량이 사실상 고정**이고, 늘리려면 기관 절차(요청, 승인, 시간)가 필요하다.
- 지금 설계와 부딪히는 곳: 관측 데이터(로그·트레이스)는 테넌트·앱 수에 비례해 자란다. 지금은 "PVC 사용률을 보고 늘린다"(cinder 볼륨 확장)를 전제한다. NAS 에 두면 그 경로가 막히고, 가득 차면 Loki·Tempo 쓰기가 멈추고 수집기 버퍼가 넘쳐 유실된다. Harbor 이미지 저장소, Jenkins 작업 공간도 같은 문제가 있다.
- 설계 방향 후보
  - 크기 상한을 시간이 아니라 용량으로 건다. Prometheus 는 `retentionSize` 가 있다(지금 16 GB). Loki·Tempo 는 시간 기준 보관만 있으므로, 받은 용량에서 역산한 보관 기간과 수집량 상한(Loki `ingestion_rate_mb`, 테넌트별 한도)을 함께 둔다.
  - 산정 공식을 납품 문서에 둔다: 일일 수집량(앱 수 × 앱당 로그량) × 보관 일수 × 여유(1.3 등) ≤ 받은 용량. 기관에 요청할 용량을 이 공식으로 처음부터 정한다.
  - 경보를 증설 절차 기간에 맞춘다: 사용률 경보를 "증설 절차에 걸리는 시간 안에 찰 속도" 기준으로 일찍 울린다(예: 7일 안 포화 예측, `predict_linear`).
  - 가득 찼을 때의 동작을 정한다: 수집 거부(앱 영향 없음)와 오래된 데이터 우선 삭제 중 무엇을 택하는지. 감사 목적 로그 보관 규정(기관 규정 기간)이 있으면 관측 로그와 분리한다.
  - NAS 의존을 줄인다: 블록 볼륨을 플랫폼 몫으로 따로 받거나, 객체 저장소가 있으면 Loki·Tempo 백엔드로 쓴다. NAS 는 RWX 가 꼭 필요한 곳만.
- 납품 전 확인 목록: 받을 스토리지 종류(블록·NAS·객체), 용량과 증설 절차·소요 기간, 성능(IOPS), 백업을 기관이 하는지, 로그 보관 규정 기간, 내부망 이미지·차트 반입 경로.

## 다음 단계

- 이 문서는 결정 전 목록이다. 우선순위 후보: Q3 의 "분할 중 alpha 새 Pod 거부"(가용성 영향 가장 큼), Q2 의 장애 표 행과 Secret 유지 시험(작고 확실함), Q1 의 노드 상실 재시도(파이프라인 한 곳).
- Q4 는 고객사 납품 요구가 생기면 ADR 로 연다.
