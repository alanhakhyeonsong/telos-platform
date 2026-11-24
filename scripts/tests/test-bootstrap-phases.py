#!/usr/bin/env python3
"""부트스트랩 단계 목록 오프라인 검사 (ADR 0026). 클러스터에 접속하지 않는다.

- 프로필 인벤토리의 Management CLUSTER_ID 마다 telos-gitops clusters/<id>/*/application.yaml 이 정확히 한 단계에 있다
- 단계 이름은 'P<n> <제목>' 이고 겹치지 않는다
- before/after 항목의 역할·tasks_from 파일이 있고, 준비 조건 이름은 bootstrap_phase 역할이 구현한 것이다

telos-gitops 위치는 TELOS_GITOPS_DIR, 없으면 이 저장소 옆 ../telos-gitops. 결과는 'PASS n, FAIL m' 으로 끝난다.
"""
import glob
import os
import re
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
GITOPS = os.environ.get("TELOS_GITOPS_DIR") or os.path.join(ROOT, "..", "telos-gitops")
PHASES_FILE = os.path.join(ROOT, "ansible", "bootstrap-phases.yml")
ROLES_DIR = os.path.join(ROOT, "ansible", "roles")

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
        return yaml.safe_load(f)


phases = load(PHASES_FILE)["phases"]
checks = set(load(os.path.join(ROLES_DIR, "bootstrap_phase", "defaults", "main.yml"))["bootstrap_phase_checks"])

names = [p["name"] for p in phases]
ids = [n.split(" ")[0] for n in names]
check(all(re.fullmatch(r"P[1-9] \S.*", n) for n in names) and len(set(ids)) == len(ids), f"단계 이름 형식·중복 없음 ({', '.join(ids)})")

listed = [a if isinstance(a, str) else a["name"] for p in phases for a in p.get("apps", [])]
dups = sorted({a for a in listed if listed.count(a) > 1})
check(not dups, f"단계 목록에 두 번 나온 앱 없음 {dups or ''}")
bad_wait = [a["name"] for p in phases for a in p.get("apps", []) if isinstance(a, dict) and a.get("wait", "healthy") not in ("healthy", "synced", "none")]
check(not bad_wait, f"앱 wait 값은 healthy|synced|none {bad_wait or ''}")


def ready_ok(entry):
    return isinstance(entry, dict) and len(entry) == 1 and next(iter(entry)) in checks


for p in phases:
    for kind in ("before", "after"):
        for step in p.get(kind, []):
            if "check" in step:
                check(ready_ok(step["check"]), f"{p['name']} {kind} 준비 조건 {step['check']}")
                continue
            role = step.get("role", "")
            tasks = step.get("tasks_from", "main.yml")
            path = os.path.join(ROLES_DIR, role, "tasks", tasks)
            check(bool(role) and os.path.isfile(path), f"{p['name']} {kind} {role}/{tasks}")
    for entry in p.get("ready", []):
        check(ready_ok(entry), f"{p['name']} ready {entry}")

mgmt_ids = []
for inv in sorted(glob.glob(os.path.join(ROOT, "profiles", "*", "inventory.yaml"))):
    mgmt_ids += [c["id"] for c in load(inv)["clusters"] if c.get("role") == "management"]

all_present = set()
for cid in mgmt_ids:
    present = sorted(os.path.basename(os.path.dirname(f)) for f in glob.glob(os.path.join(GITOPS, "clusters", cid, "*", "application.yaml")))
    all_present |= set(present)
    check(len(present) > 0, f"clusters/{cid} Application {len(present)}개")
    missing = sorted(set(present) - set(listed))
    check(not missing, f"clusters/{cid} 의 모든 Application 이 단계에 있다 {missing or ''}")

# 어느 프로필에도 없는 이름은 오타일 가능성이 크다 (프로필별로 없는 앱은 괜찮다)
unknown = sorted(set(listed) - all_present)
check(not unknown, f"단계 목록의 앱이 적어도 한 프로필에 있다 {unknown or ''}")

print(f"PASS {passed}, FAIL {failed}")
sys.exit(1 if failed else 0)
