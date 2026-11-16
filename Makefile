SHELL := /bin/bash
# mise 로 설치한 shellcheck 는 전역 버전이 없을 수 있어 버전을 명시해 실행한다
SHELLCHECK ?= mise x shellcheck@0.10.0 -- shellcheck
SCRIPTS := scripts/lib.sh scripts/preflight.sh scripts/up.sh scripts/status.sh scripts/down.sh scripts/verify-stage1.sh

.PHONY: help preflight up status verify-stage1 down lint

help:
	@echo "make preflight          Docker 자원·포트·kubeconfig 가드 점검"
	@echo "make up                 mgmt / alpha 클러스터 생성 (멱등)"
	@echo "make status             노드 역할·테인트, 자원 사용량"
	@echo "make verify-stage1      1단계 완료 기준 검증 (design.md §7.1)"
	@echo "make down CONFIRM=yes   로컬 프로필 리소스 삭제"
	@echo "make lint               셸 스크립트 정적 검사"
	@echo ""
	@echo "먼저: source profiles/local/env.sh"

preflight:
	@scripts/preflight.sh

up:
	@scripts/up.sh

status:
	@scripts/status.sh

verify-stage1:
	@scripts/verify-stage1.sh

down:
	@if [ "$(CONFIRM)" != "yes" ]; then echo "make down CONFIRM=yes 로 실행하세요."; exit 1; fi
	@scripts/down.sh --yes

lint:
	@for f in $(SCRIPTS) profiles/local/env.sh; do bash -n $$f || exit 1; done
	@$(SHELLCHECK) -x -P SCRIPTDIR $(SCRIPTS) profiles/local/env.sh
	@echo "lint OK"
