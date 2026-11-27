# 0027. Management 포털 서명 검증 정책의 공개키는 프로비저너가 맞추고, 정책 본문은 GitOps 가 갖는다

- 상태: 채택
- 날짜: 2026-11-25
- 갱신: 2026-11-28, 클러스터 안 프로비저너(ADR 0033)도 같은 경로로 공개키를 맞춘다. 새 환경의 첫 대조는 로컬 실행이다(포털 이미지가 공개키 전에는 거부되므로, PI-D6)
- 관계: ADR 0022(프로비저너 머신 신원), ADR 0024(대상 프로필 `nhncloud`), ADR 0026(단계 부트스트랩), design.md §3.11.5·§3.14.1

## 배경

- 포털 이미지는 플랫폼 테넌트 `platform` 의 서명 키 OpenBao Transit `cosign-platform` 으로 서명된다. Management 의 ImageValidatingPolicy `telos-verify-portal` 이 그 공개키로 포털 Pod 를 검증한다(`failurePolicy: Fail`, `Deny`).
- 이 정책은 telos-gitops `clusters/<mgmt>/portal/manifests/verify.yaml` 에 공개키를 글자 그대로 적어 두었다. 사용자 테넌트의 `telos-verify-<tenant>` 는 프로비저너가 대상 클러스터마다 공개키를 넣어 만들지만, Management 에는 테넌트 오브젝트를 만들지 않는다(design.md §3.11.5, 플랫폼 도구 이름과 겹침, 프로비저너 권한 확대 방지).
- `cosign-<tenant>` 키는 Ansible 이 아니라 프로비저너가 테넌트 대조 때 만든다. bootstrap 시점에는 키가 없다.
- 2026-11-25 nhncloud 구축에서 정책에 local 공개키가 복사돼 포털 앱이 거부됐다(lessons-log). OpenBao 를 새로 만드는 재검증에서는 키가 또 바뀌므로, 공개키 갱신 커밋이라는 사람 조치가 남는다.

## 결정

| 항목 | 내용 |
|---|---|
| 소유 분리 | 정책 본문(대상 네임스페이스, 이미지 범위, 자격 증명, 검증식, 실패 정책)은 GitOps 가 갖는다. `spec.attestors` 는 프로비저너가 갖는다 |
| 프로비저너 동작 | 플랫폼 테넌트 대조의 `TARGET_CLUSTER` 단계에서 Management 에 정책이 있으면 `spec.attestors`(cosign 인라인 공개키 하나, `ctlog.insecureIgnoreTlog`)만 server-side apply 한다(필드 관리자 `telos-provisioner`). attestors 는 원자 목록이라 통째로 보낸다. 정책이 아직 없으면 만들지 않고 결과 메모로 알린다 |
| GitOps 값 | 저장소의 공개키는 자리표시다. 맞는 개인키를 버린 P-256 공개키라 어떤 서명도 통과하지 못한다. 프로비저너가 맞추기 전에는 포털 Pod 가 거부된다(fail-closed) |
| Argo CD | 포털 Application 에 `ignoreDifferences`(`/spec/attestors`, 이름 `telos-verify-portal`)와 `RespectIgnoreDifferences=true`. 자동 동기화와 selfHeal 이 프로비저너 값을 덮지 않는다 |
| 권한 | Management ClusterRole 에 `imagevalidatingpolicies` `get`·`patch` 를 `resourceNames: [telos-verify-portal]` 로만 준다(create 없음). `telos-provisioner-scope` 는 UPDATE 이고, 이름이 `telos-verify-portal` 이며, attestors 를 뺀 spec 과 라벨이 그대로이고, attestors 가 cosign 인라인 공개키 하나(kms·expression·keyless·인증서 금지)일 때만 허용한다 |
| 순서 | `make bootstrap` 이 정책을 자리표시 키로 만들고, `make provision` 이 `cosign-platform` 을 만든 뒤 같은 실행에서 공개키를 맞춘다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 프로비저너가 정책 전체를 만든다 (GitOps 에서 뺀다) | bootstrap 과 provision 사이에 정책이 없어 서명 검증 없이 포털 Pod 가 뜰 수 있다(fail-open). 프로비저너에 Management 정책 생성 권한이 생긴다 |
| Ansible 이 bootstrap 때 `cosign-platform` 을 먼저 만들고 정책을 쓴다 (B안) | 테넌트 서명 키 소유가 Ansible 과 프로비저너로 나뉜다(design.md §3.14.1 D3 와 어긋남) |
| GitOps 에 실제 공개키를 두고 재구축 때 갱신 커밋 (C안) | 사람 조치가 남아 무개입 재구축 목표에 맞지 않는다 |
| 공개키를 ConfigMap 에 두고 `key.expression` 으로 읽는다 | 정책이 완전히 정적이 되는 장점이 있으나 Kyverno 1.19 ImageValidatingPolicy 의 `key.expression` 에서 클러스터 리소스 조회와 Kyverno 의 ConfigMap 읽기 권한을 실측하지 않았다. 실측하면 다시 검토한다 |

## 결과

- 얻는 것: OpenBao 를 새로 만들어도 bootstrap 과 provision 만으로 포털 검증 정책이 새 키를 따른다. 키 생성과 정책 공개키 갱신이 사용자 테넌트와 같은 단계(`TARGET_CLUSTER`)에 있다. 맞추기 전 상태는 거부다.
- 잃는 것: 정책 한 오브젝트의 필드를 GitOps 와 프로비저너가 나눠 갖는다. 저장소만 보고 실제 공개키를 알 수 없다(Transit 이나 클러스터에서 확인). 정책을 지웠다 다시 만들면 자리표시 키로 돌아가 `make provision` 을 다시 돌려야 한다.
- 다시 검토할 조건: 프로비저너가 Management 포털 안으로 옮겨지면(6단계 머신 신원 이관) 같은 경로를 쓰는지 본다. `key.expression` 방식이 실측되면 그쪽으로 옮긴다.
