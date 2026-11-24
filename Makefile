SHELL := /bin/bash
# mise 로 설치한 shellcheck 는 전역 버전이 없을 수 있어 버전을 명시해 실행한다
SHELLCHECK ?= mise x shellcheck@0.10.0 -- shellcheck
SCRIPTS := scripts/lib.sh scripts/preflight.sh scripts/up.sh scripts/cluster-hosts.sh scripts/stop.sh scripts/start.sh scripts/openbao-ansible-login.sh scripts/provisioner-login.sh scripts/provision.sh scripts/portal-dev.sh scripts/verify-provisioner-identity.sh scripts/verify-provisioner.sh scripts/verify-portal-identity.sh scripts/status.sh scripts/down.sh scripts/verify-stage1.sh scripts/verify-stage2.sh scripts/verify-tenancy.sh scripts/verify-stage3.sh scripts/verify-stage4.sh scripts/gitops-deploy-key.sh scripts/local-pki.sh scripts/local-edge.sh scripts/chart-publish.sh scripts/tf.sh scripts/plan-guard.sh scripts/tests/test-plan-guard.sh pipeline-library/resources/io/telos/publish.sh pipeline-library/resources/io/telos/oci-tag.sh
VENV := .venv
PROFILE ?= local
ANSIBLE_PLAYBOOK := cd ansible && ../$(VENV)/bin/ansible-playbook -i localhost,

.PHONY: dns-plan dns-apply tf-init tf-plan tf-apply tf-test help tools gitops-deploy-key provisioner-login provision portal-dev verify-provisioner-identity verify-provisioner verify-portal-identity preflight cluster stop start bootstrap configure chart-publish up status verify-stage1 verify-stage2 verify-tenancy verify-stage3 verify-stage4 down lint

help:
	@echo "make tools              Ansible 실행 환경 (.venv, 컬렉션) 설치"
	@echo "make gitops-deploy-key  Argo CD 용 읽기 전용 deploy key 생성·등록"
	@echo "make preflight          Docker 자원·도구 버전·kubeconfig 가드 점검"
	@echo "make cluster            클러스터 생성 (프로필별, 로컬은 k3d)"
	@echo "make stop               클러스터·엣지 중지 (데이터 유지)"
	@echo "make start              중지·Docker 재시작 뒤 복구 (이름 해석, OpenBao unseal, ESO 재동기화, 상태 확인)"
	@echo "make bootstrap          공통 부트스트랩 (Ansible): CLUSTER_ID, 초기 비밀값, Argo CD"
	@echo "make configure          도구 기반 설정과 임시 팀 단위 설정 (Ansible, ADR 0007)"
	@echo "make chart-publish      표준 앱 차트를 OCI 로 게시 (telos-gitops 커밋 기준, ADR 0014)"
	@echo "make up                 cluster + bootstrap + configure + chart-publish"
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
	@echo "make verify-provisioner 프로비저너 완료 기준 (새 테넌트 team-prove 등록·빌드·배포·테넌트 간 거부, 약 15분)"
	@echo "make dns-plan            DNS Plus 레코드 비교 (PROFILE=nhncloud, 읽기 전용, 변경 있으면 종료 코드 2)"
	@echo "make dns-apply           DNS Plus 레코드 생성·수정 (PROFILE=nhncloud, 확인 질문, 삭제 없음)"
	@echo "make tf-init            Terraform init (PROFILE=nhncloud ENV=mgmt-kr1|alpha-kr1, state 는 \$$HOME/.telos/nhncloud/terraform/<ENV>/)"
	@echo "make tf-plan            Terraform plan + plan-guard (삭제·재생성, telos- 밖 이름이면 실패. 읽기 전용)"
	@echo "make tf-apply CONFIRM=yes  Terraform apply (guard 를 통과한 plan 만. 자원을 만든다)"
	@echo "make tf-test            Terraform fmt -check, validate, mock 테스트 (자격 증명 불필요)"
	@echo "make down CONFIRM=yes   로컬 프로필 리소스 삭제"
	@echo "make lint               셸·Ansible 정적 검사"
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
	@source profiles/$(PROFILE)/env.sh && $(ANSIBLE_PLAYBOOK) playbooks/bootstrap.yml

configure:
	@test -x $(VENV)/bin/ansible-playbook || { echo "make tools 를 먼저 실행하세요"; exit 1; }
	@source profiles/$(PROFILE)/env.sh && scripts/openbao-ansible-login.sh && $(ANSIBLE_PLAYBOOK) playbooks/configure.yml

up: cluster bootstrap configure chart-publish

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
	@scripts/provisioner-login.sh

provision:
	@scripts/provision.sh "$(or $(TARGET),all)" "$(or $(DRY_RUN),true)"

verify-provisioner-identity:
	@scripts/verify-provisioner-identity.sh

portal-dev:
	@scripts/portal-dev.sh "$(or $(PROVISIONER),false)" "$(or $(WEB),false)"

verify-portal-identity:
	@scripts/verify-portal-identity.sh

verify-provisioner:
	@scripts/verify-provisioner.sh

down:
	@if [ "$(CONFIRM)" != "yes" ]; then echo "make down CONFIRM=yes 로 실행하세요."; exit 1; fi
	@scripts/down.sh --yes

lint:
	@for f in $(SCRIPTS) profiles/local/env.sh profiles/nhncloud/env.sh; do bash -n $$f || exit 1; done
	@$(SHELLCHECK) -x -P SCRIPTDIR $(SCRIPTS) profiles/local/env.sh profiles/nhncloud/env.sh
	@cd ansible && ../$(VENV)/bin/ansible-lint -q playbooks roles
	@echo "lint OK"

chart-publish:
	@scripts/chart-publish.sh $(CHART)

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
