# terraform

대상 프로필 `nhncloud`(NHN Cloud NKS)의 인프라 자원 정의다 (ADR 0006, 0024). 클러스터 안 상태는 만들지 않는다.

| 경로 | 내용 |
|---|---|
| `modules/nks-cluster` | NKS 클러스터와 추가 노드그룹. `user_script_v2`, 애드온, API 공개 여부, `prevent_destroy` 분기 |
| `modules/nks-node-count` | 생성 후 노드 수 조정 (`cluster_resize_v1`) |
| `modules/floating-ip` | Gateway 용 FIP. LB 는 만들지 않는다 (CCM 이 만든다) |
| `envs/nhncloud/mgmt-kr1`, `alpha-kr1` | 클러스터 하나당 env 하나, state 분리. 값은 `terraform.tfvars` |

## 쓰는 법

```bash
source profiles/nhncloud/env.sh                 # KUBECONFIG, 자격 증명(OS_*) 설정. 값은 출력하지 않는다
export TF_VAR_node_image_id=<NKS 노드 이미지 UUID>   # variables.tf 의 node_image_id 설명 참고
make tf-init PROFILE=nhncloud ENV=mgmt-kr1
make tf-plan PROFILE=nhncloud ENV=mgmt-kr1      # 읽기 전용 + plan-guard
make tf-apply PROFILE=nhncloud ENV=mgmt-kr1 CONFIRM=yes   # 자원을 만든다
make tf-drift PROFILE=nhncloud                  # state·코드·실제 인프라 차이 분류 (읽기 전용, 두 env)
make tf-test                                    # fmt, validate, mock 테스트 (자격 증명 불필요)
```

## 운영 방침

- state: `$HOME/.telos/nhncloud/terraform/<ENV>/terraform.tfstate` (저장소 밖, 디렉토리 0700, 파일 0600). `scripts/tf.sh` 가 `-backend-config=path=` 로 넘긴다. state 에 kubeconfig 가 들어가므로 복사하지 않는다.
- 드리프트: `make tf-drift` 가 plan 의 `resource_drift`·`resource_changes`·`checks` 를 분류한다(`scripts/tf-drift-report.sh`, 값은 출력하지 않는다). 분류별 처리는 design.md §6.4 "인프라 자원(Terraform)". `tf-apply` 직전 state 를 `<state 디렉토리>/history/` 에 시각별로 남긴다(0600, 최근 20개, `STATE_HISTORY_KEEP`).
- `.terraform/` 은 올리지 않고, `.terraform.lock.hcl`(provider 해시)은 env 마다 올린다. provider 를 올릴 때만 `terraform init -upgrade` 후 diff 를 검토한다.
- plan-guard(`scripts/plan-guard.sh`): 삭제·재생성, Terraform 밖에서 지워진 자원의 재생성(create), `telos-` 접두사 밖 이름의 변경, Telos 가 소유하지 않는 자원 종류가 plan 에 있으면 실패한다. 시험은 `scripts/tests/test-plan-guard.sh`.
- FIP 는 name 인자가 없어 description 앞부분(`telos-<이름>`)이 소유 표시다. 노드그룹 이름(`default-worker`, `ci-build`)은 접두사 대상이 아니고 부모 클러스터를 따른다.
- output 에 kubeconfig, CA 를 넣지 않는다. `gateway_fips` 는 `profiles/nhncloud/dns.toml` 의 `from_output` 과 키 형식을 맞춘다.
