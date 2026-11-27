#!/usr/bin/env python3
"""테넌트 ID 접두 규칙 오프라인 검사 (ADR 0008 갱신 2026-11-27). 클러스터에 접속하지 않는다.

앱 네임스페이스 app-<tenant>-<app> 이 한 가지로만 읽혀야 한다. 테넌트 ID 하나가 다른 테넌트 ID + '-' 로 시작하면
(team, team-sample) 팀 team 의 앱 sample-foo 와 팀 team-sample 의 앱 foo 가 같은 네임스페이스 app-team-sample-foo 가 된다.
포털 관측·런타임 조회는 범위를 이 네임스페이스로 거르므로 그 경우 다른 팀 데이터가 보인다(2026-11-27 리뷰).

telos-gitops 위치는 TELOS_GITOPS_DIR(없으면 ../telos-gitops). 결과는 'PASS n, FAIL m' 으로 끝난다.
"""
import glob
import os
import re
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
GITOPS = os.environ.get("TELOS_GITOPS_DIR") or os.path.join(ROOT, "..", "telos-gitops")
LABEL = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")

passed, failed = 0, 0


def check(ok, msg):
    global passed, failed
    if ok:
        passed += 1
        print(f"PASS {msg}")
    else:
        failed += 1
        print(f"FAIL {msg}")


def conflicts(ids):
    """(앞, 뒤) 쌍: 뒤 ID 가 앞 ID + '-' 로 시작한다"""
    return [(a, b) for a in ids for b in ids if a != b and b.startswith(a + "-")]


def self_test():
    check(conflicts(["team", "team-sample"]) == [("team", "team-sample")], "자체 시험: team 과 team-sample 은 충돌이다")
    check(conflicts(["team-sample", "team-prove", "platform"]) == [], "자체 시험: team-sample, team-prove, platform 은 충돌이 없다")
    check(conflicts(["teamsample", "team"]) == [], "자체 시험: '-' 없이 이어지는 이름은 충돌이 아니다")


def main():
    self_test()
    files = sorted(glob.glob(os.path.join(GITOPS, "tenants", "*.yaml")))
    check(bool(files), f"테넌트 파일이 있다 ({len(files)}개)")
    ids = []
    for f in files:
        with open(f, encoding="utf-8") as fh:
            tid = (yaml.safe_load(fh) or {}).get("id")
        name = os.path.basename(f)
        check(isinstance(tid, str) and LABEL.match(tid) is not None, f"{name}: id 가 RFC 1123 라벨이다")
        check(tid == name[: -len(".yaml")], f"{name}: id 가 파일 이름과 같다")
        ids.append(tid)
    found = conflicts([i for i in ids if isinstance(i, str)])
    for a, b in found:
        check(False, f"테넌트 {b} 는 테넌트 {a} + '-' 로 시작한다 (app-{a}-... 네임스페이스가 겹친다)")
    if not found:
        check(True, "테넌트 ID 가 서로 다른 ID + '-' 로 시작하지 않는다")
    print(f"PASS {passed}, FAIL {failed}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
