#!/usr/bin/env python3
"""논리 환경(stage) 대응표 오프라인 검사 (ADR 0031). 클러스터에 접속하지 않는다.

- 프로필 인벤토리의 모든 클러스터에 stage 가 있고 어휘(mgmt, alpha, beta, prod) 안이다. management 는 mgmt, target 은 mgmt 가 아니다
- telos-portal 의 프로필 설정(application-portal-<Management id>.yml, application-portal-dev-<프로필>.yml)의
  telos.portal.environments 가 인벤토리의 {id: stage} 와 같다 (포털이 TRN 을 만들 때 쓰는 대응표)
- telos-gitops iam/ 정책의 리소스 환경 자리는 어휘나 * 다 (포털 정책 적재 규칙과 같다. push 전에 잡는다)

telos-portal 위치는 TELOS_PORTAL_DIR(없으면 ../telos-portal), telos-gitops 는 TELOS_GITOPS_DIR(없으면 ../telos-gitops).
결과는 'PASS n, FAIL m' 으로 끝난다.
"""
import glob
import os
import re
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PORTAL = os.environ.get("TELOS_PORTAL_DIR") or os.path.join(ROOT, "..", "telos-portal")
GITOPS = os.environ.get("TELOS_GITOPS_DIR") or os.path.join(ROOT, "..", "telos-gitops")
RESOURCES = os.path.join(PORTAL, "portal-app", "src", "main", "resources")
VOCABULARY = {"mgmt", "alpha", "beta", "prod"}
TRN = re.compile(r"trn:telos:([^:\s\"']+):")

passed, failed = 0, 0


def check(ok, msg):
    global passed, failed
    if ok:
        passed += 1
        print(f"PASS {msg}")
    else:
        failed += 1
        print(f"FAIL {msg}")


def load(path):
    with open(path, encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def portal_environments(path):
    return ((load(path).get("telos") or {}).get("portal") or {}).get("environments")


for inv_path in sorted(glob.glob(os.path.join(ROOT, "profiles", "*", "inventory.yaml"))):
    profile = os.path.basename(os.path.dirname(inv_path))
    clusters = load(inv_path).get("clusters") or []
    expected = {}
    for c in clusters:
        cid, stage, role = c.get("id"), c.get("stage"), c.get("role")
        check(stage in VOCABULARY, f"{profile}/{cid}: stage {stage!r} 가 어휘 {sorted(VOCABULARY)} 안이다")
        if role == "management":
            check(stage == "mgmt", f"{profile}/{cid}: management 의 stage 는 mgmt 다")
        else:
            check(stage != "mgmt", f"{profile}/{cid}: target 의 stage 는 mgmt 가 아니다")
        expected[cid] = stage
    managements = [c["id"] for c in clusters if c.get("role") == "management"]
    files = [f"application-portal-{m}.yml" for m in managements] + [f"application-portal-dev-{profile}.yml"]
    for name in files:
        path = os.path.join(RESOURCES, name)
        if not os.path.isfile(path):
            check(False, f"{profile}: 포털 설정 {name} 이 있다 (TELOS_PORTAL_DIR={PORTAL})")
            continue
        actual = portal_environments(path)
        check(actual == expected, f"{profile}: {name} 의 telos.portal.environments {actual} == 인벤토리 {expected}")

policy_files = sorted(glob.glob(os.path.join(GITOPS, "iam", "**", "*.yaml"), recursive=True))
check(bool(policy_files), f"telos-gitops iam 정책 파일이 있다 ({GITOPS})")
for path in policy_files:
    with open(path, encoding="utf-8") as f:
        bad = sorted({m for m in TRN.findall(f.read()) if m != "*" and m not in VOCABULARY})
    check(not bad, f"{os.path.relpath(path, GITOPS)}: 리소스 환경 자리가 어휘나 * 다{' (어긋남: ' + ', '.join(bad) + ')' if bad else ''}")

print(f"PASS {passed}, FAIL {failed}")
sys.exit(1 if failed else 0)
