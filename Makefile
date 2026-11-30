SHELL := /bin/bash
# mise 로 설치한 shellcheck 는 전역 버전이 없을 수 있어 버전을 명시해 실행한다
SHELLCHECK ?= mise x shellcheck@0.10.0 -- shellcheck
SCRIPTS := scripts/lib.sh scripts/preflight.sh scripts/up.sh scripts/cluster-hosts.sh scripts/stop.sh scripts/start.sh scripts/openbao-ansible-login.sh scripts/provisioner-login.sh scripts/provision.sh scripts/portal-dev.sh scripts/verify-provisioner-identity.sh scripts/verify-provisioner.sh scripts/verify-portal-identity.sh scripts/verify-observe.sh scripts/verify-progressive.sh scripts/status.sh scripts/down.sh scripts/verify-stage1.sh scripts/verify-stage2.sh scripts/verify-tenancy.sh scripts/verify-stage3.sh scripts/verify-stage4.sh scripts/verify-all.sh scripts/gitops-deploy-key.sh scripts/local-pki.sh scripts/local-edge.sh scripts/chart-publish.sh scripts/ci-first-build.sh scripts/tf.sh scripts/plan-guard.sh scripts/tf-drift-report.sh scripts/tests/test-plan-guard.sh pipeline-library/resources/io/telos/publish.sh pipeline-library/resources/io/telos/oci-tag.sh pipeline-library/resources/io/telos/oci-mirror.sh pipeline-library/resources/io/telos/cosign-attach.sh scripts/tests/test-oci-mirror.sh scripts/drift-check.sh scripts/openbao-bootstrap-revoke.sh
VENV := .venv
# 테넌트 원본 검사기는 telos-gitops 에 있다 (schemas/check-tenants.py, ADR 0032). worktree 에서는 TELOS_GITOPS_DIR 로 지정한다
TELOS_GITOPS_DIR ?= ../telos-gitops
PROFILE ?= local
ANSIBLE_PLAYBOOK := cd ansible && ../$(VENV)/bin/ansible-playbook -i localhost,
# 부트스트랩 재개 단계 (ADR 0026). 비우면 P1 부터
PHASE_FROM ?=
# Ansible 의 OpenBao AppRole 신원 준비 (ADR 0020, Runbook R5). 모든 프로필에서 부른다 (2026-11-28, 계획 infra-solver-backup-drift A).
# 기반 설정 토큰(telos-bootstrap)이 유효하면 그것을 쓰고 아무것도 하지 않는다. 폐기(make openbao-bootstrap-revoke)·만료 뒤에는
# 운영자 세션(없으면 브라우저 OIDC)으로 AppRole secret_id 를 발급한다. 첫 부트스트랩은 OpenBao 초기화 전이라 스크립트가 바로 끝난다
OPENBAO_LOGIN = scripts/openbao-ansible-login.sh

.PHONY: dns-plan dns-apply tf-init tf-plan tf-apply tf-drift tf-test help tools gitops-deploy-key provisioner-login provision portal-dev verify-provisioner-identity verify-provisioner verify-portal-identity verify-observe verify-progressive drift-check openbao-bootstrap-revoke preflight cluster stop start bootstrap configure chart-publish up status verify-stage1 verify-stage2 verify-tenancy verify-stage3 verify-stage4 verify-all down lint

help:
	@echo "make tools              Ansible 실행 환경 (.venv, 컬렉션) 설치"
	@echo "make gitops-deploy-key  Argo CD 용 읽기 전용 deploy key 생성·등록"
	@echo "make preflight          Docker 자원·도구 버전·kubeconfig 가드 점검"
	@echo "make cluster            클러스터 생성 (프로필별, 로컬은 k3d)"
	@echo "make stop               클러스터·엣지 중지 (데이터 유지)"
	@echo "make start              중지·Docker 재시작 뒤 복구 (이름 해석, OpenBao unseal, ESO 재동기화, 상태 확인)"
	@echo "make bootstrap          단계별 부트스트랩 (Ansible, ADR 0026): P0 바탕·Argo CD, P1~P7 도구 배포·기반 설정, 루트 Application"
	@echo "make bootstrap PHASE_FROM=P4  앞 단계는 확인만 하고 P4 부터 다시 실행 (단계 이름은 ansible/bootstrap-phases.yml)"
	@echo "make configure          도구 기반 설정만 다시 맞춤 (Ansible, ADR 0007. 새 환경은 bootstrap 이 이미 실행한다)"
	@echo "                        ADDON_RECONCILE=true 면 대상 클러스터 helm 애드온을 다시 upgrade 해 수동 변경을 되돌린다"
	@echo "make drift-check        대상 클러스터 플랫폼 애드온 드리프트 (MODE=report 면 관리자 이름별 개수)"
	@echo "make chart-publish      표준 앱 차트를 OCI 로 게시 (telos-gitops 커밋 기준, ADR 0014. ALL=true 면 이력의 모든 버전, bootstrap 이 끝에 실행)"
	@echo "make up                 cluster + bootstrap(도구 기반 설정, 차트 전체 버전 게시 포함)"
	@echo "make status             노드 역할·테인트, 자원 사용량"
	@echo "make verify-stage1      1단계 완료 기준 검증 (design.md §7.1)"
	@echo "make verify-stage2      2단계 완료 기준 검증 (design.md §7.1)"
	@echo "make verify-tenancy     멀티테넌시 실증 (design.md §3.15)"
	@echo "make verify-stage3      3단계 완료 기준 검증 (design.md §7.1, 약 10분)"
	@echo "make verify-stage4      4단계 완료 기준 검증 (design.md §7.1, 약 15분, 소스 빈 커밋·배포·revert)"
	@echo "make provisioner-login  프로비저너 머신 신원 준비 (AppRole secret_id, SA 토큰 kubeconfig, ADR 0022)"
	@echo "make provision          프로비저너 대조 (TARGET=all|tenants/<t>|tenants/<t>/apps/<a>, DRY_RUN=true 기본, false 면 적용)"
	@echo "make verify-provisioner-identity  프로비저너 도구 권한 대조군 (provisioner-login 뒤)"
	@echo "make portal-dev            포털 BFF 로컬 개발 실행 (5-5, 127.0.0.1:18080, Ctrl-C 로 끝낸다. PROVISIONER=true 면 대조 실행, WEB=true 면 FE 도 띄운다)"
	@echo "make verify-portal-identity  포털 머신 신원·도구 계정 권한 대조군 (5-5, configure 뒤)"
	@echo "make verify-observe     관측 2차 완료 기준 (OTLP 세 신호·사칭 무시·수집 호스트 401, 규칙·Alertmanager, 샘플 앱 traceId, 약 5분)"
	@echo "make verify-progressive 점진 배포 완료 기준 (ADR 0035, 임시 앱으로 롤링·블루그린·카나리 전환, 진행·중단, 권한 대조군, 약 40분)"
	@echo "make verify-all         검증 스크립트 전체 실행과 PASS/FAIL 요약 (약 1시간, VERIFY_ONLY=\"stage1 tenancy\" 로 일부만)"
	@echo "make verify-provisioner 프로비저너 완료 기준 (새 테넌트 team-prove 등록·빌드·배포·테넌트 간 거부, 약 15분)"
	@echo "make dns-plan            DNS Plus 레코드 비교 (PROFILE=nhncloud, 읽기 전용, 변경 있으면 종료 코드 2)"
	@echo "make dns-apply           DNS Plus 레코드 생성·수정 (PROFILE=nhncloud, 확인 질문, 삭제 없음)"
	@echo "make tf-init            Terraform init (PROFILE=nhncloud ENV=mgmt-kr1|alpha-kr1, state 는 \$$HOME/.telos/nhncloud/terraform/<ENV>/)"
	@echo "make tf-plan            Terraform plan + plan-guard (삭제·재생성, telos- 밖 이름이면 실패. 읽기 전용)"
	@echo "make tf-apply CONFIRM=yes  Terraform apply (guard 를 통과한 plan 만. 자원을 만든다)"
	@echo "make tf-drift           Terraform state·코드·실제 인프라 차이 분류 (읽기 전용, ENV 없으면 두 env 모두, 처리할 차이 있으면 종료 코드 1)"
	@echo "make tf-test            Terraform fmt -check, validate, mock 테스트 (자격 증명 불필요)"
	@echo "make down CONFIRM=yes   로컬 프로필 리소스 삭제"
	@echo "make lint               셸·Ansible 정적 검사, 부트스트랩 단계 목록 대조"
	@echo ""
	@echo "먼저: source profiles/local/env.sh"

tools:
	@uv venv -q --python 3.13 $(VENV)
	@uv pip install -q --python $(VENV)/bin/python -r ansible/requirements.txt
	@cd ansible && ../$(VENV)/bin/ansible-galaxy collection install -r requirements.yml -p collections
	@echo "tools OK"

gitops-deploy-key:
	@source profiles/$(PROFILE)/env.sh && scripts/gitops-deploy-key.sh

preflight:
	@scripts/preflight.sh

cluster:
	@scripts/up.sh

stop:
	@scripts/stop.sh

start:
	@scripts/start.sh

bootstrap:
	@test -x $(VENV)/bin/ansible-playbook || { echo "make tools 를 먼저 실행하세요"; exit 1; }
	@source profiles/$(PROFILE)/env.sh && TELOS_OPENBAO_LOGIN_FOR=bootstrap $(OPENBAO_LOGIN) && $(ANSIBLE_PLAYBOOK) playbooks/bootstrap.yml $(if $(PHASE_FROM),-e telos_phase_from=$(PHASE_FROM)) \
	  && "$(CURDIR)/scripts/chart-publish.sh" telos-app --all

configure:
	@test -x $(VENV)/bin/ansible-playbook || { echo "make tools 를 먼저 실행하세요"; exit 1; }
	@source profiles/$(PROFILE)/env.sh && $(OPENBAO_LOGIN) && $(ANSIBLE_PLAYBOOK) playbooks/configure.yml \
	  $(if $(filter true,$(ADDON_RECONCILE)),-e target_platform_addons_reconcile=true)

up: cluster bootstrap

status:
	@scripts/status.sh

verify-stage1:
	@scripts/verify-stage1.sh

verify-stage2:
	@scripts/verify-stage2.sh

verify-tenancy:
	@scripts/verify-tenancy.sh

verify-stage3:
	@scripts/verify-stage3.sh

verify-stage4:
	@scripts/verify-stage4.sh

provisioner-login:
	@source profiles/$(PROFILE)/env.sh && scripts/provisioner-login.sh

provision:
	@source profiles/$(PROFILE)/env.sh && scripts/provision.sh "$(or $(TARGET),all)" "$(or $(DRY_RUN),true)"

verify-provisioner-identity:
	@source profiles/$(PROFILE)/env.sh && scripts/verify-provisioner-identity.sh

portal-dev:
	@source profiles/$(PROFILE)/env.sh && scripts/portal-dev.sh "$(or $(PROVISIONER),false)" "$(or $(WEB),false)"

verify-portal-identity:
	@source profiles/$(PROFILE)/env.sh && scripts/verify-portal-identity.sh

verify-provisioner:
	@source profiles/$(PROFILE)/env.sh && scripts/verify-provisioner.sh

verify-observe:
	@source profiles/$(PROFILE)/env.sh && scripts/verify-observe.sh

# 점진 배포 (ADR 0035). 테넌트 저장소 임시 브랜치와 임시 Application 을 만들고 끝나면 지운다
verify-progressive:
	@source profiles/$(PROFILE)/env.sh && scripts/verify-progressive.sh

# 기반 설정 토큰 폐기 (Runbook R5 4번). AppRole 로 configure 두 번째 실행이 changed=0 인 것을 본 뒤 CONFIRM=yes
openbao-bootstrap-revoke:
	@source profiles/$(PROFILE)/env.sh && CONFIRM="$(CONFIRM)" scripts/openbao-bootstrap-revoke.sh

# 대상 클러스터 애드온 드리프트 (계획 infra-solver-backup-drift D). MODE=report 면 관리자 이름별 개수
drift-check:
	@source profiles/$(PROFILE)/env.sh && scripts/drift-check.sh $(or $(MODE),check)

verify-all:
	@source profiles/$(PROFILE)/env.sh && VERIFY_ONLY="$(VERIFY_ONLY)" scripts/verify-all.sh

down:
	@if [ "$(CONFIRM)" != "yes" ]; then echo "make down CONFIRM=yes 로 실행하세요."; exit 1; fi
	@scripts/down.sh --yes

lint:
	@for f in $(SCRIPTS) profiles/local/env.sh profiles/nhncloud/env.sh; do bash -n $$f || exit 1; done
	@$(SHELLCHECK) -x -P SCRIPTDIR $(SCRIPTS) profiles/local/env.sh profiles/nhncloud/env.sh
	@cd ansible && ../$(VENV)/bin/ansible-lint -q playbooks roles
	@$(VENV)/bin/python scripts/tests/test-bootstrap-phases.py
	@$(VENV)/bin/python scripts/tests/test-stage-map.py
	@set -o pipefail; $(VENV)/bin/python -I -m unittest discover -s scripts/tests -p 'test_addon_drift.py' 2>&1 | tail -1
	@$(VENV)/bin/python $(TELOS_GITOPS_DIR)/schemas/check-tenants.py
	@echo "lint OK"

chart-publish:
	@source profiles/$(PROFILE)/env.sh && scripts/chart-publish.sh "$(or $(CHART),telos-app)" $(if $(ALL),--all)

# DNS Plus 레코드 동기화 (nhncloud 프로필). 자격 증명은 TELOS_DNSPLUS_APPKEY 또는 ~/.telos/nhncloud/dnsplus.env
dns-plan:
	@scripts/dnsplus-sync.py plan profiles/$(PROFILE)/dns.toml

dns-apply:
	@scripts/dnsplus-sync.py apply profiles/$(PROFILE)/dns.toml

# Terraform (nhncloud 프로필, ADR 0024). ENV=mgmt-kr1|alpha-kr1. 자격 증명은 profiles/nhncloud/env.sh 가 export 한다.
tf-init:
	@scripts/tf.sh init $(PROFILE) "$(ENV)"

tf-plan:
	@scripts/tf.sh plan $(PROFILE) "$(ENV)"

# 자원을 만든다. CONFIRM=yes 없이는 실행하지 않는다
tf-apply:
	@if [ "$(CONFIRM)" != "yes" ]; then echo "make tf-apply PROFILE=nhncloud ENV=<mgmt-kr1|alpha-kr1> CONFIRM=yes 로 실행하세요."; exit 1; fi
	@CONFIRM=$(CONFIRM) scripts/tf.sh apply $(PROFILE) "$(ENV)"

# 읽기 전용 드리프트 점검 (design.md §6.4 "인프라 자원(Terraform)"). ENV 를 비우면 두 env 를 모두 보고 가장 나쁜 종료 코드로 끝난다
tf-drift:
	@rc=0; for e in $(or $(ENV),mgmt-kr1 alpha-kr1); do c=0; scripts/tf.sh drift $(PROFILE) "$$e" || c=$$?; [ $$c -gt $$rc ] && rc=$$c; done; exit $$rc

# 자격 증명 없이 도는 정적 검사 (mock provider). .terraform 이 없으면 init -backend=false 를 한다 (tf-init 한 env 의 backend 설정은 건드리지 않는다)
tf-test:
	@scripts/tests/test-plan-guard.sh
	@for e in mgmt-kr1 alpha-kr1; do \
	  d=terraform/envs/nhncloud/$$e; \
	  { [ -d $$d/.terraform ] || terraform -chdir=$$d init -backend=false -input=false >/dev/null; } && \
	  terraform fmt -check -recursive terraform && \
	  terraform -chdir=$$d validate && \
	  terraform -chdir=$$d test || exit 1; \
	done
